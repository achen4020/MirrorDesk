import CryptoKit
import Foundation

struct Toolchain: Equatable {
    let adb: URL?
    let scrcpy: URL?
    var ready: Bool { adb != nil && scrcpy != nil }

    // The part of scrcpy that runs on the phone. Release archives keep it next
    // to the executable, package managers in the prefix's share folder.
    var server: URL? {
        var places = [URL]()
        if let custom = ProcessInfo.processInfo.environment["SCRCPY_SERVER_PATH"], !custom.isEmpty {
            places.append(URL(fileURLWithPath: custom))
        }
        if let scrcpy {
            for tool in [scrcpy.resolvingSymlinksInPath(), scrcpy] {
                let folder = tool.deletingLastPathComponent()
                places.append(folder.appendingPathComponent("scrcpy-server"))
                places.append(folder.deletingLastPathComponent().appendingPathComponent("share/scrcpy/scrcpy-server"))
            }
        }
        return places.first { FileManager.default.isReadableFile(atPath: $0.path) }
    }

    static func detect(customFolder: String = "", preferManagedADB: Bool = false) -> Toolchain {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        let managed = EngineInstall.directory
        let local = customFolder.isEmpty ? [] : [URL(fileURLWithPath: customFolder, isDirectory: true)]
        let bundled = Bundle.main.resourceURL.map { [$0.appendingPathComponent("Tools")] } ?? []
        let brew = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"].map { URL(fileURLWithPath: $0) }
        let path = (env["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: String($0)) }
        let sdks = [env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"]]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: $0) }
            + [home.appendingPathComponent("Library/Android/sdk"), home.appendingPathComponent("android/sdk")]
        func find(_ name: String, in roots: [URL]) -> URL? {
            roots.map { $0.appendingPathComponent(name) }.first {
                fm.isExecutableFile(atPath: $0.path) && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
            }
        }
        let sdkPlatformTools = sdks.map { $0.appendingPathComponent("platform-tools") }
        let adbRoots = preferManagedADB
            ? local + bundled + [managed] + sdkPlatformTools + brew + path
            : local + sdkPlatformTools + brew + path + bundled + [managed]
        let adb = find("adb", in: adbRoots)
        let scrcpy = find("scrcpy", in: local + bundled + [managed] + brew + path)
        return Toolchain(adb: adb, scrcpy: scrcpy)
    }

    var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        var dirs: [String] = []
        if let adb {
            env["ADB"] = adb.path
            dirs.append(adb.deletingLastPathComponent().path)
        }
        if let scrcpy {
            let directory = scrcpy.resolvingSymlinksInPath().deletingLastPathComponent()
            dirs.append(directory.path)
            let server = directory.appendingPathComponent("scrcpy-server")
            if FileManager.default.isReadableFile(atPath: server.path) { env["SCRCPY_SERVER_PATH"] = server.path }
        }
        env["PATH"] = (dirs + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        env["LC_ALL"] = "C"
        return env
    }

    func runADB(_ arguments: [String], input: String? = nil, timeout: TimeInterval = 9) async throws -> CommandOutput {
        guard let adb else { throw DeskError("请先在「工具设置」中安装 ADB。") }
        return try await Command.run(adb, arguments, input: input, environment: environment, timeout: timeout)
    }

    var usesDefaultADBServer: Bool {
        let env = environment
        return ["ADB_SERVER_SOCKET", "ANDROID_ADB_SERVER_ADDRESS", "ANDROID_ADB_SERVER_PORT"].allSatisfy {
            (env[$0] ?? "").isEmpty
        }
    }

    func restartIdleADB(for endpoint: String) async throws -> Bool {
        guard usesDefaultADBServer else { throw DeskError("当前使用自定义 ADB 服务，请在该服务所在的主机上检查网络权限。") }
        let response = try await runADB(["devices", "-l"]).checked("检查 ADB 设备")
        let lines = response.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let header = lines.firstIndex(of: "List of devices attached") else {
            throw DeskError("无法确认 ADB 的设备列表，已取消重启。")
        }
        if AndroidDevice.parse(response).contains(where: { $0.id == endpoint && $0.ready }) { return false }
        // Preserve even offline devices and device states this version doesn't recognize.
        guard lines.dropFirst(header + 1).allSatisfy(\.isEmpty) else {
            throw DeskError("ADB 仍列有设备，已取消重启。请结束相关调试并断开设备，再重试。")
        }
        try Task.checkCancellation()
        _ = try await runADB(["kill-server"]).checked("停止空闲的 ADB 服务")
        _ = try await runADB(["start-server"], timeout: 12).checked("从映台启动 ADB 服务")
        return true
    }
}

enum EngineInstall {
    static let version = "5.0.1"
    #if arch(arm64)
    static let archName = "aarch64"
    static let checksum = "33611e51977a8289e2e124b220f727895181ef2eb9060e0987a4dc2db9cf0d6b"
    #else
    static let archName = "x86_64"
    static let checksum = "31a5467a9e907f162b093267cbbab1276b15c6e709c2ea8159566a8d165beb50"
    #endif
    static var stem: String { "scrcpy-macos-\(archName)-v\(version)" }
    static var source: URL { URL(string: "https://github.com/Genymobile/scrcpy/releases/download/v\(version)/\(stem).tar.gz")! }
    static var directory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("MirrorDesk/Engines/" + stem, isDirectory: true)
    }

    static func install(archive: URL? = nil, progress: @escaping @MainActor (String) -> Void) async throws {
        if let archive {
            try await installArchive(archive, expectedSHA: checksum, at: directory, progress: progress)
            return
        }
        await progress("正在下载官方工具包…")
        var request = URLRequest(url: source)
        request.timeoutInterval = 90
        let (received, reply) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: received) }
        guard let http = reply as? HTTPURLResponse, http.statusCode == 200 else {
            throw DeskError("官方下载未完成，请重试或导入已下载的工具包。")
        }
        try await installArchive(received, expectedSHA: checksum, at: directory, progress: progress)
    }

    static func installArchive(_ archive: URL, expectedSHA: String, at destination: URL,
                               progress: @escaping @MainActor (String) -> Void) async throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let temp = parent.appendingPathComponent(".install-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }
        await progress("正在校验 SHA-256…")
        let snapshot = temp.appendingPathComponent("release.tar.gz")
        try fm.copyItem(at: archive, to: snapshot)
        let actual = try sha256(of: snapshot)
        guard actual == expectedSHA else { throw DeskError("校验不匹配。请选择官方的 \(stem).tar.gz。") }
        await progress("正在展开并检查工具…")
        _ = try await Command.run(URL(fileURLWithPath: "/usr/bin/tar"), ["-xzf", snapshot.path, "-C", temp.path], timeout: 35).checked("解压")
        let staged = temp.appendingPathComponent(destination.lastPathComponent)
        for name in ["scrcpy", "adb"] {
            let tool = staged.appendingPathComponent(name)
            guard fm.isExecutableFile(atPath: tool.path) else { throw DeskError("工具包缺少 \(name)。") }
            let args = name == "adb" ? ["version"] : ["--version"]
            _ = try await Command.run(tool, args).checked("校验 " + name)
        }
        guard fm.isReadableFile(atPath: staged.appendingPathComponent("scrcpy-server").path) else {
            throw DeskError("工具包缺少手机端的 scrcpy-server。")
        }
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staged)
        } else {
            try fm.moveItem(at: staged, to: destination)
        }
    }

    private static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 262_144), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
