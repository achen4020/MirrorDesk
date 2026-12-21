import Darwin
import Foundation

struct DeskError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum ConnectionKind: String {
    case usb = "USB"
    case wireless = "无线"
    case emulator = "模拟器"
}

struct AndroidDevice: Identifiable, Equatable {
    let id: String
    let state: String
    let model: String
    let kind: ConnectionKind
    var transportID: String? = nil

    // ADB addresses devices by serial, so phones sharing one can't be told apart.
    static let duplicateState = "duplicate"
    var ready: Bool { state == "device" }
    var stateName: String {
        switch state {
        case "device": return "已授权"
        case "unauthorized", "authorizing": return "等待手机授权"
        case "offline": return "设备离线"
        case "recovery": return "恢复模式"
        case "sideload": return "旁加载模式"
        case "bootloader": return "引导模式"
        case Self.duplicateState: return "序列号重复，请只连接其中一台"
        default: return state
        }
    }

    static func parse(_ output: String) -> [AndroidDevice] {
        let lines = output.components(separatedBy: .newlines)
        guard let header = lines.firstIndex(where: { $0.hasPrefix("List of devices attached") }) else { return [] }
        let devices = lines.dropFirst(header + 1).compactMap { line -> AndroidDevice? in
            let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count >= 2,
                  ["device", "unauthorized", "authorizing", "offline", "recovery", "sideload", "bootloader", "rescue", "connecting"].contains(parts[1]) else { return nil }
            let id = parts[0]
            let kind: ConnectionKind
            if parts.contains(where: { $0.hasPrefix("usb:") }) { kind = .usb }
            else if id.hasPrefix("emulator-") { kind = .emulator }
            else if id.contains(":") || id.contains("._adb") { kind = .wireless }
            else { kind = .usb }
            let label = parts.first(where: { $0.hasPrefix("model:") }).map { String($0.dropFirst(6)).replacingOccurrences(of: "_", with: " ") }
            let transport = parts.first { $0.hasPrefix("transport_id:") }
                .flatMap { UInt64($0.dropFirst("transport_id:".count)) }.map(String.init)
            return AndroidDevice(id: id, state: parts[1], model: label ?? id, kind: kind, transportID: transport)
        }
        let uses = Dictionary(grouping: devices, by: \.id)
        return devices.map { device in
            guard uses[device.id, default: []].count > 1 else { return device }
            return AndroidDevice(id: device.id, state: duplicateState, model: device.model,
                                 kind: device.kind, transportID: device.transportID)
        }
    }
}

struct MirrorOptions: Codable, Equatable {
    var bitRate = 50
    var maxSize = 0
    var fps = 30
    var screenOff = false
    var onTop = false
    var fullscreen = false
    var audio = false
    var preferText = false
    var record = false
    var seconds = ""
    var folder = ""

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bitRate = try container.decodeIfPresent(Int.self, forKey: .bitRate) ?? 50
        maxSize = try container.decodeIfPresent(Int.self, forKey: .maxSize) ?? 0
        fps = try container.decodeIfPresent(Int.self, forKey: .fps) ?? 30
        screenOff = try container.decodeIfPresent(Bool.self, forKey: .screenOff) ?? false
        onTop = try container.decodeIfPresent(Bool.self, forKey: .onTop) ?? false
        fullscreen = try container.decodeIfPresent(Bool.self, forKey: .fullscreen) ?? false
        audio = try container.decodeIfPresent(Bool.self, forKey: .audio) ?? false
        preferText = try container.decodeIfPresent(Bool.self, forKey: .preferText) ?? false
        record = try container.decodeIfPresent(Bool.self, forKey: .record) ?? false
        seconds = try container.decodeIfPresent(String.self, forKey: .seconds) ?? ""
        folder = try container.decodeIfPresent(String.self, forKey: .folder) ?? ""
    }

    var outputFolder: URL {
        if !folder.isEmpty { return URL(fileURLWithPath: folder, isDirectory: true) }
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        return movies.appendingPathComponent("映台", isDirectory: true)
    }

    func arguments(for device: AndroidDevice, recording: URL?) throws -> [String] {
        var args = ["--serial", device.id, "--window-title=映台 · " + device.model,
                    "--video-bit-rate=\(bitRate)M", "--max-fps=\(fps)"]
        if maxSize > 0 { args.append("--max-size=\(maxSize)") }
        if screenOff { args.append("--turn-screen-off") }
        if onTop { args.append("--always-on-top") }
        if fullscreen { args.append("--fullscreen") }
        if preferText { args.append("--prefer-text") }
        if !audio { args.append("--no-audio") }
        if record {
            guard let recording else { throw DeskError("请选择录屏保存位置。") }
            args.append("--record=" + recording.path)
            if audio { args.append("--audio-codec=aac") }
            let text = seconds.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                guard let limit = Int32(text), limit > 0 else { throw DeskError("录制时长请填写正整数秒，留空表示不限时。") }
                args.append("--time-limit=\(limit)")
            }
        }
        return args
    }

    func nextRecording(now: Date = Date()) -> URL? {
        guard record else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let suffix = UUID().uuidString.prefix(6).lowercased()
        return outputFolder.appendingPathComponent("映台_\(formatter.string(from: now))_\(suffix).mp4")
    }
}

