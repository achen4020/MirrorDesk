import AppKit
import SwiftUI

struct MainView: View {
    @ObservedObject var model: DeskModel

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 188)
            Rectangle().fill(Ink.line).frame(width: 1).ignoresSafeArea()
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
        .foregroundStyle(Ink.text)
        .background(Backdrop().ignoresSafeArea()).tint(Ink.accent)
        .onChange(of: model.fileConnection) { target in
            model.files.attach(target, load: model.page == .files)
        }
        .alert("操作未完成", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("查看日志") { model.page = .logs; model.notice = nil }
            Button("好", role: .cancel) { model.notice = nil }
        } message: { Text(model.notice ?? "") }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 9) {
                DeskMark()
                Text("映台").font(.system(size: 18, weight: .semibold))
            }.padding(.leading, 10).padding(.top, 14).padding(.bottom, 20)
            railButton(.mirror, icon: "macwindow")
            railButton(.files, icon: "folder.fill")
            railButton(.wireless, icon: "wifi")
            Text("其他").font(.system(size: 11)).foregroundStyle(Ink.secondary)
                .padding(.leading, 12).padding(.top, 16).padding(.bottom, 3)
            railButton(.logs, icon: "text.alignleft")
            railButton(.tools, icon: "gearshape.fill")
            Spacer(minLength: 8)
            themeSwitch.padding(.leading, 6).padding(.bottom, 12)
            HStack(spacing: 10) {
                Image(systemName: "iphone").font(.system(size: 15)).foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(LinearGradient(colors: [Ink.waveDeep.opacity(0.75), Ink.waveDeep],
                                               startPoint: .topLeading, endPoint: .bottomTrailing), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.selected == nil ? "未连接设备" : model.selectedName)
                        .font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Text(model.engineReady ? "投屏工具已就绪" : "待配置投屏工具")
                        .font(.system(size: 11)).foregroundStyle(model.engineReady ? Ink.secondary : Ink.warning).lineLimit(1)
                }
            }.padding(.horizontal, 6).accessibilityElement(children: .combine)
        }.padding(.horizontal, 13).padding(.bottom, 18)
    }

    private var themeSwitch: some View {
        HStack(spacing: 2) {
            ForEach(DeskTheme.allCases, id: \.self) { theme in
                let current = model.theme == theme
                Button { model.theme = theme } label: {
                    Label(theme.label, systemImage: theme.symbol).labelStyle(.iconOnly)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(current ? Ink.text : Ink.secondary)
                        .frame(width: 32, height: 25)
                        .background(current ? Ink.selected : Color.clear, in: Capsule())
                        .contentShape(Capsule())
                }.buttonStyle(.plain).help("外观：" + theme.label)
                    .accessibilityAddTraits(current ? .isSelected : [])
            }
        }.padding(3).overlay(Capsule().strokeBorder(Ink.line))
            .accessibilityElement(children: .contain).accessibilityLabel("外观")
    }

    private func railButton(_ page: DeskPage, icon: String) -> some View {
        let current = model.page == page
        return Button {
            model.page = page
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 18).font(.system(size: 12.5, weight: .medium))
                Text(page.rawValue).font(.system(size: 13, weight: current ? .medium : .regular))
                Spacer()
                if page == .mirror && model.active { Circle().fill(Ink.spot).frame(width: 6, height: 6) }
            }
            .padding(.horizontal, 12).frame(height: 35)
            .foregroundStyle(current ? Ink.text : Ink.secondary)
            .background(current ? Ink.selected : Color.clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

struct MirrorView: View {
    @ObservedObject var model: DeskModel

    var body: some View {
        GeometryReader { area in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Keep the main action in view when the options move below the device card.
                    let wide = area.size.width >= 760
                    header(wide: wide)
                    if wide {
                        HStack(alignment: .top, spacing: 18) {
                            hero.frame(maxHeight: .infinity)
                            choices(wide: true).frame(width: 252).frame(maxHeight: .infinity)
                        }.fixedSize(horizontal: false, vertical: true)
                    } else {
                        hero
                        choices(wide: false)
                    }
                    recentLogs
                }
                .padding(.horizontal, 26).padding(.top, 8).padding(.bottom, 24)
                .frame(maxWidth: 1180).frame(maxWidth: .infinity)
            }
        }
    }

    private func header(wide: Bool) -> some View {
        HStack(spacing: 10) {
            SectionTitle(title: "投屏控制")
            Spacer()
            if !model.devices.isEmpty {
                DeviceMenu(model: model, title: deviceTitle)
            } else {
                Button(model.scanError.isEmpty ? "无线连接" : "查看日志") { model.page = model.scanError.isEmpty ? .wireless : .logs }
                    .buttonStyle(PillButton())
            }
            Button { Task { await model.scan(manual: true) } } label: { Label("刷新设备", systemImage: "arrow.clockwise") }
                .buttonStyle(RoundButton())
                .disabled(model.scanning || model.wifiBusy || model.tools.adb == nil).help("刷新设备和安卓版本（⌘R）")
            if !wide { primaryButton(wide: false).fixedSize() }
        }
    }

    private var deviceTitle: String {
        guard let device = model.selected else { return "选择设备" }
        return model.selectedName + " · " + device.kind.rawValue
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
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Subhead(title: "当前设备")
                Spacer()
                Circle().fill(model.selected?.ready == true || model.active ? Ink.accent : Ink.secondary)
                    .frame(width: 7, height: 7)
                Text(model.active ? model.phase.label : model.selected?.stateName ?? "未连接")
                    .font(.system(size: 12)).foregroundStyle(Ink.secondary)
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(heroTitle).font(.system(size: 27, weight: .medium)).lineLimit(2).minimumScaleFactor(0.75)
                    Text(heroDetail).font(.system(size: 12)).foregroundStyle(Ink.secondary)
                        .lineLimit(5).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if model.networkRemedy != nil {
                        WirelessRemedyButton(model: model).buttonStyle(PillButton()).padding(.top, 4)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                DeviceArt().padding(.top, 8)
            }.padding(.top, 16)
            Spacer(minLength: 26)
            HStack(spacing: 0) {
                StatPicker(label: "视频码率", symbol: "waveform.path", values: [2, 4, 8, 12, 16, 24, 32, 50],
                           selection: $model.options.bitRate) { ("\($0)", "Mbps") }
                Rectangle().fill(Ink.line).frame(width: 1, height: 42)
                StatPicker(label: "分辨率上限", symbol: "aspectratio", values: [0, 720, 1080, 1280, 1600, 1920, 2560],
                           selection: $model.options.maxSize) { $0 == 0 ? ("原始", "大小") : ("\($0)", "px 长边") }
                Rectangle().fill(Ink.line).frame(width: 1, height: 42)
                StatPicker(label: "帧率上限", symbol: "speedometer", values: [15, 24, 30, 45, 60, 90, 120],
                           selection: $model.options.fps) { ("\($0)", "fps") }
            }
            .background(Ink.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .disabled(model.active)
        }
        .padding(20).frame(minHeight: 360)
        .background(alignment: .bottom) { WaveArt().frame(height: 190).padding(.bottom, 56) }
        .background(alignment: .bottom) { Ink.waveDeep.opacity(0.1).frame(height: 56) }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .card()
    }

    private func primaryButton(wide: Bool) -> some View {
        Button {
            if model.active { model.stopMirror() }
            else if !model.engineReady { model.page = .tools }
            else if offersReconnect { Task { await model.reconnectWireless() } }
            else { model.startMirror() }
        } label: {
            Label(primaryTitle, systemImage: model.active ? "stop.fill" : offersReconnect ? "arrow.clockwise" : model.engineReady ? "play.fill" : "arrow.down.circle")
        }.buttonStyle(PillButton(primary: true, wide: wide)).disabled(primaryDisabled)
    }

    private func choices(wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Subhead(title: "投屏选项")
                Spacer()
                if model.active { Text("结束后可修改").font(.caption).foregroundStyle(Ink.secondary) }
            }.padding(.bottom, 8)
            Group {
                ToggleRow(label: "息屏投屏", value: $model.options.screenOff)
                    .help("投屏时熄灭手机屏幕，Mac 继续显示画面。")
                Hairline()
                ToggleRow(label: "窗口置顶", value: $model.options.onTop)
                Hairline()
                ToggleRow(label: "全屏启动", value: $model.options.fullscreen)
                Hairline()
                ToggleRow(label: "转发手机声音", value: $model.options.audio)
                    .help("需要 Android 11 或以上。Android 11 启动时请先解锁手机。")
                Hairline()
                ToggleRow(label: "优先文字输入", value: $model.options.preferText)
                    .help("把字母作为文字输入。在投屏窗口用左 ⌘V 粘贴中文。")
                Hairline()
                recording
            }.disabled(model.active)
            if wide { Spacer(minLength: 16) }
            if wide { primaryButton(wide: true) }
        }.padding(20).card()
    }

    private var primaryDisabled: Bool {
        if model.active { return model.phase == .stopping }
        if offersReconnect { return model.scanning || model.wifiBusy || model.filesBusy || !model.installProgress.isEmpty }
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
        VStack(alignment: .leading, spacing: 8) {
            ToggleRow(label: "录制 MP4", value: $model.options.record)
            if model.options.record {
                HStack(spacing: 7) {
                    Text("时长")
                    TextField("不限", text: $model.options.seconds).inputBox().frame(width: 76)
                        .accessibilityLabel("录制时长")
                    Text("秒")
                }.help("到时结束投屏和录制，留空表示不限时。")
                HStack(spacing: 7) {
                    Text((model.options.outputFolder.path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle).help(model.options.outputFolder.path)
                    Spacer(minLength: 2)
                    Button("更改位置…") {
                        if let folder = chooseDirectory(title: "录屏保存位置", current: model.options.outputFolder) { model.options.folder = folder.path }
                    }.buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                }
            }
        }.font(model.options.record ? .system(size: 12) : .body)
    }

    private var recentLogs: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Subhead(title: "最近日志")
                Spacer()
                if let saved = model.lastRecording {
                    Button("在 Finder 中显示上次录屏") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                        .foregroundStyle(Ink.accent)
                }
                Button { model.page = .logs } label: { Text("查看全部").underline() }.foregroundStyle(Ink.secondary)
            }.buttonStyle(.plain).font(.system(size: 12)).padding(.bottom, 9)
            logRow(Text("时间"), Text("级别"), Text("内容")).font(.system(size: 11.5)).foregroundStyle(Ink.secondary)
                .padding(.bottom, 6)
            if model.logs.isEmpty {
                Hairline()
                Text("等待设备事件").foregroundStyle(Ink.secondary).padding(.vertical, 10)
            }
            ForEach(model.logs.suffix(3).reversed()) { entry in
                Hairline()
                logRow(Text(entry.date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)).monospacedDigit(),
                       Text(entry.level.rawValue).foregroundColor(entry.level.color), Text(entry.text))
                    .padding(.vertical, 9).help(entry.text)
            }
        }
        .font(.system(size: 12.5)).contentShape(Rectangle())
        .contextMenu {
            Button("查询设备信息") { Task { await model.scan(manual: true) } }
        }
    }

    private func logRow(_ time: Text, _ level: Text, _ message: Text) -> some View {
        HStack(spacing: 12) {
            time.frame(width: 72, alignment: .leading)
            level.frame(width: 48, alignment: .leading)
            message.lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension LogLevel {
    var color: Color {
        switch self {
        case .info: return Ink.secondary
        case .success: return Ink.accent
        case .warning: return Ink.warning
        case .error: return Ink.spot
        }
    }
}
