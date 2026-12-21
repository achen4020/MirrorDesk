import AppKit
import Foundation
import SwiftUI

enum DeskPage: String, CaseIterable { case mirror = "投屏控制", files = "手机文件", wireless = "无线连接", logs = "运行日志", tools = "工具设置" }
enum WirelessMethod: String, CaseIterable { case direct = "IP 直连", pairing = "配对码", usb = "USB 转无线" }
enum DeskTheme: String, CaseIterable {
    case system, light, dark

    static let key = "theme"
    static func stored(in defaults: UserDefaults) -> DeskTheme {
        defaults.string(forKey: key).flatMap(DeskTheme.init) ?? .system
    }

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}
enum WirelessRemedy: Equatable { case openSettings, restartADB, pair(host: String) }

private enum WirelessRetry: Equatable {
    case saved
    case form(WirelessMethod, host: String, port: String)
}

@MainActor
final class DeskModel: ObservableObject {
    let files = PhoneBrowser()
    @Published var page = DeskPage.mirror
    @Published var theme: DeskTheme {
        didSet { defaults.set(theme.rawValue, forKey: DeskTheme.key) }
    }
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
    // Mirrors files.busy for views that don't observe the browser.
    @Published private(set) var filesBusy = false
    @Published private(set) var wifiBusy = false
    @Published private(set) var wifiMessage = ""
    @Published private(set) var wifiError = false
    @Published private(set) var networkRemedy: WirelessRemedy?
    @Published private(set) var savedWireless: SavedWirelessDevice?
    @Published var wifiMethod = WirelessMethod.direct
    @Published var host: String
    @Published var connectPort: String
    @Published var usbPort: String
    @Published var pairPort = ""
    @Published var pairCode = ""

    private let defaults: UserDefaults
    private let fixedTools: Toolchain?
    private let probe: @MainActor (String) async -> WirelessPath
    private let engineInstaller: @MainActor (URL?, @escaping @MainActor (String) -> Void) async throws -> Void
    private let retryBaseSeconds: Int
    private var pendingRepair: (failure: ADBAddressFailure, retry: WirelessRetry)?
    private var pendingForm: WirelessRetry?
    // Kept when a USB switch enabled the port but couldn't connect yet, so a
    // retry by address still has to reach the same phone.
    private var usbHandoff: SavedWirelessDevice?
    private var lastRepairEndpoint: String?
    private var customFolder: String
    private var wantedID: String?
    private var verifiedWireless: AndroidDevice?
    private var awaitingPairedService = false
    private var nextRecovery = ContinuousClock.now
    private var retrySeconds: Int
    private var connectionRevision = UUID()
    private var manualScanPending = false
    private var detailID: String?
    private var detailGeneration = UUID()
    private var mirror: MirrorProcess?
    private var mirrorID: UUID?
    private var sessionRecording: URL?
    private var recordingComplete = false
    private var lastSessionError = ""
    private var startupFallback: [String]?
    private var sessionDevice: AndroidDevice?
    private var startupRetry: Task<Void, Never>?
    var afterStop: (() -> Void)?

    init(defaults: UserDefaults = .standard, fixedTools: Toolchain? = nil,
         probe: @escaping @MainActor (String) async -> WirelessPath = WirelessPath.check,
         engineInstaller: @escaping @MainActor (URL?, @escaping @MainActor (String) -> Void) async throws -> Void = EngineInstall.install,
         retryBaseSeconds: Int = 5) {
        self.defaults = defaults
        self.fixedTools = fixedTools
        self.probe = probe
        self.engineInstaller = engineInstaller
        self.retryBaseSeconds = max(1, retryBaseSeconds)
        self.retrySeconds = max(1, retryBaseSeconds)
        theme = DeskTheme.stored(in: defaults)
        let stored = defaults.data(forKey: "mirrorOptions")
        options = stored.flatMap { try? JSONDecoder().decode(MirrorOptions.self, from: $0) } ?? MirrorOptions()
        let folder = defaults.string(forKey: "toolFolder") ?? ""
        customFolder = folder
        tools = fixedTools ?? Toolchain.detect(customFolder: folder)
        let storedID = defaults.string(forKey: "selectedID")
        wantedID = storedID
        savedWireless = defaults.data(forKey: "wirelessDevice").flatMap { try? JSONDecoder().decode(SavedWirelessDevice.self, from: $0) }
            ?? storedID.flatMap { SavedWirelessDevice(id: $0) }
        let previous = storedID.flatMap(WirelessAddress.parts)
        host = defaults.string(forKey: "wirelessHost") ?? previous?.host ?? ""
        connectPort = defaults.string(forKey: "wirelessPort") ?? previous?.port ?? "5555"
        usbPort = defaults.string(forKey: "usbPort") ?? "5555"
        files.$progress.map { !$0.isEmpty }.removeDuplicates().assign(to: &$filesBusy)
    }

