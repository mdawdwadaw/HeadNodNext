//
//  HeadNodNext.m
//  HeadNodNext
//
//  iPhone + AirPods (CMHeadphoneMotionManager) 点头切下一首通用注入插件
//  纯 Objective-C + Runtime 实现，无任何第三方框架依赖，直接编译为 .dylib 注入原版砸壳 IPA
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreMotion/CoreMotion.h>
#import <MediaPlayer/MediaPlayer.h>
#import <objc/runtime.h>
#import <objc/message.h>

// ============================================================================
// MARK: - 可调灵敏度参数（如需微调，修改后重新在 GitHub Actions 编译即可）
// ============================================================================

/// 快速低头的角速度阈值 (rad/s)，低头时 rotationRate.x 为负值
/// 数值越接近 0 越灵敏，越负越防误触（推荐范围：-1.3 ~ -2.2）
static const double kNodDownThreshold = -1.6;

/// 抬头回正的角速度阈值 (rad/s)，抬头时 rotationRate.x 为正值
/// 数值越小越灵敏，越大越防误触（推荐范围：1.0 ~ 1.8）
static const double kNodUpThreshold   = 1.2;

/// 低头到抬头回正的最短时间间隔 (秒)，用于过滤单帧传感器毛刺或轻敲耳机震动
static const NSTimeInterval kNodMinWindow = 0.08;

/// 低头到抬头回正的最长时间窗口 (秒)，超过此时间视为普通低头看手机，自动重置状态机
static const NSTimeInterval kNodMaxWindow = 0.60;

/// 切歌触发后的冷却防抖时间 (秒)，防止单次点头连切多首
static const NSTimeInterval kNodCooldown  = 1.20;

/// 轴向主导比例：要求 X 轴（点头）角速度明显大于 Y/Z 轴（左右摇头/歪头），防止日常转头误触
static const double kAxisDominanceRatio = 1.15;

// ============================================================================
// MARK: - 回调存储数据结构
// ============================================================================

@interface HNTargetAction : NSObject
@property (nonatomic, weak) id target;
@property (nonatomic, assign) SEL action;
@end

@implementation HNTargetAction
@end

@interface HNHandlerEntry : NSObject
@property (nonatomic, weak) id token;
@property (nonatomic, assign) uintptr_t tokenAddress;
@property (nonatomic, copy) MPRemoteCommandHandlerStatus (^handler)(MPRemoteCommandEvent *event);
@end

@implementation HNHandlerEntry
@end

// ============================================================================
// MARK: - 状态机定义
// ============================================================================

typedef NS_ENUM(NSInteger, HNNodState) {
    HNNodStateIdle = 0,
    HNNodStateNoddedDown = 1
};

// ============================================================================
// MARK: - 核心管理器 HeadNodNextManager
// ============================================================================

@interface HeadNodNextManager : NSObject <CMHeadphoneMotionManagerDelegate>

@property (nonatomic, strong) NSMutableArray<HNTargetAction *> *targetActions;
@property (nonatomic, strong) NSMutableArray<HNHandlerEntry *> *handlerEntries;
@property (nonatomic, strong) NSLock *registryLock;

@property (nonatomic, strong) CMHeadphoneMotionManager *motionManager;
@property (nonatomic, strong) NSOperationQueue *motionQueue;
@property (nonatomic, assign) BOOL motionStarted;

@property (nonatomic, assign) HNNodState nodState;
@property (nonatomic, assign) NSTimeInterval nodDownTime;
@property (nonatomic, assign) NSTimeInterval lastTriggerTime;

+ (instancetype)sharedManager;
- (void)recordTarget:(id)target action:(SEL)action;
- (void)recordHandler:(MPRemoteCommandHandlerStatus (^)(MPRemoteCommandEvent *event))handler forToken:(id)token;
- (void)removeTarget:(id)target action:(SEL)action;
- (void)startMotionDetectionIfPossible;
- (void)triggerNextTrack;

@end

@implementation HeadNodNextManager

+ (instancetype)sharedManager {
    static HeadNodNextManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[HeadNodNextManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _targetActions = [NSMutableArray array];
        _handlerEntries = [NSMutableArray array];
        _registryLock = [[NSLock alloc] init];
        _nodState = HNNodStateIdle;
        _nodDownTime = 0;
        _lastTriggerTime = 0;
    }
    return self;
}

