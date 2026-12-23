<img src="Assets/icon.iconset/icon_128x128.png" alt="BatteryGuard" width="96" align="right">

# BatteryGuard

Apple Silicon MacBook 的菜单栏电池工具。查看当前供电来源、电池健康和历史用量，按需启用充放电控制。

A macOS menu bar app for monitoring battery health and power history, with optional adapter control through [batt](https://github.com/charlie0129/batt). The interface is in Simplified Chinese.

**[下载 BatteryGuard 2.3.1 安装包](https://github.com/HZH9856/BatteryGuard/releases/download/v2.3.1/BatteryGuard-2.3.1.pkg)** · [发布说明](https://github.com/HZH9856/BatteryGuard/releases/tag/v2.3.1) · [更新记录](CHANGELOG.md)

适用于配备 Apple 芯片的 MacBook，需 macOS 27.3 或更高版本。界面为简体中文。

> **测试版**。安装包尚未使用 Developer ID 签名，也未经 Apple 公证。macOS 可能阻止安装。你也可以审阅源码后自行构建。

## 2.3.1 新功能

**在 Dock 中显示**默认开启。想只保留菜单栏图标，点击菜单栏里的 BatteryGuard，依次打开“详情 → 控制与健康 → 显示”，关闭“在 Dock 中显示”。更改立即生效，下次打开应用时保留选择。

要找回 Dock 图标，从菜单栏进入同一位置重新打开开关即可。切换显示方式不会改变自动循环或充放电上下限。

## 安装与升级

1. 下载 [BatteryGuard-2.3.1.pkg](https://github.com/HZH9856/BatteryGuard/releases/download/v2.3.1/BatteryGuard-2.3.1.pkg)（约 11.1 MiB）。从旧版升级时，先关闭自动循环，确认已恢复外接供电，再从菜单栏退出旧版。
2. 双击安装包，按 macOS 提示授权。默认安装主程序和 [batt 0.10.0](https://github.com/charlie0129/batt/releases/tag/v0.10.0) 供电组件。安装可离线完成，无需 Homebrew。检测到已有服务时继续沿用。
3. 从“应用程序”打开 BatteryGuard。首次使用默认关闭自动循环。升级后保留原有上下限，如需继续循环，请检查上下限后再开启。

**只想查看电池信息**，可在安装器的“自定”中取消勾选供电组件。以后可在应用内点击“安装供电组件…”补装。取消勾选会保留已有服务。新装供电组件可能取消 macOS 原有的充电上限，详见下方的供电控制说明。

<details>
<summary>核对 2.3.1 安装包的 SHA-256</summary>

如果安装包保存在“下载”文件夹，可以在终端运行以下命令。

```bash
shasum -a 256 ~/Downloads/BatteryGuard-2.3.1.pkg
```

本次发布的文件摘要为 `b750cb8df7c9e5dc99ed282a46f04e4f5830d798e9bc56cf6e10778087f2e43a`。

</details>

## 日常使用

- **菜单栏**显示电量和充电状态。打开小面板可查看供电信息并进入详情。
- **使用记录**展示过去 24 小时或 10 天的电量、屏幕使用时间、耗电量和充电记录。部分数据取决于 macOS 提供的本地历史记录。
- **控制与健康**显示循环次数、最大容量和供电信息。接通外部电源时，电池可能暂时没有充电。

## 从源码构建

需要配备 Apple 芯片的 Mac 和支持 macOS 27.3 SDK 的 Xcode 或 Command Line Tools。已在 macOS 27.3.1、Swift 6.4.4 上编译。

```bash
git clone --branch v2.3.1 https://github.com/HZH9856/BatteryGuard.git
cd BatteryGuard
bash build.sh
```

以上命令生成轻量版 `.build/BatteryGuard.app`，可以直接监测或使用原有服务。若要生成含供电组件的应用与完整离线安装包，请再运行以下命令。

```bash
bash Packaging/build_pkg.sh
```

完整构建需要 Python 3.8+，首次构建需联网下载固定版本的 batt、对应源码及其 Go 依赖。脚本核对发布包、源码包的 SHA-256 和各模块的 go.sum，生成 `.build/BatteryGuard-2.3.1.pkg`，并更新 `.build/BatteryGuard.app`。两种构建都只对应用作本地临时签名，不会启动应用、安装服务或切换实际供电。

## 可选的供电控制

- 新服务以管理员权限随系统启动，使用独立配置和套接字，允许安装时登录桌面的本地账户访问。同一账户的其他进程也可调用该服务。只在个人设备上启用。
- **供电组件会将新服务的充电上限设为 100%，可能清除 macOS 原有的充电上限**。如需保留系统上限，请只安装监测功能。
- 检测到 Homebrew 或官方已注册服务、默认套接字时，安装器跳过新服务。应用支持 `/opt/homebrew/bin/batt` 和 `/usr/local/bin/batt`。请勿同时运行多套服务。
- 若提示无法连接，请在“系统设置 → 通用 → 登录项与扩展”中检查后台项目。已有第三方安装请按其原有方式修复。如提示不支持适配器控制，可以继续监测电池。

> **“停止充电”会暂停适配器供电。** 即使充电器仍连接着，电脑也可能持续消耗电池。使用该功能时请保持充电器连接，给恢复供电留出电量余地。首次测试请留意实际电源状态。

| 操作 | 行为 |
| --- | --- |
| 自动循环 | 普通启动时，电量高于下限就先放电。到下限后尝试恢复外接供电，到上限后再切换到电池。运行期间会阻止空闲睡眠。 |
| 停止充电 | 关闭自动循环时只请求一次临时切换，时长为 20 分钟，到达下限会提前尝试恢复。开启自动循环时会按策略续期。 |
| 允许充电 | 请求恢复适配器供电。电池是否开始充电取决于 macOS。 |
| 关闭窗口 | 程序继续在菜单栏运行。要结束运行，请使用菜单中的“退出 BatteryGuard”。 |

自动循环会将 `batt` 充电上限设为 100%，退出循环时不会恢复之前的自定义上限。已开启的自动循环会在下次启动时继续。首次恢复供电未确认时，应用会等待 2 秒再读取系统电源状态，必要时再试，合计最多 3 次。若仍显示“等待电源”或“控制异常”，请检查充电器和 `batt` 服务。

## 测试

使用 Python 3 和 Swift 编译器，在仓库根目录运行以下命令。

```bash
python3 Tests/test_engine.py Sources/main.swift
python3 Tests/test_history.py Sources/main.swift
python3 Tests/test_packaging.py
```

2.3.1 通过 95 项测试，涵盖控制与设置 70 项、历史记录 11 项、安装及命令路由 14 项。另用独立的 AppKit 测试程序验证了 Dock 隐藏、重新显示及菜单栏入口。

控制测试使用模拟电池和模拟命令，历史记录测试使用临时 SQLite 数据库。安装测试在临时目录中模拟系统服务、账户权限和套接字。测试不会启动完整应用或控制实际供电。恢复供电的重试逻辑已通过模拟测试，未对真实适配器执行断电测试，也尚未在未安装过 batt 的独立 Mac 上实测完整安装。

## 本地数据

应用通过 IOKit 读取电源信息，使用系统工具获取电池健康数据，并以只读方式查询 macOS PowerLog。历史记录不可访问时，相应图表可能缺少数据。设置保存在当前用户的 `BatteryGuardSettings` 偏好域中。

## 供电组件和移除方法

安装器使用未修改的 [batt v0.10.0](https://github.com/charlie0129/batt/tree/f92b26475274a0261eab536737a51177041aaf50)，由上游按 GNU GPL v2 分发。完整构建的 `BatteryGuard.app/Contents/Resources` 目录内含 `batt-LICENSE.txt` 和 `batt-source.zip`，包含对应源码、构建说明和依赖许可证。BatteryGuard 通过命令行调用这个独立程序。

移除应用前先关闭自动循环，在菜单栏确认已恢复外接供电并退出。仅移走应用会保留后台服务。若使用的是本安装包新装的组件，可用以下命令先卸载当前系统任务。

```bash
sudo launchctl bootout system/com.local.batteryguard.batt
```

任务停止后，在 Finder 使用“前往文件夹”定位并将以下两项移到废纸篓，按系统提示授权。最后可移走应用并按需重新设置 macOS 的充电上限。

- `/Library/LaunchDaemons/com.local.batteryguard.batt.plist`
- `/Library/PrivilegedHelperTools/com.local.batteryguard.batt`

若用的是 Homebrew 或官方安装的服务，请遵循原有安装方式的卸载说明。