enum WirelessAddress {
    static func port(_ input: String) throws -> UInt16 {
        let clean = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.allSatisfy({ $0.isNumber && $0.isASCII }), let value = UInt16(clean), value > 0 else {
            throw DeskError("端口必须是 1 到 65535 之间的整数。")
        }
        return value
    }

    static func endpoint(host: String, port input: String) throws -> String {
        let port = try port(input)
        var host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return "\(host):\(port)" }
        if inet_pton(AF_INET6, host, &v6) == 1 { return "[\(host)]:\(port)" }
        throw DeskError("请单独填写手机的 IP 地址，再在端口栏填写端口。")
    }

    static func parts(of address: String) -> (host: String, port: String)? {
        guard let colon = address.lastIndex(of: ":") else { return nil }
        var host = String(address[..<colon])
        let port = String(address[address.index(after: colon)...])
        if host.contains(":") {
            guard host.hasPrefix("[") && host.hasSuffix("]") else { return nil }
            host = String(host.dropFirst().dropLast())
        }
        guard (try? endpoint(host: host, port: port)) != nil else { return nil }
        return (host, port)
    }

    static func validate(code: String) throws {
        guard code.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw DeskError("请输入手机显示的 6 位配对码。")
        }
    }

    static func phoneWiFiIP(_ output: String) -> String? {
        for line in output.components(separatedBy: .newlines) {
            let words = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard words.count > 3,
                  ["wlan", "wifi", "swlan", "mlan", "wlp"].contains(where: { words[1].hasPrefix($0) }),
                  let idx = words.firstIndex(of: "inet"), words.indices.contains(idx + 1),
                  let ip = words[idx + 1].split(separator: "/").first.map(String.init),
                  (try? endpoint(host: ip, port: "5555")) != nil else { continue }
            return ip
        }
        return nil
    }
}

enum MirrorPhase: Equatable {
    case idle, starting, running, stopping
    var label: String {
        switch self {
        case .idle: return "未投屏"
        case .starting: return "正在启动"
        case .running: return "正在投屏"
        case .stopping: return "正在结束"
        }
    }
}

func textureDimensions(in line: String) -> String? {
    guard line.localizedCaseInsensitiveContains("INFO: Texture"),
          let token = line.split(whereSeparator: { $0.isWhitespace }).last else { return nil }
    let dimensions = token.split(separator: "x")
    guard dimensions.count == 2, let width = Int(dimensions[0]), width > 0,
          let height = Int(dimensions[1]), height > 0 else { return nil }
    return "\(width) × \(height)"
}

enum LogLevel: String { case info = "信息", success = "完成", warning = "提醒", error = "错误" }
struct LogEntry: Identifiable {
    let id = UUID()
    let date = Date()
    let level: LogLevel
    let text: String
}