// MARK: 回调拦截与管理

- (void)recordTarget:(id)target action:(SEL)action {
    if (!target || !action) return;
    [self.registryLock lock];
    // 清理已释放对象并避免重复添加
    NSMutableIndexSet *deadIndexes = [NSMutableIndexSet indexSet];
    BOOL exists = NO;
    for (NSUInteger i = 0; i < self.targetActions.count; i++) {
        HNTargetAction *item = self.targetActions[i];
        if (!item.target) {
            [deadIndexes addIndex:i];
        } else if (item.target == target && item.action == action) {
            exists = YES;
        }
    }
    if (deadIndexes.count > 0) {
        [self.targetActions removeObjectsAtIndexes:deadIndexes];
    }
    if (!exists) {
        HNTargetAction *entry = [[HNTargetAction alloc] init];
        entry.target = target;
        entry.action = action;
        [self.targetActions addObject:entry];
        NSLog(@"[HeadNodNext] Captured nextTrack target: %@ action: %@",
              NSStringFromClass([target class]), NSStringFromSelector(action));
    }
    [self.registryLock unlock];
}

- (void)recordHandler:(MPRemoteCommandHandlerStatus (^)(MPRemoteCommandEvent *event))handler forToken:(id)token {
    if (!handler) return;
    [self.registryLock lock];
    HNHandlerEntry *entry = [[HNHandlerEntry alloc] init];
    entry.token = token;
    entry.tokenAddress = (uintptr_t)(__bridge void *)token;
    entry.handler = handler;
    [self.handlerEntries addObject:entry];
    NSLog(@"[HeadNodNext] Captured nextTrack handler block (total: %lu)",
          (unsigned long)self.handlerEntries.count);
    [self.registryLock unlock];
}

- (void)removeTarget:(id)target action:(SEL)action {
    [self.registryLock lock];
    if (!target) {
        [self.targetActions removeAllObjects];
        [self.handlerEntries removeAllObjects];
        [self.registryLock unlock];
        return;
    }

    uintptr_t targetAddr = (uintptr_t)(__bridge void *)target;

    // 清理 target-action
    NSMutableIndexSet *taToRemove = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < self.targetActions.count; i++) {
        HNTargetAction *item = self.targetActions[i];
        if (!item.target || (item.target == target && (action == NULL || item.action == action))) {
            [taToRemove addIndex:i];
        }
    }
    if (taToRemove.count > 0) {
        [self.targetActions removeObjectsAtIndexes:taToRemove];
    }

    // 清理 handler token
    NSMutableIndexSet *hToRemove = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < self.handlerEntries.count; i++) {
        HNHandlerEntry *item = self.handlerEntries[i];
        if (item.token == target || (item.tokenAddress != 0 && item.tokenAddress == targetAddr)) {
            [hToRemove addIndex:i];
        }
    }
    if (hToRemove.count > 0) {
        [self.handlerEntries removeObjectsAtIndexes:hToRemove];
    }
    [self.registryLock unlock];
}

// MARK: 触发原版 App 下一首回调

- (MPRemoteCommandEvent *)createNextTrackEvent {
    MPRemoteCommand *nextCmd = [MPRemoteCommandCenter sharedCommandCenter].nextTrackCommand;
    SEL privateInit = NSSelectorFromString(@"initWithCommand:mediaRemoteType:options:");
    if ([MPRemoteCommandEvent instancesRespondToSelector:privateInit]) {
        @try {
            // kMRNextTrack = 4
            MPRemoteCommandEvent *allocated = [MPRemoteCommandEvent alloc];
            MPRemoteCommandEvent *event = ((id (*)(id, SEL, id, unsigned int, id))objc_msgSend)(
                allocated, privateInit, nextCmd, 4, @{}
            );
            if (event) return event;
        } @catch (NSException *exception) {
            NSLog(@"[HeadNodNext] Failed private event init: %@", exception);
        }
    }
    @try {
        return [[MPRemoteCommandEvent alloc] init];
    } @catch (NSException *exception) {
        return nil;
    }
}

