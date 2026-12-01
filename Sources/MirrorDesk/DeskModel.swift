import AppKit
import Foundation
import SwiftUI

enum DeskPage: String, CaseIterable { case mirror = "投屏控制", wireless = "无线连接", logs = "运行日志", tools = "工具设置" }
enum WirelessMethod: String, CaseIterable { case direct = "IP 直连", pairing = "配对码", usb = "USB 转无线" }

@MainActor
final class DeskModel: ObservableObject {
    @Published var page = DeskPage.mirror
    @Published var options: MirrorOptions {
        didSet { if let value = try? JSONEncoder().encode(options) { defaults.set(value, forKey: "mirrorOptions") } }
    }
    @Published private(set) var tools: Toolchain
    @Published private(set) var versions = [String: String]()
    @Published private(set) var engineCompatible = true
    @Published private(set) var devices = [AndroidDevice]()
    @Published private(set) var selectedID: String?
    @Published private(set) var androidVersion = ""
    @Published private(set) var deviceModel = ""
    @Published private(set) var scanError = ""
    @Published private(set) var scanning = false
    @Published private(set) var phase = MirrorPhase.idle
    @Published private(set) var activeName = ""
    @Published private(set) var frameSize = ""
    @Published private(set) var logs = [LogEntry]()
    @Published var followLogs = true
    @Published var notice: String?
    @Published private(set) var lastRecording: URL?
    @Published private(set) var installProgress = ""
    @Published private(set) var wifiBusy = false
    @Published private(set) var wifiMessage = ""
    @Published private(set) var wifiError = false
    @Published var wifiMethod = WirelessMethod.direct
    @Published var host: String
    @Published var connectPort: String
    @Published var usbPort: String
    @Published var pairPort = ""
    @Published var pairCode = ""

    private let defaults: UserDefaults
    private var customFolder: String
    private var wantedID: String?
    private var detailID: String?
    private var detailGeneration = UUID()
    private var mirror: MirrorProcess?
    private var mirrorID: UUID?
    private var sessionRecording: URL?
    private var recordingComplete = false
    private var lastSessionError = ""
    private var startupFallback: [String]?
    var afterStop: (() -> Void)?

    init(defaults: UserDefaults = .standard, fixedTools: Toolchain? = nil) {
        self.defaults = defaults
        let stored = defaults.data(forKey: "mirrorOptions")
        options = stored.flatMap { try? JSONDecoder().decode(MirrorOptions.self, from: $0) } ?? MirrorOptions()
        let folder = defaults.string(forKey: "toolFolder") ?? ""
        customFolder = folder
        tools = fixedTools ?? Toolchain.detect(customFolder: folder)
        wantedID = defaults.string(forKey: "selectedID")
        host = defaults.string(forKey: "wirelessHost") ?? ""
        connectPort = defaults.string(forKey: "wirelessPort") ?? "5555"
        usbPort = defaults.string(forKey: "usbPort") ?? "5555"
    }

    var selected: AndroidDevice? { devices.first { $0.id == selectedID } }
    var active: Bool { phase != .idle }
    var engineReady: Bool { tools.ready && engineCompatible && versions["adb"] != "无法运行" }
    var selectedName: String { deviceModel.isEmpty ? selected?.model ?? "" : deviceModel }

    func log(_ text: String, _ level: LogLevel = .info) {
        logs.append(LogEntry(level: level, text: text))
        if logs.count > 450 { logs.removeFirst(logs.count - 450) }
    }

    func clearLogs() { logs.removeAll() }

    func report(_ error: Error) {
        let message = error.localizedDescription
        notice = message
        log(message, .error)
    }

    func monitor() async {
        await inspectTools()
        log(tools.adb == nil ? "等待安装投屏工具。" : "已开始检测 Android 设备。")
        while !Task.isCancelled {
            await scan()
            do { try await Task.sleep(nanoseconds: scanError.isEmpty ? 4_000_000_000 : 15_000_000_000) }
            catch { return }
        }
    }

    func inspectTools() async {
        let inspected = tools
        var result: [String: String] = [:]
        var compatible = true
        if let adb = inspected.adb {
            if let reply = try? await Command.run(adb, ["version"]).checked("查询 ADB 版本") {
                result["adb"] = reply.components(separatedBy: .newlines).first { $0.hasPrefix("Version ") }
                    ?? reply.components(separatedBy: .newlines).first
            } else { result["adb"] = "无法运行" }
        }
        if let scrcpy = inspected.scrcpy {
            if let reply = try? await Command.run(scrcpy, ["--version"], environment: inspected.environment).checked("查询 scrcpy 版本"),
               let line = reply.components(separatedBy: .newlines).first(where: { $0.hasPrefix("scrcpy ") }) {
                let version = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                result["scrcpy"] = version
                compatible = (Int(version.prefix(while: { $0.isNumber })) ?? 0) >= 3
            } else { result["scrcpy"] = "无法运行"; compatible = false }
        }
        guard tools == inspected else { return }
        versions = result
        engineCompatible = compatible
    }

