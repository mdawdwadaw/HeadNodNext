//
//  HeadNodNext.m
//  HeadNodNext
//
//  iPhone + AirPods (CMHeadphoneMotionManager) 头部手势切歌通用注入插件
//  - 单点头：切下一首 + 单次提示音/震动确认
//  - 双点头（0.8 秒内连续点两下）：切上一首 + 双次提示音/震动确认
//  纯 Objective-C + Runtime 实现，无任何第三方框架依赖
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreMotion/CoreMotion.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#import <objc/message.h>

// ============================================================================
// MARK: - 可调灵敏度与时间参数（修改后重新在 GitHub Actions 编译即可）
// ============================================================================

/// 快速低头的角速度阈值 (rad/s)，低头时 rotationRate.x 为负值
/// 数值越接近 0 越灵敏，越负越防误触（推荐范围：-1.3 ~ -2.2）
static const double kNodDownThreshold = -1.6;

/// 抬头回正的角速度阈值 (rad/s)，抬头时 rotationRate.x 为正值
/// 数值越小越灵敏，越大越防误触（推荐范围：1.0 ~ 1.8）
static const double kNodUpThreshold   = 1.2;

/// 单次点头（低头到抬头回正）的最短时间间隔 (秒)，过滤传感器毛刺/轻敲震动
static const NSTimeInterval kNodMinWindow = 0.08;

/// 单次点头（低头到抬头回正）的最长时间窗口 (秒)，超时视为日常低头
static const NSTimeInterval kNodMaxWindow = 0.60;

/// 双点头判定窗口 (秒)：第一次点头完成后，在此时间内开始第二次点头即判定为双点头（上一首）
static const NSTimeInterval kDoubleNodWindow = 0.80;

/// 两次点头之间的最小间隔 (秒)，防止第一次抬头余震立刻触发第二次低头
static const NSTimeInterval kSecondNodMinGap = 0.06;

/// 切歌触发后的冷却防抖时间 (秒)
static const NSTimeInterval kNodCooldown = 1.00;

/// 轴向主导比例：要求 X 轴（点头）角速度明显大于 Y/Z 轴（左右摇头/歪头）
static const double kAxisDominanceRatio = 1.15;

/// 确认反馈提示音 ID（1057 为系统清脆短提示音 "Tink"）
static const SystemSoundID kConfirmSoundID = 1057;

// ============================================================================
// MARK: - 枚举与回调存储结构
// ============================================================================

typedef NS_ENUM(NSInteger, HNCommandType) {
    HNCommandTypeUnknown = 0,
    HNCommandTypeNext = 1,
    HNCommandTypePrevious = 2
};

typedef NS_ENUM(NSInteger, HNNodState) {
    HNNodStateIdle = 0,
    HNNodStateFirstDown = 1,
    HNNodStateWaitingSecond = 2,
    HNNodStateSecondDown = 3
};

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

@interface HNCommandRegistry : NSObject
@property (nonatomic, strong) NSMutableArray<HNTargetAction *> *targetActions;
@property (nonatomic, strong) NSMutableArray<HNHandlerEntry *> *handlerEntries;
@end

@implementation HNCommandRegistry
- (instancetype)init {
    self = [super init];
    if (self) {
        _targetActions = [NSMutableArray array];
        _handlerEntries = [NSMutableArray array];
    }
    return self;
}
@end

// ============================================================================
// MARK: - 核心管理器 HeadNodNextManager
// ============================================================================

@interface HeadNodNextManager : NSObject <CMHeadphoneMotionManagerDelegate>

@property (nonatomic, strong) HNCommandRegistry *nextRegistry;
@property (nonatomic, strong) HNCommandRegistry *prevRegistry;
@property (nonatomic, strong) NSLock *registryLock;

@property (nonatomic, strong) CMHeadphoneMotionManager *motionManager;
@property (nonatomic, strong) NSOperationQueue *motionQueue;
@property (nonatomic, assign) BOOL motionStarted;

// 以下状态机字段仅在 serial motionQueue 上访问
@property (nonatomic, assign) HNNodState nodState;
@property (nonatomic, assign) NSTimeInterval nodDownTime;
@property (nonatomic, assign) NSTimeInterval firstNodDoneTime;
@property (nonatomic, assign) NSTimeInterval lastTriggerTime;
@property (nonatomic, assign) NSUInteger pendingSequenceId;

+ (instancetype)sharedManager;
- (void)recordTarget:(id)target action:(SEL)action forType:(HNCommandType)type;
- (void)recordHandler:(MPRemoteCommandHandlerStatus (^)(MPRemoteCommandEvent *event))handler
             forToken:(id)token
                 type:(HNCommandType)type;
