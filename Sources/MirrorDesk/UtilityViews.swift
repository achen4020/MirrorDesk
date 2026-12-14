import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WirelessView: View {
    @ObservedObject var model: DeskModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SectionTitle(title: "无线连接")
                Picker("连接方式", selection: $model.wifiMethod) {
                    ForEach(WirelessMethod.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).disabled(model.wifiBusy)
                Panel {
                    Subhead(title: formTitle)
                    Text(instructions).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
                    Divider()
                    if model.wifiMethod == .usb {
                        HStack {
                            Text("USB 设备").frame(width: 82, alignment: .leading)
                            DeviceMenu(model: model, title: model.selected?.model ?? "选择 USB 设备")
                            if let selected = model.selected { Text(selected.kind.rawValue).font(.caption).foregroundStyle(Ink.secondary) }
                        }
                        field("网络端口", placeholder: "5555", text: $model.usbPort)
                    } else {
                        field("手机 IP", placeholder: "192.168.1.20", text: $model.host)
                        if model.wifiMethod == .pairing {
                            field("配对端口", placeholder: "配对弹窗中的端口", text: $model.pairPort)
                            HStack {
                                Text("配对码").frame(width: 82, alignment: .leading)
                                SecureField("6 位数字", text: $model.pairCode).textFieldStyle(.roundedBorder).frame(maxWidth: 230)
                                    .onSubmit { submitWireless() }
                            }
                        } else {
                            field("连接端口", placeholder: "留空自动查找", text: $model.connectPort)
                        }
                    }
                    HStack(spacing: 10) {
                        Button(actionTitle) { submitWireless() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canSubmitWireless)
                        if model.tools.adb == nil {
                            Button("设置 ADB") { model.page = .tools }
                        } else if model.active {
                            Text("请先结束当前投屏。").font(.caption).foregroundStyle(Ink.secondary)
                        }
                    }.padding(.top, 3)
                }.disabled(model.wifiBusy)
                if !model.wifiMessage.isEmpty {
                    HStack(alignment: .top, spacing: 9) {
                        if model.wifiBusy { ProgressView().controlSize(.small) }
                        else { Image(systemName: model.wifiError ? "exclamationmark.circle" : "checkmark.circle").foregroundStyle(model.wifiError ? Color.orange : Ink.accent) }
                        Text(model.wifiMessage).font(.callout).textSelection(.enabled)
                        Spacer()
                    }.padding(.horizontal, 3)
                    WirelessRemedyButton(model: model)
                }
                HStack {
                    Subhead(title: "已连接的无线设备")
                    Spacer()
                    Button { Task { await model.scan(manual: true) } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                        .disabled(model.scanning || model.wifiBusy || model.tools.adb == nil)
                }
                Panel {
                    let connected = model.devices.filter { $0.kind == .wireless }
                    if connected.isEmpty {
                        Text("暂无无线设备").foregroundStyle(Ink.secondary).padding(.vertical, 4)
                    } else {
                        ForEach(connected) { device in
                            HStack {
                                Image(systemName: "iphone").foregroundStyle(Ink.accent)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(device.model).font(.body.weight(.medium))
                                    Text(device.id + " · " + device.stateName).font(.caption).foregroundStyle(Ink.secondary).textSelection(.enabled)
                                }
                                Spacer()
                                Button("选择设备") { model.select(device.id); model.page = .mirror }.disabled(model.active || model.wifiBusy || !device.ready)
                                Button("断开") { Task { await model.wirelessAction(disconnect: device) } }.disabled(model.active || model.wifiBusy)
                            }
                        }
                    }
                }
            }.padding(24).frame(maxWidth: 950).frame(maxWidth: .infinity)
        }
    }
    private var formTitle: String {
        switch model.wifiMethod {
        case .direct: return "连接已开启无线调试的手机"
        case .pairing: return "使用 Android 无线调试配对"
        case .usb: return "把当前 USB 连接切换到 Wi-Fi"
        }
    }
    private var instructions: String {
        switch model.wifiMethod {
        case .direct: return "填写手机「无线调试」主页的 IP。端口留空时会在同一 Wi-Fi 查找这台手机的连接端口，也可直接填写主页显示的端口。"
        case .pairing: return "在 Android 11 或以上手机上打开「开发者选项 → 无线调试 → 使用配对码配对设备」。保持弹窗打开，填写其中的 IP、配对端口和配对码。"
        case .usb: return "用数据线连接手机，允许 USB 调试，并让两台设备加入同一个可信 Wi-Fi。看到无线连接成功后就可以拔线。"
        }
    }
    private var actionTitle: String {
        switch model.wifiMethod {
        case .direct: return "连接设备"
        case .pairing: return "配对此 Mac"
        case .usb: return "切换到无线"
        }
    }
    private var canSubmitWireless: Bool {
        model.tools.adb != nil && !model.active && !model.wifiBusy
            && (model.wifiMethod != .usb || (model.selected?.kind == .usb && model.selected?.ready == true))
    }
    private func submitWireless() {
        guard canSubmitWireless else { return }
        Task { await model.wirelessAction() }
    }
    private func field(_ title: String, placeholder: String, text: Binding<String>) -> some View {
        HStack {
            Text(title).frame(width: 82, alignment: .leading)
            TextField(placeholder, text: text).accessibilityLabel(title)
                .textFieldStyle(.roundedBorder).frame(maxWidth: 230)
                .onSubmit { submitWireless() }
        }
    }
}

