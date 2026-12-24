<p align="center">
  <img src=".github/assets/AppIcon.png" width="112" height="112" alt="GPro Copilot" />
</p>

<h1 align="center">GPro Copilot</h1>

<p align="center">
  为 <strong>Redmi G Pro 27U 2026</strong> 开发的原生 macOS 控制工具
</p>


用 SwiftUI 重写了整套显示器 OSD 体验，通过局域网直连显示器端 Agent，把画质调节、音效均衡器、游戏准星、氛围灯和内建屏亮度跟随集中到了菜单栏与桌面端。

> 个人开源项目，与 Redmi 官方无关。仅限在个人设备与可信局域网内使用。

## 主要功能

- **概览与菜单栏快控**：随手调节背光、音量、静音与信号源，提供菜单栏面板与顶部胶囊提示。
- **完整画质与色彩**：支持 macOS HDR 开关、SDR / HDR 画面模式、精密控光、色温与自定义 RGB 增益、色域、响应时间、伽马偏移，以及 USB-C 传输与供电配置。
- **音频与均衡器**：支持扬声器 / 耳机 / HDMI (eARC) 输出切换、音效模式、声场展宽 / 人声增强 / 低音增强，以及 5 段均衡器（120 Hz–10 kHz）。
- **游戏辅助与氛围灯**：提供硬件准星、狙击镜、FPS 计数器、秒表、定时器、320Hz 竞技模式与 FreeSync Premium Pro 开关，以及 4 种氛围灯模式（照明 / 纯色 / 屏幕同色 / 七彩梦境）和亮度、颜色调节。
- **自动化联动**：支持内建屏亮度平滑跟随（自带 SDR / HDR 感知曲线）、画质预设与定时任务，以及可选的 HDR 精密控光联动和 320Hz / FreeSync 联动开关。
- **系统集成与更新**：支持媒体键接管、自定义全局快捷键、登录时自动启动、菜单栏后台常驻，以及应用内检查更新。

> 部分调节项会随当前输入源、HDR 状态或固件能力动态启用。音量、静音与背光由显示器端主动推送，其余参数会在连接恢复、切换页面、激活窗口、系统唤醒及执行操作后自动回读同步。

## 支持环境

- **Mac**：Apple Silicon（M1 及以上），macOS 15.0 或更高版本。
- **局域网模式**：Redmi G Pro 27U 2026（Android 14 / HyperOS 3，系统版本 `OS3.0.120.0.UFFMAMN`）。Mac 与显示器需处于同一局域网。完整 Agent 功能仅在该型号与系统版本上完成实机测试。
- **有线模式（实验性）**：通过 DDC/CI 控制外接显示器。已实测 REDMI（`XMI3007`，2560 × 1440 @ 240 Hz）和 KTC H27T22S-3（`SKG2786`，2560 × 1440 @ 200 Hz），均通过 DisplayPort 连接。其他型号、固件和转接器的兼容性有待验证。

## 安装与首次打开

1. 前往本仓库的 **[Releases](../../releases)** 页面，下载最新的 `GProCopilot-<版本>-arm64.dmg`。
2. 打开 DMG，将 **GPro Copilot.app** 拖入 **应用程序（Applications）** 文件夹。

### 首次打开被拦截怎么办？

由于项目采用 ad-hoc 签名分发，未经过 Apple Developer ID 签名和公证，首次打开时 macOS 可能会提示“无法验证开发者”或“已损坏”。在终端执行下面这行命令移除隔离属性即可正常启动：

```bash
xattr -cr "/Applications/GPro Copilot.app"
```

也可以在首次尝试打开被拦截后，前往 **系统设置 → 隐私与安全性** 底部点击 **「仍要打开」**。

### 更新后快捷键 / 媒体键失效怎么办？

由于项目采用 ad-hoc 签名分发，每次更新版本后签名指纹都会变化，macOS 可能会使原有的快捷键与媒体键权限失效。遇到此情况请按系统版本重新授权（本软件仅监听已配置的快捷键与媒体键事件，不会读取其他输入或敏感信息）：

- **macOS 27.3 及以上**：前往 **系统设置 → 隐私与安全性 → 系统与 App 保护覆盖**，点击 **`+`** 添加 **GPro Copilot** 并选择覆盖系统保护，随后重启应用即可生效。
- **macOS 27.3 之前（macOS 15.0 – 27.2）**：前往 **系统设置 → 隐私与安全性 → 辅助功能**（如开启了全局快捷键/媒体键接管，也一并检查 **输入监控**），先选中旧的 **GPro Copilot** 点击 **`-`** 移除，再点击 **`+`** 重新添加并重启应用（仅取消勾选再重勾通常无效）。

## DDC/CI 有线控制（实验性）

用视频线连接 Mac 和显示器，在显示器菜单里开启 DDC/CI。无需 Wi-Fi、ADB 或显示器端 Agent。应用未连接、未保存无线设备且未进行配对时，识别到可区分的外接屏后会自动显示有线界面。多屏时可在侧栏或菜单栏中选择要控制的屏幕。若有多台屏幕使用相同的 EDID 厂商和产品标识，应用会跳过这些屏幕，以免误调。

