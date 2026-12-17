# 映台 · MirrorDesk

在 Mac 上通过 USB 或 Wi-Fi 连接 Android 设备，用键盘和鼠标操作手机。映台使用 SwiftUI 构建控制台，通过 ADB 和 scrcpy 投屏，支持手机声音转发和 MP4 录屏。

![映台投屏控制界面](界面预览.png)

## 功能

- **投屏与控制**：用键盘和鼠标操作手机，可调整码率、分辨率和帧率，支持息屏投屏、窗口置顶、全屏和声音转发。
- **录屏**：投屏时录制 MP4，可设置时长和保存位置。
- **手机文件**：浏览 Android 共享存储、编辑文本、管理文件夹，与 Mac 批量互传文件，也可直接安装 Mac 或手机上的 APK。传输中退出时，可以等待完成或取消任务。
- **无线连接**：支持 IP 直连、配对码和 USB 转无线，断线后自动查找并核对上次的设备。
- **外观**：浅色和深色主题，可在左侧栏底部切换，默认跟随系统。

## 下载安装

需要搭载 Apple 芯片的 Mac 和 macOS 13 或更高版本。

1. 从 [Releases](https://github.com/achen4020/MirrorDesk/releases/latest) 下载 `MirrorDesk-版本号-macOS-arm64.zip`，解压后将「映台.app」拖入「应用程序」。
2. 打开映台，在「工具设置」中安装官方工具，或选择已有的 ADB 和 scrcpy 目录。
3. 在手机上开启 USB 调试，接入数据线并允许调试。
4. 在「投屏控制」中选择设备，点击「开始投屏」。

发布版使用临时签名，未经过 Apple 公证。首次打开时如果 macOS 提示无法验证开发者，请参考 [Apple 的说明](https://support.apple.com/zh-cn/102445)。

无线配对、画质设置、录屏和常见问题见[使用说明](使用说明.md)。

## 在 Mac 上构建

需要 macOS 13 或更高版本，以及包含 Swift 5.9 或更高版本的 Xcode 或 Command Line Tools。在仓库根目录运行以下命令。

```sh
./scripts/build.sh
open "build/映台.app"
```

修改界面前，请先阅读[界面设计](docs/界面设计.md)。

## 运行测试

```sh
swift test
```

测试使用模拟的 ADB 和 scrcpy 进程，可在没有连接 Android 设备的 Mac 上运行。
