import AppKit
import SwiftUI

struct MainView: View {
    @ObservedObject var model: DeskModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    DeskMark()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("映台").font(.system(size: 19, weight: .bold))
                        Text("Android 投屏").font(.system(size: 11)).foregroundStyle(Ink.secondary)
                    }
                }.padding(.horizontal, 9).padding(.bottom, 29)
                railButton(.mirror, icon: "macwindow")
                railButton(.files, icon: "folder")
                railButton(.wireless, icon: "wifi")
                railButton(.logs, icon: "text.alignleft")
                Spacer()
                railButton(.tools, icon: "slider.horizontal.3")
                Divider().padding(.vertical, 9)
                HStack(spacing: 7) {
                    Circle().fill(model.engineReady ? Ink.accent : .orange).frame(width: 7, height: 7)
                    Text(model.engineReady ? "投屏工具已就绪" : "待配置投屏工具")
                        .font(.caption).foregroundStyle(Ink.secondary)
                }.padding(.horizontal, 10)
            }
            .padding(.horizontal, 12).padding(.top, 25).padding(.bottom, 18)
            .frame(width: 166).background(Ink.rail)
            Rectangle().fill(Ink.line).frame(width: 1)
            Group {
                switch model.page {
                case .mirror: MirrorView(model: model)
                case .files: PhoneFilesView(model: model, files: model.files)
                case .wireless: WirelessView(model: model)
                case .logs: LogView(model: model)
                case .tools: ToolsView(model: model)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 765, minHeight: 500)
        .background(Ink.canvas).tint(Ink.accent)
        .onChange(of: model.fileConnection) { target in
            model.files.attach(target, load: model.page == .files)
        }
        .alert("操作未完成", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("查看日志") { model.page = .logs; model.notice = nil }
            Button("好", role: .cancel) { model.notice = nil }
        } message: { Text(model.notice ?? "") }
    }

    private func railButton(_ page: DeskPage, icon: String) -> some View {
        Button {
            model.page = page
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 20).font(.system(size: 14, weight: .medium))
                Text(page.rawValue).font(.system(size: 13, weight: model.page == page ? .semibold : .regular))
                Spacer()
                if page == .mirror && model.active { Circle().fill(Ink.accent).frame(width: 6, height: 6) }
            }
            .padding(.horizontal, 11).frame(height: 35)
            .foregroundStyle(model.page == page ? Ink.accent : Color.primary)
            .background(model.page == page ? Ink.selected : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
        .accessibilityAddTraits(model.page == page ? .isSelected : [])
    }
}