- (void)triggerNextTrack {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray<HNHandlerEntry *> *handlersCopy = nil;
        NSArray<HNTargetAction *> *targetsCopy = nil;

        [self.registryLock lock];
        handlersCopy = [self.handlerEntries copy];
        targetsCopy = [self.targetActions copy];
        [self.registryLock unlock];

        if (handlersCopy.count == 0 && targetsCopy.count == 0) {
            NSLog(@"[HeadNodNext] Nod detected, but no nextTrackCommand callback registered yet.");
            return;
        }

        MPRemoteCommandEvent *event = [self createNextTrackEvent];
        BOOL invoked = NO;

        for (HNHandlerEntry *entry in handlersCopy) {
            if (entry.handler) {
                @try {
                    entry.handler(event);
                    invoked = YES;
                } @catch (NSException *exception) {
                    NSLog(@"[HeadNodNext] Exception invoking handler: %@", exception);
                }
            }
        }

        for (HNTargetAction *entry in targetsCopy) {
            id strongTarget = entry.target;
            if (strongTarget && [strongTarget respondsToSelector:entry.action]) {
                @try {
                    NSMethodSignature *sig = [strongTarget methodSignatureForSelector:entry.action];
                    if (sig && sig.numberOfArguments >= 3) {
                        ((void (*)(id, SEL, id))objc_msgSend)(strongTarget, entry.action, event);
                    } else {
                        ((void (*)(id, SEL))objc_msgSend)(strongTarget, entry.action);
                    }
                    invoked = YES;
                } @catch (NSException *exception) {
                    NSLog(@"[HeadNodNext] Exception invoking target-action: %@", exception);
                }
            }
        }

        if (invoked) {
            NSLog(@"[HeadNodNext] Next track triggered by head nod!");
        }
    });
}

// MARK: AirPods 运动传感与点头状态机

- (void)startMotionDetectionIfPossible {
    if (self.motionStarted) return;

    // 防闪退保护：检查 Info.plist 是否已写入 NSMotionUsageDescription
    NSString *motionUsage = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSMotionUsageDescription"];
    if (motionUsage.length == 0) {
        NSLog(@"[HeadNodNext] ERROR: Info.plist 缺少 NSMotionUsageDescription！为防止系统强杀闪退，已跳过启动运动传感。请先给 IPA 补全权限声明后再重签。");
        return;
    }

    if (@available(iOS 14.0, *)) {
        self.motionManager = [[CMHeadphoneMotionManager alloc] init];
        self.motionManager.delegate = self;

        if (!self.motionManager.isDeviceMotionAvailable) {
            NSLog(@"[HeadNodNext] CMHeadphoneMotionManager is not available on this device.");
            return;
        }

        self.motionQueue = [[NSOperationQueue alloc] init];
        self.motionQueue.name = @"com.headnodnext.motionQueue";
        self.motionQueue.maxConcurrentOperationCount = 1;

        __weak typeof(self) weakSelf = self;
        [self.motionManager startDeviceMotionUpdatesToQueue:self.motionQueue
                                                withHandler:^(CMDeviceMotion *motion, NSError *error) {
            if (error) {
                NSLog(@"[HeadNodNext] Motion update error: %@", error.localizedDescription);
                return;
            }
            if (motion) {
                [weakSelf processDeviceMotion:motion];
            }
        }];

        self.motionStarted = YES;
        NSLog(@"[HeadNodNext] Headphone motion detection started. Waiting for AirPods...");
    }
}

- (void)processDeviceMotion:(CMDeviceMotion *)motion {
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];

    // 冷却防抖期，直接忽略
    if (now - self.lastTriggerTime < kNodCooldown) {
        self.nodState = HNNodStateIdle;
        return;
    }

    double rx = motion.rotationRate.x; // 点头轴（Pitch 角速度）
    double ry = motion.rotationRate.y; // 歪头/滚转轴
    double rz = motion.rotationRate.z; // 左右摇头轴

    double absX = fabs(rx);
    double absY = fabs(ry);
    double absZ = fabs(rz);

    switch (self.nodState) {
        case HNNodStateIdle: {
            // 检测到快速低头，且 X 轴角速度明显主导（排除左右摇头或走路晃动）
            BOOL isPitchDominant = (absX > absY * kAxisDominanceRatio) && (absX > absZ * kAxisDominanceRatio);
            if (rx < kNodDownThreshold && isPitchDominant) {
                self.nodState = HNNodStateNoddedDown;
                self.nodDownTime = now;
            }
            break;
        }

        case HNNodStateNoddedDown: {
            NSTimeInterval elapsed = now - self.nodDownTime;
            if (elapsed > kNodMaxWindow) {
                // 超出 0.6 秒未抬头回正 -> 判定为日常低头，重置
                self.nodState = HNNodStateIdle;
            } else if (elapsed >= kNodMinWindow && rx > kNodUpThreshold) {
                // 在时间窗口内快速抬头回正 -> 确认点头，触发切下一首！
                self.lastTriggerTime = now;
                self.nodState = HNNodStateIdle;
                [self triggerNextTrack];
            }
            break;
        }
    }
}

