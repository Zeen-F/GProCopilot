<p align="center">
  <img src=".github/assets/AppIcon.png" width="112" height="112" alt="GPro Copilot" />
</p>

<h1 align="center">GPro Copilot</h1>

<p align="center">
  为 <strong>Redmi G Pro 27U 2026</strong> 开发的原生 macOS 控制工具
</p>


用 SwiftUI 重写了整套显示器 OSD 体验，通过局域网直连设备端守护进程，把画质调节、音效均衡器、游戏准星、氛围灯和 Mac 亮度同步集中到了菜单栏与桌面端。

> 个人开源项目，与 Redmi 官方无关。仅限在个人设备与可信局域网内使用。

## 主要功能

- **概览与菜单栏快控**：随手调节背光、音量、静音与信号源，支持顶部原生风格胶囊 HUD 提示。
- **完整画质与色彩**：支持 SDR / HDR 模式切换、精密控光、色温与自定义 RGB 增益、色域、响应时间、伽马偏移，以及 USB-C 传输与供电配置。
- **独立音频与均衡器**：支持扬声器 / 耳机 / eARC 输出切换、音效预设、声场/人声/低音增强，以及 5 段水平 EQ 调节。
- **游戏辅助与氛围灯**：硬件准星、瞄准镜、计时器、刷新率显示、FreeSync 开关，以及 5 种炫彩氛围灯模式控制。
- **自动化联动**：支持内建屏亮度平滑跟随（自带 SDR/HDR 感知曲线）、定时切换画质预设，以及 HDR 控光 / FreeSync 场景记忆。

*注：部分调节项会随当前输入源、HDR 状态或固件能力动态启用。由于底层显示器参数没有主动推送机制，页面数值会在切换页面、激活窗口、系统唤醒及执行操作时自动同步。*

## 支持环境

- **Mac**：Apple Silicon（M1 及以上），macOS 15.0 或更高版本。
- **显示器**：Redmi G Pro 27U 2026（Android 14，固件 `1.0.1.33`）。本项目**仅在该型号与固件上完成实机测试**；其他型号、尺寸或固件版本均未经测试，不保证兼容或可用。
- **网络**：Mac 与显示器处于同一局域网下。

## 安装与首次打开

1. 前往本仓库的 **[Releases](../../releases)** 页面，下载最新的 `GProCopilot-<版本>-arm64.dmg`。
2. 打开 DMG，将 **GPro Copilot.app** 拖入 **应用程序（Applications）** 文件夹。

### 首次打开被拦截怎么办？

由于个人开源项目未进行付费 Apple 公证，首次打开时 macOS 可能会提示“无法验证开发者”或“已损坏”。在终端执行下面这行命令移除隔离属性即可正常启动：

```bash
xattr -cr "/Applications/GPro Copilot.app"
```

也可以在首次尝试打开被拦截后，前往 **系统设置 → 隐私与安全性** 底部点击 **「仍要打开」**。

## 首次连接配对

GPro Copilot 只需在**第一次配对**时借用无线 ADB 部署轻量级守护进程（`GProCopilotAgent`），配对完成后日常全部走纯局域网 TCP 通信，不再依赖 ADB：

1. 在显示器系统设置中打开 **开发者选项 → 网络调试（无线 ADB）**。
2. 打开 Mac 端 GPro Copilot，进入 **设置 → 搜索显示器**，选中你的显示器。
3. 此时显示器屏幕会弹出 ADB 授权提示，使用显示器摇杆/遥控器确认（建议勾选“始终允许”）。
4. App 会自动完成 Agent 安装、权限授予与随机密钥配对，之后即可正常控制。

## 从源码构建

### 环境依赖

* Apple Silicon Mac，Xcode 27+（`AppIcon.icon` 需要 Xcode 27）与 Command Line Tools
* [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）
* Android Platform-Tools（提供 `adb` 与 `NOTICE.txt`，可通过 `brew install --cask android-platform-tools` 安装）
* `dmgbuild`（`python3 -m pip install --user dmgbuild`；用于生成带背景和图标布局的 DMG）

### 本地编译与打包

设备端 Agent 已拆分为独立仓库 [silence1422/GProCopilotAgent](https://github.com/silence1422/GProCopilotAgent)。本仓库通过 `Resources/agent_release.lock` 固定已签名 Release 产物的仓库、Tag、版本码与 SHA-256；构建前由 `Scripts/fetch_agent.sh` 按需拉取到 `.build/agent-runtime` 并校验，校验通过的缓存可离线复用，无需 JDK 或 Android SDK 构建工具。

克隆仓库后无需任何私钥即可直接编译调试或打包本地 DMG：

```bash
# 1. 按锁文件拉取并校验设备端 Agent，准备本机 adb
./Scripts/fetch_agent.sh
./Scripts/fetch_adb.sh

# 2. 生成 Xcode 工程并运行测试
xcodegen generate
xcodebuild test -project GProCopilot.xcodeproj -scheme GProCopilot \
  -destination 'platform=macOS,arch=arm64'

# 3. 可选：构建本地 Release DMG（输出至 .build/release/）
./Scripts/release.sh 1.0.4
```

## 仓库结构

* `GProCopilot/` — macOS 端 SwiftUI 界面、控制管线、协议与系统服务适配
* `GProCopilotTests/` — macOS 端单元测试与多分辨率布局测试
* `Resources/agent_release.lock` — 设备端 Agent 的发布仓库、Tag、版本码与 APK SHA-256 锁定信息
* `Scripts/` — 构建、Agent 拉取校验、adb 准备与 DMG 打包脚本

## 软件截图

![GPro Copilot 浅色模式概览](.github/assets/overview_light.png)

![GPro Copilot 深色模式概览](.github/assets/overview_dark.png)

## 致谢与许可

* 本项目的整体灵感以及通过 MTK JNI 控制显示器底层硬件参数的思路，来源于开源项目 **[YiHoooong/Mimonitor_Toolbox](https://github.com/YiHoooong/Mimonitor_Toolbox)**，在此表示感谢。
* 本项目原创代码基于 [MIT License](LICENSE) 开源；内嵌的第三方组件（如 Android `adb`）遵循各自原始许可，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
