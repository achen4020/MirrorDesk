import Foundation

struct WirelessService {
    let id: String
    let endpoint: String

    // ADB may include a trailing dot or the local DNS domain on a transport name.
    static func id(_ name: String) -> String? {
        var value = name.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if value.hasSuffix(".local") { value.removeLast(6) }
        return value.hasSuffix("._adb-tls-connect._tcp") || value.hasSuffix("._adb._tcp") ? value : nil
    }

    static func belongsToSerial(_ id: String, serial: String) -> Bool {
        guard let name = self.id(id)?.components(separatedBy: "._adb").first else { return false }
        let prefix = "adb-" + serial
        if name == prefix { return true }
        guard name.hasPrefix(prefix + "-") else { return false }
        let suffix = name.dropFirst(prefix.count + 1)
        return suffix.count == 6 && suffix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    static func parse(_ output: String) -> [Self] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 3, let id = id(String(fields[0]) + "." + fields[1]),
                  let parts = WirelessAddress.parts(of: String(fields[2])),
                  let endpoint = try? WirelessAddress.endpoint(host: parts.host, port: parts.port) else { return nil }
            return Self(id: id, endpoint: endpoint)
        }
    }
}

struct SavedWirelessDevice: Codable, Equatable {
    var id: String
    var endpoint: String?
    var serviceID: String?
    var serial: String?

    var hasIdentity: Bool { serial != nil || serviceID != nil }

    init?(id: String) {
        self.id = id
        if let parts = WirelessAddress.parts(of: id) {
            endpoint = try? WirelessAddress.endpoint(host: parts.host, port: parts.port)
        }
        serviceID = WirelessService.id(id)
        guard endpoint != nil || serviceID != nil else { return nil }
    }

    func matches(_ transport: String) -> Bool {
        if transport == id || transport == endpoint { return true }
        guard let name = WirelessService.id(transport) else { return false }
        return name == serviceID || serial.map { WirelessService.belongsToSerial(name, serial: $0) } == true
    }

    // Without a serial, the last IP is only a hint. A saved service name
    // must still match either the live transport or its current advertisement.
    func accepts(_ transport: String, advertisements: [WirelessService]) -> Bool {
        if let name = WirelessService.id(transport) {
            return matches(transport) || advertisements.contains { $0.id == name }
        }
        if (serial != nil || serviceID == nil) && matches(transport) { return true }
        return advertisements.contains { $0.endpoint == transport }
    }

    func matchingServices(in services: [WirelessService]) -> [WirelessService] {
        services.filter { service in
            if service.id == serviceID { return true }
            if let serial { return WirelessService.belongsToSerial(service.id, serial: serial) }
            return serviceID == nil && service.endpoint == endpoint
        }
    }

    func preferredService(in matching: [WirelessService]) -> WirelessService? {
        matching.first { $0.id == serviceID }
            ?? matching.first { $0.id.hasSuffix("._adb-tls-connect._tcp") }
            ?? matching.first
    }
}

enum WirelessLookupError: LocalizedError {
    case missingService
    case unverified
    case notOnline

    var errorDescription: String? {
        switch self {
        case .missingService:
            return "找不到上次设备的无线调试服务。请查看设备当前的 IP 和连接端口。"
        case .unverified:
            return "无法确认当前连接是上次的设备。请核对 IP 和连接端口，再手动选择设备。"
        case .notOnline:
            return "设备尚未出现在 ADB 在线列表中。"
        }
    }
}

extension Toolchain {
    func listedDevices() async throws -> [AndroidDevice] {
        let output = try await runADB(["devices", "-l"]).checked("读取设备列表")
        return AndroidDevice.parse(output)
    }

    func wirelessServices() async throws -> [WirelessService] {
        let output = try await runADB(["mdns", "services"], timeout: 3).checked("查找无线设备")
        return WirelessService.parse(output)
    }