    var selected: AndroidDevice? { devices.first { $0.id == selectedID } }
    var fileConnection: AndroidFiles? {
        guard let device = selected, device.ready, tools.adb != nil else { return nil }
        if device.kind == .wireless, device != verifiedWireless { return nil }
        return AndroidFiles(tools: tools, device: device, wireless: device.kind == .wireless ? savedWireless : nil)
    }
    var active: Bool { phase != .idle }
    // A file job or an open editor depends on the current device and tools.
    private var filesInUse: Bool { files.busy || files.editor != nil }
    var engineReady: Bool { tools.ready && engineCompatible && versions["adb"] != "无法运行" }
    var selectedName: String { deviceModel.isEmpty ? selected?.model ?? "" : deviceModel }
    var hasWirelessTarget: Bool { savedWireless != nil || pendingForm != nil }
    var needsWirelessConfirmation: Bool {
        if let pendingForm { return wifiMethod != .direct || pendingForm != currentForm }
        return savedWireless?.hasIdentity == false && verifiedWireless == nil
    }

    func reconnectWireless() async {
        if needsWirelessConfirmation { page = .wireless }
        else if pendingForm != nil { await wirelessAction() }
        else { await scan(manual: true) }
    }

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
                if inspected.server == nil { result["scrcpy"] = "缺少 scrcpy-server"; compatible = false }
            } else { result["scrcpy"] = "无法运行"; compatible = false }
        }
        guard tools == inspected else { return }
        if result["adb"] == "无法运行", fixedTools == nil, customFolder.isEmpty {
            let fallback = Toolchain.detect(customFolder: "", preferManagedADB: true)
            if let managedADB = fallback.adb, managedADB != inspected.adb {
                tools = fallback
                await inspectTools()
                return
            }
        }
        versions = result
        engineCompatible = compatible
    }

    func scan(manual: Bool = false) async {
        guard tools.adb != nil, !wifiBusy else { return }
        if scanning {
            if manual { manualScanPending = true }
            return
        }
        scanning = true
        defer {
            scanning = false
            if manualScanPending {
                manualScanPending = false
                Task { await scan(manual: true) }
            }
        }
        let inspected = tools
        let revision = connectionRevision
        do {
            let found = try await inspected.listedDevices()
            guard inspected == tools, revision == connectionRevision, !wifiBusy, !Task.isCancelled else { return }
            let changed = devices != found
            if changed || manual || !scanError.isEmpty { log("检测到 \(found.count) 台设备。") }
            scanError = ""
            if changed { devices = found }
            // Recovery may reconnect or switch devices, so it waits for a running file job.
            if !active, !files.busy, installProgress.isEmpty {
                if let target = savedWireless {
                    await restoreIfNeeded(target, found: found, manual: manual, changed: changed)
                } else {
                    // Keep ADB's list available for explicit selection. After a
                    // disconnect it may immediately re-publish the same phone by alias.
                    let paused = pendingForm != nil || defaults.bool(forKey: "wirelessRecoveryPaused")
                    let eligible = found.filter { !paused || $0.kind != .wireless }
                    let desired = eligible.first { $0.id == wantedID }
                    let device = desired ?? eligible.first { $0.id == selectedID } ?? eligible.first(where: \.ready) ?? eligible.first
                    if let device, device.ready, device.kind == .wireless, let target = SavedWirelessDevice(id: device.id) {
                        await restoreIfNeeded(target, found: found, manual: manual, changed: changed)
                    } else {
                        if device?.id != selectedID { applySelection(device?.id) }
                        if desired != nil { wantedID = nil }
                    }
                }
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
            guard inspected == tools, revision == connectionRevision, !wifiBusy, !Task.isCancelled else { return }
            let message = error.localizedDescription
            if scanError != message || manual { log(message, .error) }
            scanError = message
            devices = []
            // One failed poll doesn't end a session or a file job. Both resume
            // with the same transport once ADB lists it again.
            if !active, !files.busy {
                if selectedID != nil, savedWireless == nil { wantedID = selectedID }
                verifiedWireless = nil
                applySelection(nil)
            }
        }
    }

    func select(_ id: String) {
        guard !active, !wifiBusy, !filesInUse, installProgress.isEmpty,
              let device = devices.first(where: { $0.id == id }) else { return }
        connectionRevision = UUID()
        if device.kind == .wireless {
            guard device.ready, let target = SavedWirelessDevice(id: id) else { return }
            // Commit a selection only after ADB confirms the live transport.
            wifiBusy = true
            Task {
                defer { wifiBusy = false }
                do {
                    try await activateWireless(target, found: tools.listedDevices(), updateForm: true, allowConnect: false)
                    wifiError = false
                    wifiMessage = "已连接 " + (selectedID ?? id) + "，可以开始投屏。"
                    log(wifiMessage, .success)
                    if let selectedID { await readDetails(selectedID) }
                } catch {
                    wifiError = true
                    wifiMessage = error.localizedDescription
                    log(wifiMessage, .warning)
                }
            }
            return
        }
        storeWireless(nil)
        verifiedWireless = nil
        wantedID = nil
        applySelection(id)
        defaults.set(id, forKey: "selectedID")
        if device.ready { Task { await readDetails(id) } }
    }

    private func restoreIfNeeded(_ target: SavedWirelessDevice, found: [AndroidDevice], manual: Bool, changed: Bool) async {
        let current = found.first { $0.id == target.id }
        // Don't replace a manual attempt with a background connect to the old IP.
        // Keep a still-live verified selection until the new one succeeds.
        if pendingForm != nil {
            if selectedID != nil, current == nil || current != verifiedWireless {
                verifiedWireless = nil
                applySelection(nil)
            }
            return
        }
        if !manual || !target.hasIdentity, let current, current.ready, current == verifiedWireless {
            if selectedID != current.id { applySelection(current.id) }
            return
        }
        verifiedWireless = nil
        let offline = current?.ready == false ? current?.id : nil
        if selectedID != offline { applySelection(offline) }
        if needsWirelessConfirmation {
            wifiError = true
            wifiMessage = "上次只保存了连接地址。请在「无线连接」中核对 IP 和端口，或从设备列表选择当前设备。"
            return
        }
        // Backoff applies to adb connect, not to devices that just came online.
        let allowConnect = manual || (networkRemedy == nil && ContinuousClock.now >= nextRecovery)
        guard allowConnect || (changed && found.contains { $0.kind == .wireless && $0.ready }) else { return }
        let previous = wifiMessage
        wifiBusy = true
        wifiMessage = "正在重新连接上次的无线设备…"
        defer { wifiBusy = false }
        do {
            try await activateWireless(target, found: found, updateForm: false, allowConnect: allowConnect)
            wifiError = false
            wifiMessage = "已连接 " + (selectedID ?? target.id) + "，可以开始投屏。"
            log(wifiMessage, .success)
        } catch WirelessLookupError.notOnline where !allowConnect {
            wifiMessage = previous
        } catch WirelessLookupError.missingService where target.serviceID != nil && target.endpoint == nil && target.serial == nil {
            wifiError = false
            wifiMessage = awaitingPairedService ? Self.pairingSuccess : "正在等待设备广播无线调试端口，也可以在「无线连接」中填写当前地址。"
        } catch {
            guard !Task.isCancelled else { return }
            nextRecovery = .now.advanced(by: .seconds(retrySeconds))
            retrySeconds = min(60, retrySeconds * 2)
            await presentWirelessError(error, retry: .saved)
            if manual || previous != wifiMessage { log(wifiMessage, .warning) }
        }
    }

    private func activateWireless(_ target: SavedWirelessDevice, found: [AndroidDevice], updateForm: Bool,
                                  allowConnect: Bool = true) async throws {
        let (verified, current) = try await tools.resolveWireless(target, among: found, allowConnect: allowConnect)
        try Task.checkCancellation()
        var resolved = verified
        if let previous = savedWireless, previous.matches(resolved.id) {
            if previous.serial != nil && resolved.serial == nil { throw WirelessLookupError.unverified }
            if previous.serial == resolved.serial, resolved.serviceID == nil {
                resolved.serviceID = previous.serviceID
            }
        }
        guard let online = current.first(where: { $0.id == resolved.id && $0.ready }) else {
            throw DeskError("设备尚未出现在 ADB 在线列表中。")
        }
        let form = try? WirelessAddress.endpoint(host: host, port: connectPort)
        let replaceForm = updateForm || (wifiMethod == .direct && (host.isEmpty || form == target.endpoint))
        if let endpoint = resolved.endpoint, let parts = WirelessAddress.parts(of: endpoint) {
            if replaceForm { host = parts.host; connectPort = parts.port }
            defaults.set(parts.host, forKey: "wirelessHost")
            defaults.set(parts.port, forKey: "wirelessPort")
        }
        devices = current
        storeWireless(resolved)
        verifiedWireless = online
        wantedID = nil
        if selectedID != online.id { applySelection(online.id) }
    }

    private func storeWireless(_ target: SavedWirelessDevice?) {
        clearNetworkRemedy()
        pendingForm = nil
        usbHandoff = nil
        awaitingPairedService = false
        lastRepairEndpoint = nil
        savedWireless = target
        if let target, let data = try? JSONEncoder().encode(target) {
            defaults.set(data, forKey: "wirelessDevice")
            defaults.set(target.id, forKey: "selectedID")
        } else {
            defaults.removeObject(forKey: "wirelessDevice")
            defaults.removeObject(forKey: "selectedID")
        }
        defaults.set(target == nil, forKey: "wirelessRecoveryPaused")
        nextRecovery = .now
        retrySeconds = retryBaseSeconds
    }

    private var currentForm: WirelessRetry {
        .form(wifiMethod, host: host, port: wifiMethod == .pairing ? pairPort : connectPort)
    }

    private func clearNetworkRemedy() {
        pendingRepair = nil
        networkRemedy = nil
    }

    private func presentWirelessError(_ error: Error, retry: WirelessRetry) async {
        clearNetworkRemedy()
        wifiError = true
        guard let failure = error as? ADBAddressFailure else {
            wifiMessage = error.localizedDescription
            return
        }
        log(failure.reply, .warning)
        wifiMessage = "正在从映台检测 " + failure.endpoint + "…"
        let path = await probe(failure.endpoint)
        guard !Task.isCancelled else { return }
        showWirelessDiagnosis(path, failure: failure, retry: retry)
    }

    private func showWirelessDiagnosis(_ path: WirelessPath, failure: ADBAddressFailure, retry: WirelessRetry) {
        clearNetworkRemedy()
        wifiError = true
        let endpoint = failure.endpoint
        let portHint: String
        if case .form(.pairing, _, _) = retry {
            portHint = "请核对手机配对弹窗里的端口，并保持弹窗打开。"
        } else {
            portHint = "请核对手机「无线调试」主页上的 IP 和连接端口。"
        }
        switch path {
        case .localNetworkDenied:
            networkRemedy = .openSettings
            wifiMessage = "macOS 已阻止映台访问本地网络。请在系统弹窗或「本地网络」设置中允许映台，然后重新连接。"
        case .accessRestricted:
            networkRemedy = .openSettings
            wifiMessage = "系统限制了映台对 \(endpoint) 的访问。请检查「本地网络」中映台的权限，以及网络过滤工具对映台的规则。"
        case .reachable where failure.reason == .incomplete:
            if let parts = WirelessAddress.parts(of: endpoint) { networkRemedy = .pair(host: parts.host) }
            wifiMessage = "映台可以连通 \(endpoint)，但 ADB 未建立调试连接。使用 Android 无线调试时，请用手机上的新配对码重新配对此 Mac。"
        case .reachable where lastRepairEndpoint == endpoint:
            networkRemedy = .openSettings
            wifiMessage = "映台可以连通 \(endpoint)，重启后的 ADB 仍连接失败。请检查启动 ADB 的应用的本地网络权限，以及网络过滤工具对 adb 的规则。"
        case .reachable where tools.usesDefaultADBServer:
            networkRemedy = .restartADB
            pendingRepair = (failure, retry)
            wifiMessage = "映台可以连通 \(endpoint)，后台 ADB 连接失败。可在这里重启空闲的 ADB，共用它的工具会短暂断开。"
        case .reachable:
            wifiMessage = "映台可以连通 \(endpoint)。请在自定义 ADB 服务所在的主机上检查它的网络访问权限。"
        case .refused:
            wifiMessage = "\(endpoint) 拒绝了 TCP 连接。" + portHint
        case .reachableViaWiFi:
            wifiMessage = "通过 Wi-Fi 可以连通 \(endpoint)，Mac 默认的网络路径无法到达设备。如果同时接了网线，请暂时拔下网线再重试。"
        case .noRoute:
            wifiMessage = "映台无法通过当前网络到达 \(endpoint)。" + portHint + "请确认路由器允许局域网设备互访。"
        case .unavailable:
            wifiMessage = "映台也未能连通 \(endpoint)。" + portHint + "请确认设备和 Mac 可以在局域网互访。"
        }
    }

    func openPairing() {
        guard case .pair(let address) = networkRemedy, !wifiBusy, !active else { return }
        clearNetworkRemedy()
        wifiMethod = .pairing
        host = address
        pairPort = ""
        pairCode = ""
        pendingForm = currentForm
        wifiMessage = ""
        wifiError = false
        page = .wireless
    }

    // Only the explicit recovery button may restart the shared server.
    func restartADBAndRetry() async {
        guard !wifiBusy, !active, !filesInUse, installProgress.isEmpty, networkRemedy == .restartADB,
              let repair = pendingRepair else { return }
        guard repair.retry == .saved || repair.retry == currentForm else {
            clearNetworkRemedy()
            wifiMessage = "连接信息已更改。请使用当前填写的信息重新连接。"
            return
        }
        connectionRevision = UUID()
        wifiBusy = true
        wifiMessage = "正在复查 \(repair.failure.endpoint) 和 ADB 设备列表…"
        let path = await probe(repair.failure.endpoint)
        guard !Task.isCancelled else {
            wifiBusy = false
            return
        }
        guard path == .reachable else {
            showWirelessDiagnosis(path, failure: repair.failure, retry: repair.retry)
            wifiBusy = false
            return
        }
        do {
            if try await tools.restartIdleADB(for: repair.failure.endpoint) {
                lastRepairEndpoint = repair.failure.endpoint
                log("已请求从映台重新启动本机空闲的 ADB 服务。", .success)
            }
        } catch {
            wifiMessage = error.localizedDescription
            wifiError = true
            wifiBusy = false
            log(wifiMessage, .warning)
            return
        }
        clearNetworkRemedy()
        wifiBusy = false
        if repair.retry == .saved { await scan(manual: true) }
        else { await wirelessAction() }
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
        guard selected.kind == .wireless else {
            startSession(executable, device: selected)
            return
        }
        guard let target = savedWireless, selected == verifiedWireless else {
            report(WirelessLookupError.unverified)
            return
        }
        // The daemon may have restarted and reused a transport ID between polls.
        // Check only the user's selected transport before scrcpy sends input or video.
        connectionRevision = UUID()
        wifiBusy = true
        Task {
            defer { wifiBusy = false }
            do {
                try await confirm(selected, as: target)
                startSession(executable, device: selected)
            } catch {
                verifiedWireless = nil
                applySelection(nil)
                wifiError = true
                wifiMessage = error.localizedDescription
                nextRecovery = .now
                report(error)
            }
        }
    }

    private func confirm(_ device: AndroidDevice, as target: SavedWirelessDevice) async throws {
        guard try await tools.listedDevices().contains(device) else { throw WirelessLookupError.notOnline }
        if target.hasIdentity {
            _ = try await tools.resolveWireless(target, among: [device], allowConnect: false)
        }
        try Task.checkCancellation()
    }

    private func startSession(_ executable: URL, device selected: AndroidDevice) {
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
            sessionDevice = selected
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
        startupRetry?.cancel()
        mirror?.stop()
    }

    private func finishMirror(_ status: Int32, id: UUID) {
        guard mirrorID == id else { return }
        let fallback = startupFallback
        startupFallback = nil
        if status != 0, phase == .starting, lastSessionError.localizedCaseInsensitiveContains("server connection failed"),
           let fallback, let engine = tools.scrcpy, let device = sessionDevice, let target = savedWireless,
           sessionRecording.map({ !FileManager.default.fileExists(atPath: $0.path) }) ?? true {
            log("无线投屏握手中断，正在通过 ADB 正向转发重试一次。", .warning)
            lastSessionError = ""
            mirror = nil
            mirrorID = nil
            // The address may belong to another phone by now, as before the first attempt.
            startupRetry = Task {
                do {
                    try await confirm(device, as: target)
                    try launch(engine, arguments: fallback)
                    startupRetry = nil
                } catch {
                    startupRetry = nil
                    lastSessionError = error.localizedDescription
                    endSession(status)
                }
            }
            return
        }
        endSession(status)
    }

    private func endSession(_ status: Int32) {
        let stopped = phase == .stopping
        phase = .idle
        mirror = nil
        mirrorID = nil
        sessionDevice = nil
        activeName = ""
        frameSize = ""
        if let url = sessionRecording {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size == 0 {
                let message = "录屏没有保存，未生成有效的视频文件：" + url.path
                // A failed session reports its own error below.
                if status == 0 || stopped { report(DeskError(message)) } else { log(message, .warning) }
            } else if recordingComplete {
                lastRecording = url
                log("录屏已保存至 " + url.path, .success)
            } else {
                log("录屏未确认完整写入，请检查 " + url.path, .warning)
            }
        }
        sessionRecording = nil
        if status != 0 && !stopped {
            let reason = lastSessionError.isEmpty ? "投屏退出，退出码 \(status)。" : lastSessionError
            let lostConnection = status == 2 || ["device offline", "device disconnected", "device not found", "server connection failed"]
                .contains { reason.localizedCaseInsensitiveContains($0) }
            if savedWireless != nil, lostConnection {
                verifiedWireless = nil
                applySelection(nil)
                nextRecovery = .now
                wifiMessage = "无线投屏已中断，正在重新查找设备。"
                log(wifiMessage + " " + reason, .warning)
                Task { await scan(manual: true) }
            } else {
                report(DeskError(reason + "\n请查看运行日志并确认手机仍已授权。"))
            }
        } else { log("投屏已结束。", .success) }
        let done = afterStop
        afterStop = nil
        done?()
    }

    func setToolFolder(_ url: URL?) async {
        guard !active, !filesInUse, installProgress.isEmpty, !wifiBusy else { return }
        if let url {
            let locatable = ["adb", "scrcpy"].contains { FileManager.default.isExecutableFile(atPath: url.appendingPathComponent($0).path) }
            guard locatable else { report(DeskError("这个目录中没有找到 scrcpy 或 adb 可执行文件。")); return }
        }
        customFolder = url?.path ?? ""
        defaults.set(customFolder, forKey: "toolFolder")
        await reloadTools()
    }

    func reloadTools(beforeScan: (() -> Void)? = nil) async {
        guard !active, !wifiBusy, !filesInUse else { return }
        clearNetworkRemedy()
        lastRepairEndpoint = nil
        tools = customFolder.isEmpty ? (fixedTools ?? Toolchain.detect(customFolder: "")) : Toolchain.detect(customFolder: customFolder)
        detailID = nil
        await inspectTools()
        beforeScan?()
        await scan(manual: true)
    }

    func install(archive: URL? = nil) async {
        guard installProgress.isEmpty, !active, !wifiBusy, !filesInUse else { return }
        installProgress = "正在准备…"
        do {
            try await engineInstaller(archive) { self.installProgress = $0 }
            customFolder = ""
            defaults.removeObject(forKey: "toolFolder")
            installProgress = "正在检测工具…"
            await reloadTools(beforeScan: { self.installProgress = "" })
            // Also covers a reload that returned early because something else started.
            installProgress = ""
            log("官方投屏工具已就绪。", .success)
            page = .mirror
        } catch {
            installProgress = ""
            report(DeskError("投屏工具安装未完成。\n" + error.localizedDescription + "\n可以重试，或在「工具设置」中导入官方压缩包。"))
        }
    }

    private static let pairingSuccess = "配对成功。正在等待设备广播连接端口，也可以填写「无线调试」主页上的连接端口。"

    func wirelessAction(disconnect target: AndroidDevice? = nil) async {
        guard !wifiBusy, !active, !filesInUse, installProgress.isEmpty, tools.adb != nil else { return }
        connectionRevision = UUID()
        clearNetworkRemedy()
        wifiBusy = true
        wifiError = false
        wifiMessage = "正在连接设备…"
        do {
            if let target {
                guard target.kind == .wireless, devices.contains(target) else { throw DeskError("请先选择一台无线设备。") }
                let reply = try await tools.runADB(["disconnect", target.id]).checked("断开无线连接")
                guard reply.lowercased().contains("disconnected") else { throw DeskError(reply) }
                if savedWireless?.matches(target.id) == true || selectedID == target.id {
                    storeWireless(nil)
                    verifiedWireless = nil
                    wantedID = nil
                    applySelection(nil)
                }
                wifiMessage = "已断开 " + target.id
            } else {
                switch wifiMethod {
                case .direct:
                    var target: SavedWirelessDevice
                    do { target = try await tools.directTarget(host: host, port: connectPort, previous: savedWireless) }
                    catch {
                        // Without a port there is no address to try yet. A different
                        // IP still means the user has moved on from the saved phone.
                        if connectPort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           let wanted = try? WirelessAddress.endpoint(host: host, port: "1"),
                           let saved = savedWireless?.endpoint.flatMap(WirelessAddress.parts),
                           wanted != (try? WirelessAddress.endpoint(host: saved.host, port: "1")) {
                            pendingForm = currentForm
                        }
                        throw error
                    }
                    if let usbHandoff, usbHandoff.endpoint == target.endpoint, target.serial == nil {
                        target.serial = usbHandoff.serial
                    }
                    pendingForm = target.endpoint == savedWireless?.endpoint ? nil : currentForm
                    try await activateWireless(target, found: try await tools.listedDevices(), updateForm: true)
                    wifiMessage = "已连接 " + (selectedID ?? target.id) + "，可前往投屏控制。"
                case .pairing:
                    let endpoint = try WirelessAddress.endpoint(host: host, port: pairPort)
                    pendingForm = currentForm
                    wifiMessage = "正在向手机提交配对码…"
                    let paired = try await tools.pair(at: endpoint, code: pairCode)
                    pairCode = ""
                    storeWireless(paired)
                    awaitingPairedService = paired != nil
                    wantedID = nil
                    verifiedWireless = nil
                    applySelection(nil)
                    defaults.set(host, forKey: "wirelessHost")
                    defaults.set("", forKey: "wirelessPort")
                    wifiMethod = .direct
                    connectPort = ""
                    wifiMessage = Self.pairingSuccess
                case .usb:
                    guard let device = selected else { throw DeskError("请先连接并选择一台已授权的 USB 设备。") }
                    usbHandoff = nil
                    let target = try await tools.switchToWiFi(device, port: usbPort, enabled: { self.usbHandoff = $0 },
                                                              progress: { self.wifiMessage = $0 })
                    try await activateWireless(target, found: try await tools.listedDevices(), updateForm: true)
                    defaults.set(usbPort, forKey: "usbPort")
                    wifiMessage = "无线连接已确认。现在可以拔下数据线，前往投屏控制。"
                }
            }
            log(wifiMessage, .success)
            wifiBusy = false
            await scan()
        } catch {
            var error = error
            if case WirelessLookupError.unverified = error, let handoff = usbHandoff {
                usbHandoff = nil
                error = DeskError("\(handoff.endpoint ?? "这个地址") 连接到的不是刚才用 USB 选择的手机，已停止切换。请确认手机和 Mac 在同一个 Wi-Fi，再重试。")
            }
            if wifiMethod == .usb, let failure = error as? ADBAddressFailure,
               let parts = WirelessAddress.parts(of: failure.endpoint) {
                // tcpip already succeeded; retry only the wireless leg.
                host = parts.host
                connectPort = parts.port
                wifiMethod = .direct
                pendingForm = currentForm
            }
            await presentWirelessError(error, retry: currentForm)
            wifiBusy = false
            log(wifiMessage, .error)
        }
    }

}