- (void)removeTarget:(id)target action:(SEL)action forType:(HNCommandType)type;
- (void)startMotionDetectionIfPossible;
- (void)triggerCommand:(HNCommandType)type;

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
        _nextRegistry = [[HNCommandRegistry alloc] init];
        _prevRegistry = [[HNCommandRegistry alloc] init];
        _registryLock = [[NSLock alloc] init];
        _nodState = HNNodStateIdle;
        _nodDownTime = 0;
        _firstNodDoneTime = 0;
        _lastTriggerTime = 0;
        _pendingSequenceId = 0;
    }
    return self;
}

- (HNCommandRegistry *)registryForType:(HNCommandType)type {
    if (type == HNCommandTypeNext) return self.nextRegistry;
    if (type == HNCommandTypePrevious) return self.prevRegistry;
    return nil;
}

// MARK: 回调拦截与管理

- (void)recordTarget:(id)target action:(SEL)action forType:(HNCommandType)type {
    HNCommandRegistry *reg = [self registryForType:type];
    if (!reg || !target || !action) return;

    [self.registryLock lock];
    NSMutableIndexSet *deadIndexes = [NSMutableIndexSet indexSet];
    BOOL exists = NO;
    for (NSUInteger i = 0; i < reg.targetActions.count; i++) {
        HNTargetAction *item = reg.targetActions[i];
        if (!item.target) {
            [deadIndexes addIndex:i];
        } else if (item.target == target && item.action == action) {
            exists = YES;
        }
    }
    if (deadIndexes.count > 0) {
        [reg.targetActions removeObjectsAtIndexes:deadIndexes];
    }
    if (!exists) {
        HNTargetAction *entry = [[HNTargetAction alloc] init];
        entry.target = target;
        entry.action = action;
        [reg.targetActions addObject:entry];
        NSLog(@"[HeadNodNext] Captured %@ target: %@ action: %@",
              (type == HNCommandTypeNext ? @"nextTrack" : @"previousTrack"),
              NSStringFromClass([target class]), NSStringFromSelector(action));
    }
    [self.registryLock unlock];
}

- (void)recordHandler:(MPRemoteCommandHandlerStatus (^)(MPRemoteCommandEvent *event))handler
             forToken:(id)token
                 type:(HNCommandType)type {
    HNCommandRegistry *reg = [self registryForType:type];
    if (!reg || !handler) return;

    [self.registryLock lock];
    HNHandlerEntry *entry = [[HNHandlerEntry alloc] init];
    entry.token = token;
    entry.tokenAddress = (uintptr_t)(__bridge void *)token;
    entry.handler = handler;
    [reg.handlerEntries addObject:entry];
    NSLog(@"[HeadNodNext] Captured %@ handler block (total: %lu)",
          (type == HNCommandTypeNext ? @"nextTrack" : @"previousTrack"),
          (unsigned long)reg.handlerEntries.count);
    [self.registryLock unlock];
}

- (void)removeTarget:(id)target action:(SEL)action forType:(HNCommandType)type {
    HNCommandRegistry *reg = [self registryForType:type];
    if (!reg) return;

    [self.registryLock lock];
    if (!target) {
        [reg.targetActions removeAllObjects];
        [reg.handlerEntries removeAllObjects];
        [self.registryLock unlock];
        return;
    }

    uintptr_t targetAddr = (uintptr_t)(__bridge void *)target;

    NSMutableIndexSet *taToRemove = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < reg.targetActions.count; i++) {
        HNTargetAction *item = reg.targetActions[i];
        if (!item.target || (item.target == target && (action == NULL || item.action == action))) {
            [taToRemove addIndex:i];
        }
    }
    if (taToRemove.count > 0) {
        [reg.targetActions removeObjectsAtIndexes:taToRemove];
    }

    NSMutableIndexSet *hToRemove = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < reg.handlerEntries.count; i++) {
        HNHandlerEntry *item = reg.handlerEntries[i];
        if (item.token == target || (item.tokenAddress != 0 && item.tokenAddress == targetAddr)) {
            [hToRemove addIndex:i];
        }
    }
    if (hToRemove.count > 0) {
        [reg.handlerEntries removeObjectsAtIndexes:hToRemove];
    }
    [self.registryLock unlock];
}

// MARK: 确认反馈（清脆提示音 + 轻微震动，单次=下一首，双次=上一首）

- (void)playConfirmFeedbackCount:(NSInteger)count {
    void (^pulseOnce)(void) = ^{
        AudioServicesPlaySystemSound(kConfirmSoundID);
        UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        [haptic prepare];
        [haptic impactOccurred];
    };

    pulseOnce();
    if (count >= 2) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.14 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            pulseOnce();
        });
    }
}