- **概览与菜单栏**只显示能读到的亮度、对比度和显示器音量。两台实测屏幕都支持亮度和对比度。KTC 未提供 DDC/CI 音量控制，可从「声音」页打开 Mac 声音设置。
- **显示**页根据当前读数和设备上报的选项提供色温、RGB 增益和输入源控制。RGB 增益仅在自定义色温下可调。切换输入源需要确认，可能中断 Mac 画面和有线控制。切回时请使用显示器按键。
- **系统 HDR** 开关仅在 macOS 报告所选显示器支持 HDR 时显示。切换时屏幕可能短暂变黑，亮度和可用色温也可能变化。显示器上报的画面模式仅供查看。
- **快捷键**默认使用 `⌃⌥⌘` 加上下方向键调节亮度，加左右方向键调节对比度，每次约 5%，实际步长受设备档位限制。可在「设置 → 键盘与快捷键」中关闭。如需接管 Mac 亮度键，可在「高级」中选择「跟随鼠标」或「仅外接显示器」，并设置亮度步长。
- 此模式不提供游戏、氛围灯和 Agent 自动化控制。用显示器按键调整后，可点「刷新」重新读取。若读数缺失，请检查 DDC/CI 开关，或尝试绕过扩展坞直连。

## 首次连接配对

GPro Copilot 只需在**第一次配对**时借用无线 ADB 部署轻量级显示器端 Agent（`GProCopilotAgent`）。配对完成后日常全部走纯局域网 TCP 通信，不再依赖 ADB：

1. 确保显示器已连接 Wi-Fi，且与 Mac 处于同一局域网下。
2. 在显示器系统中进入 **设置 → 关于**，找到 **产品型号**，使用遥控器确认键连续点击 **7 次**开启开发者模式。
3. 返回 **设置 → 账号与安全**，找到 **ADB 调试** 并设为 **允许**。
4. 打开 Mac 端 GPro Copilot，进入 **设置 → 搜索显示器**，选中你的显示器并点击连接。
5. 此时显示器屏幕会弹出 ADB 授权提示，点击确认即可（建议勾选 **始终允许**）。
6. App 会自动完成 Agent 安装、权限授予与随机密钥配对，之后即可正常控制。配对完成后可放心关闭显示器的 **ADB 调试**；后续在应用内升级或卸载 Agent 时会自动临时开启，并在结束后恢复。

> **搜索不到显示器？** 请确认显示器与 Mac 处于同一网段（路由器未开启 AP 隔离）、显示器端 **ADB 调试** 已设为 **允许**，且可在 Mac 终端通过 `nc -z <显示器IP> 5555` 连通 5555 端口。

## 从源码构建

### 环境依赖

- Apple Silicon Mac，Xcode 27 及以上（CI 使用 Xcode 27.2）及 Command Line Tools
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）
- Android Platform-Tools（提供 `adb` 与 `NOTICE.txt`，可通过 `brew install --cask android-platform-tools` 安装）
- `dmgbuild`（`python3 -m pip install --user dmgbuild`；用于生成带背景和图标布局的 DMG）

### 本地编译与打包

显示器端 Agent 已拆分为独立仓库 [silence1422/GProCopilotAgent](https://github.com/silence1422/GProCopilotAgent)。本仓库通过 `Resources/agent_release.lock` 固定已签名 Release 产物的仓库、Tag、版本码与 SHA-256；构建前由 `Scripts/fetch_agent.sh` 按需拉取到 `.build/agent-runtime` 并校验，校验通过的缓存可离线复用，无需 JDK 或 Android SDK 构建工具。

克隆仓库后无需任何私钥即可直接编译调试或打包本地 DMG：

```bash
# 1. 按锁文件拉取并校验显示器端 Agent，准备本机 adb
./Scripts/fetch_agent.sh
./Scripts/fetch_adb.sh

# 2. 生成 Xcode 工程并运行测试
xcodegen generate
xcodebuild test -project GProCopilot.xcodeproj -scheme GProCopilot \
  -destination 'platform=macOS,arch=arm64'

# 3. 可选：构建本地 Release DMG（版本号格式为 X.Y.Z，输出至 .build/release/）
./Scripts/release.sh <版本号>
```

如需完整验证，可在原生 Apple Silicon Mac 上执行 `./Scripts/ci_build.sh`（包含脚本测试、Clean Debug / Release 构建和 XCTest）。

## 仓库结构

- `GProCopilot/` — macOS 端 SwiftUI 界面、控制管线、协议与系统服务适配
- `GProCopilotTests/` — macOS 端单元测试与多分辨率布局测试
- `Resources/` — 应用图标、Info.plist、DMG 资源，以及锁定显示器端 Agent 仓库、Tag、版本码与 APK SHA-256 的 `agent_release.lock`
- `Scripts/` — 构建、Agent 拉取校验、adb 准备与 DMG 打包脚本
- `project.yml` — XcodeGen 工程定义（`GProCopilot.xcodeproj` 由它生成）

## 软件截图

![GPro Copilot 浅色模式概览](.github/assets/overview_light.png)

![GPro Copilot 深色模式概览](.github/assets/overview_dark.png)

## 致谢与许可

- 本项目的整体灵感以及通过 MTK JNI 控制显示器底层硬件参数的思路，来源于开源项目 **[YiHoooong/Mimonitor_Toolbox](https://github.com/YiHoooong/Mimonitor_Toolbox)**，在此表示感谢。
- 本项目原创代码基于 [MIT License](LICENSE) 开源；内嵌的第三方组件（如 Android `adb`）遵循各自原始许可，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