    func scan(manual: Bool = false) async {
        guard tools.adb != nil, !scanning else { return }
        scanning = true
        defer { scanning = false }
        let inspected = tools
        do {
            let reply = try await inspected.runADB(["devices", "-l"]).checked("读取设备列表")
            guard inspected == tools, !Task.isCancelled else { return }
            let found = AndroidDevice.parse(reply)
            let changed = devices != found
            if changed || manual || !scanError.isEmpty { log("检测到 \(found.count) 台设备。") }
            scanError = ""
            if changed { devices = found }
            if !active {
                let desired = wantedID.flatMap { id in found.first { $0.id == id } }
                let device = desired ?? selected ?? found.first(where: \.ready) ?? found.first
                if device?.id != selectedID { applySelection(device?.id) }
                if desired != nil { wantedID = nil }
            }
            if manual { detailID = nil }
            if selected?.ready == true, let id = selectedID, detailID != id {
                await readDetails(id)
            } else if selected?.ready != true { resetDetails() }
            if manual, let device = selected {
                let version = androidVersion.isEmpty ? "版本未知" : "Android " + androidVersion
                log([selectedName, device.id, device.kind.rawValue, version, device.stateName, phase.label].joined(separator: " · "))
            }
        } catch {
            guard inspected == tools, !Task.isCancelled else { return }
            let message = error.localizedDescription
            if scanError != message || manual { log(message, .error) }
            scanError = message
            devices = []
            if !active { applySelection(nil) }
        }
    }

    func select(_ id: String) {
        guard !active, devices.contains(where: { $0.id == id }) else { return }
        wantedID = nil
        applySelection(id)
        defaults.set(id, forKey: "selectedID")
        if selected?.ready == true { Task { await readDetails(id) } }
    }

    private func applySelection(_ id: String?) {
        selectedID = id
        resetDetails()
    }

    private func resetDetails() {
        detailGeneration = UUID()
        detailID = nil
        androidVersion = ""
        deviceModel = ""
    }

    private func readDetails(_ id: String) async {
        detailID = id
        let generation = UUID()
        detailGeneration = generation
        let inspected = tools
        async let model = try? inspected.runADB(["-s", id, "shell", "getprop", "ro.product.model"]).checked("读取型号")
        async let version = try? inspected.runADB(["-s", id, "shell", "getprop", "ro.build.version.release"]).checked("读取安卓版本")
        let (name, number) = await (model, version)
        guard selectedID == id, detailGeneration == generation else { return }
        deviceModel = name ?? ""
        androidVersion = number ?? ""
    }

    func startMirror() {
        guard !active, !wifiBusy, installProgress.isEmpty else { return }
        guard engineReady, let executable = tools.scrcpy else { page = .tools; return }
        guard let selected, selected.ready else { return }
        do {
            let recording = options.nextRecording()
            let args = try options.arguments(for: selected, recording: recording)
            if let recording {
                try FileManager.default.createDirectory(at: recording.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard FileManager.default.isWritableFile(atPath: recording.deletingLastPathComponent().path) else {
                    throw DeskError("无法写入所选文件夹，请更换录屏保存位置。")
                }
            }
            try launch(executable, arguments: args)
            startupFallback = selected.kind == .wireless ? args + ["--force-adb-forward"] : nil
            phase = .starting
            activeName = selectedName
            sessionRecording = recording
            recordingComplete = false
            lastSessionError = ""
            notice = nil
            log("正在启动 " + selectedName + " 的投屏。")
        } catch { report(error) }
    }

    private func launch(_ executable: URL, arguments: [String]) throws {
        let id = UUID()
        let child = try MirrorProcess(executable: executable, arguments: arguments, environment: tools.environment,
            onLine: { [weak self] in self?.handleLine($0, id: id) },
            onExit: { [weak self] in self?.finishMirror($0, id: id) })
        try child.start()
        mirror = child
        mirrorID = id
    }

    private func handleLine(_ line: String, id: UUID) {
        guard mirrorID == id else { return }
        let lower = line.lowercased()
        var level: LogLevel = .info
        if lower.contains("error:") { level = .error; lastSessionError = line }
        else if lower.contains("warn:") || lower.contains("warning:") { level = .warning }
        if let dimensions = textureDimensions(in: line) {
            frameSize = dimensions
            startupFallback = nil
            if phase == .starting { phase = .running }
        }
        if lower.contains("recording complete to ") { recordingComplete = true }
        log(line, level)
    }

    func stopMirror() {
        guard active, phase != .stopping else { return }
        phase = .stopping
        mirror?.stop()
    }

    private func finishMirror(_ status: Int32, id: UUID) {
        guard mirrorID == id else { return }
        let fallback = startupFallback
        startupFallback = nil
        if status != 0, phase == .starting, lastSessionError.localizedCaseInsensitiveContains("server connection failed"),
           let fallback, let engine = tools.scrcpy,
           sessionRecording.map({ !FileManager.default.fileExists(atPath: $0.path) }) ?? true {
            log("无线投屏握手中断，正在通过 ADB 正向转发重试一次。", .warning)
            lastSessionError = ""
            do { try launch(engine, arguments: fallback); return }
            catch { lastSessionError = error.localizedDescription }
        }
        let stopped = phase == .stopping
        phase = .idle
        mirror = nil
        mirrorID = nil
        activeName = ""
        frameSize = ""
        if let url = sessionRecording,
           let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
            if recordingComplete {
                lastRecording = url
                log("录屏已保存至 " + url.path, .success)
            } else {
                log("录屏未确认完整写入，请检查 " + url.path, .warning)
            }
        }
        sessionRecording = nil
        if status != 0 && !stopped {
            let reason = lastSessionError.isEmpty ? "投屏退出，退出码 \(status)。" : lastSessionError
            report(DeskError(reason + "\n请查看运行日志并确认手机仍已授权。"))
        } else { log("投屏已结束。", .success) }
        let done = afterStop
        afterStop = nil
        done?()
    }