// MARK: 触发原版 App 下一首 / 上一首回调

- (MPRemoteCommandEvent *)createEventForType:(HNCommandType)type {
    MPRemoteCommandCenter *center = [MPRemoteCommandCenter sharedCommandCenter];
    MPRemoteCommand *cmd = (type == HNCommandTypeNext) ? center.nextTrackCommand : center.previousTrackCommand;
    // MediaRemote: kMRNextTrack = 4, kMRPreviousTrack = 5
    unsigned int mrType = (type == HNCommandTypeNext) ? 4 : 5;

    SEL privateInit = NSSelectorFromString(@"initWithCommand:mediaRemoteType:options:");
    if ([MPRemoteCommandEvent instancesRespondToSelector:privateInit]) {
        @try {
            MPRemoteCommandEvent *allocated = [MPRemoteCommandEvent alloc];
            MPRemoteCommandEvent *event = ((id (*)(id, SEL, id, unsigned int, id))objc_msgSend)(
                allocated, privateInit, cmd, mrType, @{}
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

- (void)triggerCommand:(HNCommandType)type {
    HNCommandRegistry *reg = [self registryForType:type];
    if (!reg) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray<HNHandlerEntry *> *handlersCopy = nil;
        NSArray<HNTargetAction *> *targetsCopy = nil;

        [self.registryLock lock];
        handlersCopy = [reg.handlerEntries copy];
        targetsCopy = [reg.targetActions copy];
        [self.registryLock unlock];

        NSString *label = (type == HNCommandTypeNext) ? @"nextTrack" : @"previousTrack";
        if (handlersCopy.count == 0 && targetsCopy.count == 0) {
            NSLog(@"[HeadNodNext] Gesture detected (%@), but no callback registered yet.", label);
            return;
        }

        MPRemoteCommandEvent *event = [self createEventForType:type];
        BOOL invoked = NO;

        for (HNHandlerEntry *entry in handlersCopy) {
            if (entry.handler) {
                @try {
                    entry.handler(event);
                    invoked = YES;
                } @catch (NSException *exception) {
                    NSLog(@"[HeadNodNext] Exception invoking %@ handler: %@", label, exception);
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
                    NSLog(@"[HeadNodNext] Exception invoking %@ target-action: %@", label, exception);
                }
            }
        }

        if (invoked) {
            NSInteger feedbackCount = (type == HNCommandTypeNext) ? 1 : 2;
            [self playConfirmFeedbackCount:feedbackCount];
            NSLog(@"[HeadNodNext] Triggered %@ with %ldx confirm feedback!", label, (long)feedbackCount);
        }
    });
}

// MARK: AirPods 运动传感与单/双点头状态机

- (void)startMotionDetectionIfPossible {
    if (self.motionStarted) return;

    NSString *motionUsage = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSMotionUsageDescription"];
    if (motionUsage.length == 0) {
        NSLog(@"[HeadNodNext] ERROR: Info.plist 缺少 NSMotionUsageDescription，已跳过启动运动传感。");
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
        NSLog(@"[HeadNodNext] Headphone motion detection started (Single=Next, Double=Previous).");
    }
}

- (void)scheduleSingleNodFallbackForSequence:(NSUInteger)seq {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kDoubleNodWindow * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.motionQueue) return;

        [strongSelf.motionQueue addOperationWithBlock:^{
            if (strongSelf.pendingSequenceId == seq && strongSelf.nodState == HNNodStateWaitingSecond) {
                strongSelf.nodState = HNNodStateIdle;
                strongSelf.lastTriggerTime = [[NSProcessInfo processInfo] systemUptime];
                [strongSelf triggerCommand:HNCommandTypeNext];
            }
        }];
    });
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
    BOOL isPitchDominant = (absX > absY * kAxisDominanceRatio) && (absX > absZ * kAxisDominanceRatio);

    switch (self.nodState) {
        case HNNodStateIdle: {
            if (rx < kNodDownThreshold && isPitchDominant) {
                self.nodState = HNNodStateFirstDown;
                self.nodDownTime = now;
            }
            break;
        }

        case HNNodStateFirstDown: {
            NSTimeInterval elapsed = now - self.nodDownTime;
            if (elapsed > kNodMaxWindow) {
                self.nodState = HNNodStateIdle;
            } else if (elapsed >= kNodMinWindow && rx > kNodUpThreshold) {
                // 完成第一次点头：进入双点头等待窗口（0.8s 内没点第二下就触发下一首）
                self.nodState = HNNodStateWaitingSecond;
                self.firstNodDoneTime = now;
                self.pendingSequenceId += 1;
                [self scheduleSingleNodFallbackForSequence:self.pendingSequenceId];
            }
            break;
        }

        case HNNodStateWaitingSecond: {
            NSTimeInterval sinceFirst = now - self.firstNodDoneTime;
            if (sinceFirst > kDoubleNodWindow) {
                // 超过 0.8s 没迎来第二下 -> 立刻触发单点头（下一首）并作废定时器
                self.pendingSequenceId += 1;
                self.nodState = HNNodStateIdle;
                self.lastTriggerTime = now;
                [self triggerCommand:HNCommandTypeNext];
            } else if (sinceFirst >= kSecondNodMinGap && rx < kNodDownThreshold && isPitchDominant) {
                // 0.8s 内开始第二次快速低头 -> 取消单点头定时器，等待第二次抬头
                self.pendingSequenceId += 1;
                self.nodState = HNNodStateSecondDown;
                self.nodDownTime = now;
            }
            break;
        }

        case HNNodStateSecondDown: {
            NSTimeInterval elapsed = now - self.nodDownTime;
            if (elapsed > kNodMaxWindow) {
                // 第二次低头没及时抬起 -> 重置
                self.nodState = HNNodStateIdle;
            } else if (elapsed >= kNodMinWindow && rx > kNodUpThreshold) {
                // 完成双点头 -> 立刻触发上一首！
                self.lastTriggerTime = now;
                self.nodState = HNNodStateIdle;
                [self triggerCommand:HNCommandTypePrevious];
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
    if (self.motionQueue) {
        [self.motionQueue addOperationWithBlock:^{
            self.pendingSequenceId += 1;
            self.nodState = HNNodStateIdle;
        }];
    }
}

@end

// ============================================================================
// MARK: - MPRemoteCommand Method Swizzling (拦截下一首 & 上一首)
// ============================================================================

static HNCommandType HNCommandTypeForCommand(MPRemoteCommand *cmd) {
    if (!cmd) return HNCommandTypeUnknown;
    MPRemoteCommandCenter *center = [MPRemoteCommandCenter sharedCommandCenter];
    if (cmd == center.nextTrackCommand) return HNCommandTypeNext;
    if (cmd == center.previousTrackCommand) return HNCommandTypePrevious;
    return HNCommandTypeUnknown;
}

@interface MPRemoteCommand (HeadNodNextHook)
@end

@implementation MPRemoteCommand (HeadNodNextHook)

- (void)hn_addTarget:(id)target action:(SEL)action {
    [self hn_addTarget:target action:action];
    HNCommandType type = HNCommandTypeForCommand(self);
    if (type != HNCommandTypeUnknown) {
        [[HeadNodNextManager sharedManager] recordTarget:target action:action forType:type];
    }
}

- (id)hn_addTargetWithHandler:(MPRemoteCommandHandlerStatus (^)(MPRemoteCommandEvent *event))handler {
    id token = [self hn_addTargetWithHandler:handler];
    HNCommandType type = HNCommandTypeForCommand(self);
    if (type != HNCommandTypeUnknown) {
        [[HeadNodNextManager sharedManager] recordHandler:handler forToken:token type:type];
    }
    return token;
}

- (void)hn_removeTarget:(id)target {
    [self hn_removeTarget:target];
    HNCommandType type = HNCommandTypeForCommand(self);
    if (type != HNCommandTypeUnknown) {
        [[HeadNodNextManager sharedManager] removeTarget:target action:NULL forType:type];
    }
}

- (void)hn_removeTarget:(id)target action:(SEL)action {
    [self hn_removeTarget:target action:action];
    HNCommandType type = HNCommandTypeForCommand(self);
    if (type != HNCommandTypeUnknown) {
        [[HeadNodNextManager sharedManager] removeTarget:target action:action forType:type];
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
        NSLog(@"[HeadNodNext] Dylib v2 loaded! Installing MPRemoteCommand (next & previous) hooks...");

        Class cmdClass = [MPRemoteCommand class];
        HNSwizzleMethod(cmdClass, @selector(addTarget:action:), @selector(hn_addTarget:action:));
        HNSwizzleMethod(cmdClass, @selector(addTargetWithHandler:), @selector(hn_addTargetWithHandler:));
        HNSwizzleMethod(cmdClass, @selector(removeTarget:), @selector(hn_removeTarget:));
        HNSwizzleMethod(cmdClass, @selector(removeTarget:action:), @selector(hn_removeTarget:action:));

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