struct MirrorView: View {
    @ObservedObject var model: DeskModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                HStack {
                    SectionTitle(title: "投屏控制")
                    Spacer()
                    Button { Task { await model.scan(manual: true) } } label: { Label("刷新设备", systemImage: "arrow.clockwise") }
                        .disabled(model.scanning || model.wifiBusy || model.tools.adb == nil).help("刷新设备和安卓版本（⌘R）")
                }
                hero
                HStack {
                    Subhead(title: "画面参数")
                    Spacer()
                    if model.active { Text("结束投屏后可修改").font(.caption).foregroundStyle(Ink.secondary) }
                }.padding(.top, 2)
                HStack(spacing: 10) {
                    ConfigPicker(label: "视频码率", symbol: "waveform.path", values: [2, 4, 8, 12, 16, 24, 32, 50], selection: $model.options.bitRate) { "\($0) Mbps" }
                    ConfigPicker(label: "分辨率上限", symbol: "aspectratio", values: [0, 720, 1080, 1280, 1600, 1920, 2560], selection: $model.options.maxSize) { $0 == 0 ? "原始大小" : "长边 \($0) px" }
                    ConfigPicker(label: "帧率上限", symbol: "speedometer", values: [15, 24, 30, 45, 60, 90, 120], selection: $model.options.fps) { "\($0) fps" }
                }.disabled(model.active)
                Panel {
                    HStack {
                        Subhead(title: "启动与控制")
                        Spacer()
                        Text("手机屏幕").font(.caption).foregroundStyle(Ink.secondary)
                        Picker("启动时手机屏幕", selection: $model.options.screenOff) {
                            Text("亮屏").tag(false)
                            Text("息屏").tag(true)
                        }.labelsHidden().pickerStyle(.segmented).frame(width: 116)
                    }
                    Divider()
                    HStack(spacing: 25) {
                        VStack(spacing: 8) {
                            ToggleRow(label: "窗口置顶", symbol: "pin", value: $model.options.onTop)
                            ToggleRow(label: "转发手机声音", symbol: "speaker.wave.2", value: $model.options.audio)
                                .help("需要 Android 11 或以上。Android 11 启动时请先解锁手机。")
                        }
                        Divider()
                        VStack(spacing: 8) {
                            ToggleRow(label: "全屏启动", symbol: "arrow.up.left.and.arrow.down.right", value: $model.options.fullscreen)
                            ToggleRow(label: "优先文字输入", symbol: "keyboard", value: $model.options.preferText)
                                .help("把字母作为文字输入。在投屏窗口用左 ⌘V 粘贴中文。")
                        }
                    }
                }.disabled(model.active)
                recording
                Panel(padding: 13) {
                    HStack {
                        Label("实时日志", systemImage: "text.alignleft").font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Button("查看全部") { model.page = .logs }.buttonStyle(.link).font(.caption)
                    }
                    if let entry = model.logs.last {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(entry.date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute().second())
                                .monospacedDigit()
                            Text(entry.text).lineLimit(1).truncationMode(.tail)
                        }.font(.caption).foregroundStyle(Ink.secondary)
                    } else { Text("等待设备事件").font(.caption).foregroundStyle(Ink.secondary) }
                }.contextMenu {
                    Button("查询设备信息") { Task { await model.scan(manual: true) } }
                }
                if let saved = model.lastRecording {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([saved]) } label: {
                        Label("在 Finder 中显示上次录屏", systemImage: "folder")
                    }.buttonStyle(.link)
                }
            }
            .padding(24).frame(maxWidth: 1050)
            .frame(maxWidth: .infinity)
        }
    }

    private var heroTitle: String {
        if model.active { return model.activeName }
        if model.selected != nil { return model.selectedName }
        if model.tools.adb == nil { return "准备连接 Android" }
        if !model.scanError.isEmpty { return "设备服务不可用" }
        if !model.engineReady { return "准备连接 Android" }
        if model.hasWirelessTarget { return model.wifiBusy ? "正在重新连接无线设备" : "等待无线设备连接" }
        return "等待设备连接"
    }

    private var heroDetail: String {
        if model.hasWirelessTarget, model.selected?.ready != true, model.scanError.isEmpty,
           !model.wifiMessage.isEmpty { return model.wifiMessage }
        if let device = model.selected {
            if !device.ready {
                return device.state == "unauthorized" || device.state == "authorizing" ? "请解锁手机，允许这台 Mac 进行 USB 或无线调试。" : "设备当前为" + device.stateName + "，请重新连接。"
            }
            let version = model.androidVersion.isEmpty ? "Android" : "Android " + model.androidVersion
            return [device.kind.rawValue, version, model.frameSize, device.id].filter { !$0.isEmpty }.joined(separator: "  ·  ")
        }
        if model.tools.adb == nil { return "安装投屏工具后，用数据线或 Wi-Fi 连接手机。" }
        if !model.scanError.isEmpty { return "ADB 未能读取设备列表，详细原因可在运行日志中查看。" }
        if !model.engineReady { return "先设置投屏工具，再用数据线或 Wi-Fi 连接手机。" }
        return "用数据线连接手机，打开 USB 调试，并在手机上允许授权。"
    }

    private var hero: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Circle().fill(model.selected?.ready == true || model.active ? Color(red: 0.70, green: 0.96, blue: 0.69) : .white.opacity(0.5))
                        .frame(width: 7, height: 7)
                    Text(model.active ? model.phase.label : model.selected?.stateName ?? "当前设备")
                        .font(.system(size: 11, weight: .semibold))
                }.foregroundStyle(.white.opacity(0.77))
                Text(heroTitle).font(.system(size: 25, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Text(heroDetail).foregroundStyle(.white.opacity(0.83)).font(.system(size: 12))
                    .lineLimit(3).textSelection(.enabled)
                HStack(spacing: 12) {
                    Button {
                        if model.active { model.stopMirror() }
                        else if !model.engineReady { model.page = .tools }
                        else if offersReconnect { Task { await model.reconnectWireless() } }
                        else { model.startMirror() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: model.active ? "stop.fill" : offersReconnect ? "arrow.clockwise" : model.engineReady ? "play.fill" : "arrow.down.circle")
                            Text(primaryTitle)
                        }
                        .font(.system(size: 12, weight: .semibold)).padding(.horizontal, 13).padding(.vertical, 7)
                        .foregroundStyle(Color(red: 0.07, green: 0.22, blue: 0.16))
                        .background(Color(red: 0.79, green: 0.93, blue: 0.70), in: RoundedRectangle(cornerRadius: 7))
                        .opacity(primaryDisabled ? 0.56 : 1)
                    }.buttonStyle(.plain).disabled(primaryDisabled)
                    if model.networkRemedy != nil {
                        WirelessRemedyButton(model: model).buttonStyle(.bordered).colorScheme(.dark)
                    }
                    if !model.devices.isEmpty {
                        DeviceMenu(model: model, title: "选择设备").colorScheme(.dark)
                    } else {
                        Button(model.scanError.isEmpty ? "无线连接" : "查看日志") { model.page = model.scanError.isEmpty ? .wireless : .logs }
                            .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                    }
                }.padding(.top, 4)
            }
            Spacer(minLength: 0)
            DeviceArt().frame(width: 135, height: 94)
        }
        .padding(.horizontal, 22).padding(.vertical, 17)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, minHeight: 151, alignment: .leading)
        .background(LinearGradient(colors: [Color(red: 0.065, green: 0.20, blue: 0.19),
                                            Color(red: 0.14, green: 0.33, blue: 0.27)],
                                   startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 14))
    }

    private var primaryDisabled: Bool {
        if model.active { return model.phase == .stopping }
        if offersReconnect { return model.scanning || model.wifiBusy || !model.installProgress.isEmpty }
        return model.wifiBusy || !model.installProgress.isEmpty || (model.engineReady && model.selected?.ready != true)
    }

    private var primaryTitle: String {
        if model.active { return "停止投屏" }
        if !model.engineReady { return "设置投屏工具" }
        if offersReconnect && model.needsWirelessConfirmation { return "确认设备" }
        return offersReconnect ? "重新连接" : "开始投屏"
    }

    private var offersReconnect: Bool {
        model.engineReady && model.hasWirelessTarget && model.selected?.ready != true
    }

    private var recording: some View {
        Panel {
            HStack {
                Subhead(title: "会话录屏")
                Spacer()
                Text("投屏时录制 MP4").font(.caption).foregroundStyle(Ink.secondary)
                Toggle("投屏时录制 MP4", isOn: $model.options.record).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            if model.options.record {
                Divider()
                HStack {
                    Text("录制时长")
                    TextField("不限", text: $model.options.seconds).frame(width: 66).textFieldStyle(.roundedBorder)
                    Text("秒，到时结束投屏和录制").font(.caption).foregroundStyle(Ink.secondary)
                    Spacer()
                }
                HStack {
                    Image(systemName: "folder").foregroundStyle(Ink.secondary)
                    Text((model.options.outputFolder.path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle).font(.caption).help(model.options.outputFolder.path)
                    Spacer()
                    Button("更改位置…") {
                        if let folder = chooseDirectory(title: "录屏保存位置", current: model.options.outputFolder) { model.options.folder = folder.path }
                    }
                }
            }
        }.disabled(model.active)
    }
}