// MARK: CMHeadphoneMotionManagerDelegate

- (void)headphoneMotionManagerDidConnect:(CMHeadphoneMotionManager *)manager {
    NSLog(@"[HeadNodNext] AirPods connected!");
}

- (void)headphoneMotionManagerDidDisconnect:(CMHeadphoneMotionManager *)manager {
    NSLog(@"[HeadNodNext] AirPods disconnected.");
    self.nodState = HNNodStateIdle;
}

@end

// ============================================================================
// MARK: - MPRemoteCommand Method Swizzling (无外部依赖 Hook)
// ============================================================================

static BOOL HNIsNextTrackCommand(MPRemoteCommand *cmd) {
    if (!cmd) return NO;
    return (cmd == [MPRemoteCommandCenter sharedCommandCenter].nextTrackCommand);
}

@interface MPRemoteCommand (HeadNodNextHook)
@end

@implementation MPRemoteCommand (HeadNodNextHook)

- (void)hn_addTarget:(id)target action:(SEL)action {
    [self hn_addTarget:target action:action];
    if (HNIsNextTrackCommand(self)) {
        [[HeadNodNextManager sharedManager] recordTarget:target action:action];
    }
}

- (id)hn_addTargetWithHandler:(MPRemoteCommandHandlerStatus (^)(MPRemoteCommandEvent *event))handler {
    id token = [self hn_addTargetWithHandler:handler];
    if (HNIsNextTrackCommand(self)) {
        [[HeadNodNextManager sharedManager] recordHandler:handler forToken:token];
    }
    return token;
}

- (void)hn_removeTarget:(id)target {
    [self hn_removeTarget:target];
    if (HNIsNextTrackCommand(self)) {
        [[HeadNodNextManager sharedManager] removeTarget:target action:NULL];
    }
}

- (void)hn_removeTarget:(id)target action:(SEL)action {
    [self hn_removeTarget:target action:action];
    if (HNIsNextTrackCommand(self)) {
        [[HeadNodNextManager sharedManager] removeTarget:target action:action];
    }
}

@end

static void HNSwizzleMethod(Class cls, SEL originalSel, SEL swizzledSel) {
    Method originalMethod = class_getInstanceMethod(cls, originalSel);
    Method swizzledMethod = class_getInstanceMethod(cls, swizzledSel);
    if (!originalMethod || !swizzledMethod) {
        NSLog(@"[HeadNodNext] Swizzle failed for %@", NSStringFromSelector(originalSel));
        return;
    }
    method_exchangeImplementations(originalMethod, swizzledMethod);
}

// ============================================================================
// MARK: - Dylib 入口（App 启动时自动加载）
// ============================================================================

__attribute__((constructor))
static void HeadNodNextInit(void) {
    @autoreleasepool {
        NSLog(@"[HeadNodNext] Dylib loaded! Installing MPRemoteCommand hooks...");

        Class cmdClass = [MPRemoteCommand class];
        HNSwizzleMethod(cmdClass, @selector(addTarget:action:), @selector(hn_addTarget:action:));
        HNSwizzleMethod(cmdClass, @selector(addTargetWithHandler:), @selector(hn_addTargetWithHandler:));
        HNSwizzleMethod(cmdClass, @selector(removeTarget:), @selector(hn_removeTarget:));
        HNSwizzleMethod(cmdClass, @selector(removeTarget:action:), @selector(hn_removeTarget:action:));

        // 等待 App 完成启动后再开启 AirPods 运动传感，避免系统权限弹窗被启动页吞掉
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [[HeadNodNextManager sharedManager] startMotionDetectionIfPossible];
            });
        }];
    }
}
