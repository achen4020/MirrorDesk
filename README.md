# 映台 · MirrorDesk

在 Mac 上通过 USB 或 Wi-Fi 连接 Android 设备，用键盘和鼠标操作手机。映台使用 SwiftUI 构建控制台，通过 ADB 和 scrcpy 投屏，支持手机声音转发和 MP4 录屏。

在「手机文件」中可浏览 Android 共享存储、编辑文本、管理文件夹，与 Mac 批量互传文件，也可直接安装 Mac 或手机上的 APK。

![映台投屏控制界面](界面预览.png)

## 在 Mac 上构建

需要 macOS 13 或更高版本，以及包含 Swift 5.9 或更高版本的 Xcode 或 Command Line Tools。在仓库根目录运行以下命令。

```sh
./scripts/build.sh
open "build/映台.app"
```

首次打开后，在「工具设置」中安装官方工具或选择已有的工具目录。在手机上开启 USB 调试，接入数据线并允许调试，随后在「投屏控制」中选择设备并点击「开始投屏」。无线配对、画质设置和录屏操作见[使用说明](使用说明.md)。

修改界面前，请先阅读[界面设计](docs/界面设计.md)。

## 运行测试

```sh
swift test
```

测试使用模拟的 ADB 和 scrcpy 进程，可在没有连接 Android 设备的 Mac 上运行。