    func directTarget(host: String, port: String, previous: SavedWirelessDevice?) async throws -> SavedWirelessDevice {
        let endpoint: String
        let automaticPort = port.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var matchedPrevious: SavedWirelessDevice?
        if automaticPort {
            let checkedHost = try WirelessAddress.endpoint(host: host, port: "1")
            let services = try await wirelessServices().filter { service in
                guard let parts = WirelessAddress.parts(of: service.endpoint) else { return false }
                return (try? WirelessAddress.endpoint(host: parts.host, port: "1")) == checkedHost
            }
            let endpoints = Set(services.map(\.endpoint))
            if let existing = previous, let service = existing.preferredService(in: existing.matchingServices(in: services)) {
                endpoint = service.endpoint
                var updated = existing
                updated.endpoint = service.endpoint
                updated.id = service.endpoint
                updated.serviceID = service.id
                matchedPrevious = updated
            } else if endpoints.count == 1, let one = endpoints.first {
                endpoint = one
            } else {
                throw DeskError("未能确定这个 IP 的连接端口。请填写手机「无线调试」主页上显示的端口。")
            }
        } else {
            endpoint = try WirelessAddress.endpoint(host: host, port: port)
        }
        if let matchedPrevious { return matchedPrevious }
        guard let target = SavedWirelessDevice(id: endpoint) else { throw DeskError("无法读取手机的无线地址。") }
        return target
    }

    private func wirelessSerial(for id: String) async throws -> String? {
        let raw = try await runADB(["-s", id, "shell", "getprop", "ro.serialno"], timeout: 3).checked("核对设备序列号")
        guard !raw.isEmpty, !raw.contains(where: \.isWhitespace), raw.lowercased() != "unknown" else { return nil }
        return raw
    }

    func resolveWireless(_ saved: SavedWirelessDevice, among devices: [AndroidDevice],
                         allowConnect: Bool = true) async throws -> (SavedWirelessDevice, [AndroidDevice]) {
        let services = (try? await wirelessServices()) ?? []
        try Task.checkCancellation()
        let matching = saved.matchingServices(in: services)
        let service = saved.preferredService(in: matching)
        let address = service?.endpoint ?? (saved.serial != nil || saved.serviceID == nil ? saved.endpoint : nil)

        func isDestination(_ device: AndroidDevice) -> Bool {
            if device.id == address { return true }
            guard let service else { return false }
            return WirelessService.id(device.id) == service.id
        }

        func online(in list: [AndroidDevice]) async throws -> SavedWirelessDevice? {
            var ready = list.filter { $0.kind == .wireless && $0.ready && saved.accepts($0.id, advertisements: matching) }
            if let preferred = ready.firstIndex(where: { $0.id == saved.id }) {
                ready.swapAt(0, preferred)
            }
            var rejected: Error?
            for device in ready {
                let serial: String?
                do { serial = try await wirelessSerial(for: device.id) }
                catch {
                    try Task.checkCancellation()
                    rejected = error
                    continue
                }
                if let expected = saved.serial, serial != expected {
                    rejected = WirelessLookupError.unverified
                    continue
                }
                // Record the address of the verified transport, even when mDNS
                // advertises a different, currently unusable port for this phone.
                guard var result = SavedWirelessDevice(id: device.id) else { continue }
                if let name = result.serviceID {
                    result.endpoint = matching.first { $0.id == name }?.endpoint
                    if result.endpoint == nil, rejected == nil { result.endpoint = saved.endpoint }
                } else {
                    result.serviceID = matching.first { $0.endpoint == device.id }?.id ?? saved.serviceID
                }
                result.serial = serial
                return result
            }
            // A reused IP must not hide a matching alias or a newly advertised
            // address. Never issue another connect to a rejected live endpoint.
            if let rejected, service == nil || ready.contains(where: isDestination) {
                throw rejected
            }
            return nil
        }

        if let live = try await online(in: devices) { return (live, devices) }
        guard allowConnect else { throw WirelessLookupError.notOnline }
        guard let address else { throw WirelessLookupError.missingService }
        let candidates = devices.filter { $0.kind == .wireless && isDestination($0) }
        if candidates.contains(where: { ["unauthorized", "authorizing"].contains($0.state) }) {
            throw DeskError("手机正在等待授权。请解锁手机并允许这台 Mac 调试。")
        }
        var connectError: Error?
        do { try await connect(to: address, offlineID: candidates.first(where: { $0.state == "offline" })?.id) }
        catch { connectError = error }
        try Task.checkCancellation()
        // ADB's own discovery can win this race and expose the phone by service name.
        let current: [AndroidDevice]
        do { current = try await listedDevices() }
        catch { throw connectError ?? error }
        guard let live = try await online(in: current) else {
            throw connectError ?? WirelessLookupError.notOnline
        }
        return (live, current)
    }