struct ToolsView: View {
    @ObservedObject var model: DeskModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                HStack {
                    SectionTitle(title: "工具设置")
                    Spacer()
                    Button("重新检测") { Task { await model.reloadTools() } }.disabled(locked)
                }
                Panel {
                    Subhead(title: "投屏引擎")
                    tool("scrcpy", path: model.tools.scrcpy, hint: "负责画面、键鼠控制和录屏")
                    Divider()
                    tool("adb", path: model.tools.adb, hint: "负责授权、设备识别和无线连接")
                    if !model.engineCompatible {
                        Text("当前 scrcpy 无法运行或版本过低。请安装官方工具包，或选择 3.0 以上版本。").foregroundStyle(.orange)
                    }
                }
                Panel {
                    Subhead(title: "安装官方工具")
                    Text("下载适合当前 Mac 的 scrcpy \(EngineInstall.version) 和 ADB。安装到当前用户目录，下载完成后自动校验。")
                        .foregroundStyle(Ink.secondary)
                    HStack {
                        Button(model.engineReady ? "安装官方版本" : "安装官方工具") { Task { await model.install() } }
                            .buttonStyle(.borderedProminent)
                        Button("导入官方压缩包…") {
                            let picker = NSOpenPanel()
                            picker.title = "选择 " + EngineInstall.stem + ".tar.gz"
                            picker.prompt = "导入"
                            picker.allowsMultipleSelection = false
                            picker.canChooseDirectories = false
                            picker.allowedContentTypes = [.gzip, .archive]
                            if picker.runModal() == .OK, let url = picker.url { Task { await model.install(archive: url) } }
                        }
                        Link("官方下载", destination: EngineInstall.source)
                    }.disabled(locked)
                    if !model.installProgress.isEmpty {
                        HStack { ProgressView().controlSize(.small); Text(model.installProgress).font(.caption) }
                    }
                }
                Panel {
                    Subhead(title: "使用本机已有的工具")
                    Text("自动识别 Homebrew 和常用 Android SDK 目录。也可以选择含有 scrcpy 或 adb 的文件夹。")
                        .foregroundStyle(Ink.secondary)
                    HStack {
                        Button("选择工具目录…") {
                            if let url = chooseDirectory(title: "选择含 scrcpy 或 adb 的目录") { Task { await model.setToolFolder(url) } }
                        }
                        Button("恢复自动查找") { Task { await model.setToolFolder(nil) } }
                    }.disabled(locked)
                }
            }.padding(24).frame(maxWidth: 950).frame(maxWidth: .infinity)
        }
    }
    private var locked: Bool { model.active || model.wifiBusy || model.scanning || !model.installProgress.isEmpty }
    private func tool(_ name: String, path: URL?, hint: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: path == nil ? "circle.dashed" : "checkmark.circle")
                .foregroundStyle(path == nil ? Color.orange : Ink.accent)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(name == "adb" ? "ADB" : "scrcpy").font(.body.weight(.semibold))
                    Text(model.versions[name] ?? (path == nil ? "未找到" : "已找到")).font(.caption).foregroundStyle(Ink.secondary)
                }
                Text(path?.path ?? hint).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Ink.secondary).textSelection(.enabled)
            }
        }
    }
}

struct LogView: View {
    @ObservedObject var model: DeskModel
    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                SectionTitle(title: "运行日志")
                Spacer()
                Button("复制日志") {
                    let body = model.logs.map { Self.time.string(from: $0.date) + " [" + $0.level.rawValue + "] " + $0.text }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(body, forType: .string)
                }.disabled(model.logs.isEmpty)
                Button("清空") { model.clearLogs() }.disabled(model.logs.isEmpty)
            }
            HStack {
                Button("查询设备信息") { Task { await model.scan(manual: true) } }.disabled(model.scanning || model.wifiBusy || model.tools.adb == nil)
                Spacer()
                Toggle("跟随最新", isOn: $model.followLogs).toggleStyle(.checkbox)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if model.logs.isEmpty { Text("暂无日志").foregroundStyle(Ink.secondary) }
                        ForEach(model.logs) { row in
                            HStack(alignment: .top, spacing: 9) {
                                Text(Self.time.string(from: row.date)).foregroundStyle(Ink.secondary)
                                Text(row.level.rawValue).foregroundStyle(color(row.level))
                                Text(row.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }.id(row.id)
                        }
                    }.font(.system(size: 11, design: .monospaced)).padding(15).frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Ink.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.line))
                .onChange(of: model.logs.last?.id) { id in if model.followLogs, let id { proxy.scrollTo(id, anchor: .bottom) } }
                .onAppear { if model.followLogs, let id = model.logs.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
            }.contextMenu {
                Button("查询设备信息") { Task { await model.scan(manual: true) } }
            }
        }.padding(24)
    }
    private func color(_ level: LogLevel) -> Color {
        switch level { case .info: return Ink.secondary; case .warning: return .orange; case .error: return .red; case .success: return Ink.accent }
    }
}
