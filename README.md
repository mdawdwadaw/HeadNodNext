# HeadNodNext — iPhone + AirPods 点头切下一首插件

通过给原版未加密（砸壳）音乐 App IPA 注入自研 `HeadNodNext.dylib`，利用 AirPods 4 的 `CMHeadphoneMotionManager` 识别快速点头动作，并直接触发原版 App 注册的锁屏“下一首”回调，实现无需越狱、无需 Mac 的“点头切歌”。

## 项目结构

- `src/HeadNodNext.m`：纯 Objective-C 插件源码（无任何第三方框架依赖）
- `.github/workflows/build.yml`：GitHub Actions macOS 云端自动编译配置
- `scripts/patch_ipa.py`：Windows 零依赖脚本，用于安全给 IPA 的二进制 `Info.plist` 添加 `NSMotionUsageDescription`

## Windows 端完整操作步骤

### 第 1 步：上传到 GitHub 并云端编译 `.dylib`
1. 在 GitHub 新建一个仓库（Private 或 Public 均可），例如 `HeadNodNext`。
2. 将本项目文件上传（或 `git push`）到该仓库的 `main` 分支。
3. 打开仓库顶部的 **Actions** 页面，等待 `Build HeadNodNext dylib` 自动运行完成（约 30~60 秒）。
4. 点击完成的任务，在页面底部 **Artifacts** 区域下载 `HeadNodNext-dylib.zip`，解压得到 `HeadNodNext.dylib`。

### 第 2 步：给砸壳 IPA 补全运动权限（防闪退关键）
> 切勿在 Windows 上直接用记事本修改 `Info.plist`（iOS 的 `Info.plist` 是二进制格式，记事本保存会直接损坏）。

在 Windows PowerShell 中运行本项目自带的 Python 脚本（仅需系统自带 Python 3，无需 `pip install`）：

```powershell
python scripts\patch_ipa.py "C:\路径\你的音乐App砸壳包.ipa"
```

脚本会在同目录生成 `你的音乐App砸壳包_patched.ipa`。

### 第 3 步：用 Sideloadly 注入并签名安装到 iPhone 17
1. 在 Windows 上安装最新版 **iTunes（非微软商店版）** 和 **Sideloadly**。
2. 用数据线连接 iPhone 17，在手机上点“信任此电脑”。
3. 打开 Sideloadly：
   - **IPA**：拖入刚才生成的 `*_patched.ipa`
   - **Apple ID**：填写你的 Apple ID
   - 点开 **Advanced Options**：
     - 勾选 **Inject dylibs/frameworks**
     - 点击 **+ dylib/deb/bundle**，选择解压出来的 `HeadNodNext.dylib`
4. 点击 **Start** 开始签名安装。
5. 首次安装后，在 iPhone 上前往：**设置 → 通用 → VPN 与设备管理**，信任你的开发者证书（若首次使用侧载，还需在 **设置 → 隐私与安全性 → 开发者模式** 中开启开发者模式并重启）。

### 第 4 步：使用与灵敏度微调
- 首次打开重签后的音乐 App，系统会弹出“想要访问你的运动与健身活动”，请点击 **允许**。
- 戴上 AirPods 4 播放音乐，**快速低头并在 0.6 秒内抬头回正**即可切到下一首（触发后有 1.2 秒防抖冷却）。
- 如果觉得太灵敏或不够灵敏，直接修改 `src/HeadNodNext.m` 顶部的 `kNodDownThreshold` / `kNodUpThreshold` 常量，提交到 GitHub 后重新下载 `.dylib` 注入即可。