    func connect(to endpoint: String, offlineID: String? = nil) async throws {
        var staleID = offlineID
        for attempt in 0..<2 {
            if let staleID { _ = try await runADB(["disconnect", staleID]).checked("清理该设备的离线连接") }
            try await runADB(["connect", endpoint], timeout: 6).connected(to: endpoint)
            var state = ""
            for delay: UInt64 in [0, 200_000_000, 500_000_000] {
                if delay > 0 { try await Task.sleep(nanoseconds: delay) }
                let reply = try await runADB(["-s", endpoint, "get-state"], timeout: 3)
                state = reply.text
                if reply.status == 0 && state.components(separatedBy: .newlines).contains("device") { return }
                if state.localizedCaseInsensitiveContains("unauthorized") || state.localizedCaseInsensitiveContains("authorizing") {
                    throw DeskError("请解锁手机并确认调试授权。如果手机已移除这台 Mac，请重新配对。")
                }
            }
            guard attempt == 0, staleID == nil, state.localizedCaseInsensitiveContains("offline") else {
                throw DeskError("无线设备尚未就绪。\n" + state)
            }
            staleID = endpoint
        }
    }

    func pair(at endpoint: String, code: String) async throws -> SavedWirelessDevice? {
        try WirelessAddress.validate(code: code)
        let output = try await runADB(["pair", endpoint], input: code, timeout: 25)
        try output.checkAccess(to: endpoint)
        let reply = try output.checked("配对")
        guard reply.lowercased().contains("successfully paired to ") else {
            throw DeskError("配对未成功。请使用手机配对弹窗中的端口和当前 6 位配对码。")
        }
        guard let start = reply.range(of: "[guid="), let end = reply[start.upperBound...].firstIndex(of: "]") else { return nil }
        let guid = reply[start.upperBound..<end]
        guard !guid.isEmpty, guid.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return SavedWirelessDevice(id: guid + "._adb-tls-connect._tcp")
    }

    // The returned target carries the USB phone's serial, so the caller can
    // confirm that the wireless address reaches the same phone.
    func switchToWiFi(_ device: AndroidDevice, port: String,
                      enabled: @MainActor (SavedWirelessDevice) -> Void,
                      progress: @escaping @MainActor (String) -> Void) async throws -> SavedWirelessDevice {
        guard device.ready, device.kind == .usb else { throw DeskError("请先选择一台已授权的 USB 设备。") }
        let number = try WirelessAddress.port(port)
        guard let serial = try await wirelessSerial(for: device.id) else {
            throw DeskError("未能读取这台手机的序列号，无法确认转为无线后仍是同一台手机。请改用「配对码」或「IP 直连」。")
        }
        await progress("正在读取手机的 Wi-Fi 地址…")
        let addresses = try await runADB(["-s", device.id, "shell", "ip", "-o", "-4", "addr", "show"]).checked("读取手机网络地址")
        guard let ip = WirelessAddress.phoneWiFiIP(addresses) else {
            throw DeskError("未读到手机的 Wi-Fi 地址。请让手机和 Mac 加入同一个 Wi-Fi，然后重试。")
        }
        let endpoint = try WirelessAddress.endpoint(host: ip, port: String(number))
        guard var target = SavedWirelessDevice(id: endpoint) else { throw DeskError("无法读取手机的无线地址。") }
        target.serial = serial
        await progress("正在为所选手机启用无线端口 \(number)…")
        _ = try await runADB(["-s", device.id, "tcpip", String(number)]).checked("启用无线端口")
        await enabled(target)
        await progress("正在连接 " + endpoint + "…")
        var last = ""
        let delays = [550, 900, 1500, 2200]
        for delay in delays {
            try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
            do { try await connect(to: endpoint); return target }
            catch let failure as ADBAddressFailure where failure.reason == .denied || delay == delays.last { throw failure }
            catch { last = error.localizedDescription }
        }
        throw DeskError("手机已切换到 TCP/IP 模式。请在「IP 直连」中重试 \(endpoint)。\n" + last)
    }
}