    func setToolFolder(_ url: URL?) async {
        guard !active, installProgress.isEmpty, !wifiBusy else { return }
        if let url {
            let locatable = ["adb", "scrcpy"].contains { FileManager.default.isExecutableFile(atPath: url.appendingPathComponent($0).path) }
            guard locatable else { report(DeskError("这个目录中没有找到 scrcpy 或 adb 可执行文件。")); return }
        }
        customFolder = url?.path ?? ""
        defaults.set(customFolder, forKey: "toolFolder")
        await reloadTools()
    }

    func reloadTools() async {
        guard !active, !wifiBusy else { return }
        tools = Toolchain.detect(customFolder: customFolder)
        detailID = nil
        await inspectTools()
        await scan(manual: true)
    }

    func install(archive: URL? = nil) async {
        guard installProgress.isEmpty, !active, !wifiBusy else { return }
        installProgress = "正在准备…"
        defer { installProgress = "" }
        do {
            try await EngineInstall.install(archive: archive) { self.installProgress = $0 }
            customFolder = ""
            defaults.removeObject(forKey: "toolFolder")
            await reloadTools()
            log("官方投屏工具已就绪。", .success)
            page = .mirror
        } catch { report(DeskError("投屏工具安装未完成。\n" + error.localizedDescription + "\n可以重试，或在「工具设置」中导入官方压缩包。")) }
    }

    func wirelessAction(disconnect target: AndroidDevice? = nil) async {
        guard !wifiBusy, !active, installProgress.isEmpty, tools.adb != nil else { return }
        wifiBusy = true
        wifiError = false
        wifiMessage = "正在连接设备…"
        defer { wifiBusy = false }
        do {
            if let target {
                guard target.kind == .wireless, devices.contains(target) else { throw DeskError("请先选择一台无线设备。") }
                let reply = try await tools.runADB(["disconnect", target.id]).checked("断开无线连接")
                guard reply.lowercased().contains("disconnected") else { throw DeskError(reply) }
                wifiMessage = "已断开 " + target.id
            } else {
                switch wifiMethod {
                case .direct:
                    let endpoint = try WirelessAddress.endpoint(host: host, port: connectPort)
                    try await tools.connect(to: endpoint)
                    rememberedConnection(endpoint: endpoint)
                    wifiMessage = "已连接 \(endpoint)，可前往投屏控制。"
                case .pairing:
                    let endpoint = try WirelessAddress.endpoint(host: host, port: pairPort)
                    wifiMessage = "正在向手机提交配对码…"
                    try await tools.pair(at: endpoint, code: pairCode)
                    pairCode = ""
                    defaults.set(host, forKey: "wirelessHost")
                    wifiMethod = .direct
                    connectPort = ""
                    wifiMessage = "配对成功。若设备尚未自动出现，请填写手机「无线调试」主页上的连接端口。"
                case .usb:
                    guard let device = selected else { throw DeskError("请先连接并选择一台已授权的 USB 设备。") }
                    let endpoint = try await tools.switchToWiFi(device, port: usbPort) { self.wifiMessage = $0 }
                    if let colon = endpoint.lastIndex(of: ":") {
                        host = String(endpoint[..<colon])
                        connectPort = String(endpoint[endpoint.index(after: colon)...])
                    }
                    rememberedConnection(endpoint: endpoint)
                    defaults.set(usbPort, forKey: "usbPort")
                    wifiMessage = "无线连接已确认。现在可以拔下数据线，前往投屏控制。"
                }
            }
            log(wifiMessage, .success)
            await scan(manual: true)
        } catch {
            wifiError = true
            wifiMessage = error.localizedDescription
            log(wifiMessage, .error)
        }
    }

    private func rememberedConnection(endpoint: String) {
        wantedID = endpoint
        defaults.set(endpoint, forKey: "selectedID")
        defaults.set(host, forKey: "wirelessHost")
        defaults.set(connectPort, forKey: "wirelessPort")
    }
}
