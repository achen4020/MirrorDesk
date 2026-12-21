import CryptoKit
import Foundation

// All paths originate at shared storage and grow one component at a time.
struct PhonePath: Hashable {
    static let root = PhonePath(components: [])
    let components: [String]
    private init(components: [String]) { self.components = components }

    var path: String { (["/sdcard"] + components).joined(separator: "/") }
    var name: String { components.last ?? "手机存储" }
    var parent: PhonePath { PhonePath(components: Array(components.dropLast())) }

    func child(_ name: String) throws -> PhonePath {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name != ".", name != "..", !name.contains("/"), !name.contains("\0"),
              !name.contains("\u{FFFD}"), name.utf8.count <= 255 else {
            throw DeskError("名称无效。请使用单个文件名，长度不超过 255 字节。")
        }
        return PhonePath(components: components + [name])
    }

    // adb shell needs shell quoting. push, pull and install take raw arguments.
    fileprivate var quoted: String { Self.quote(path) }
    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    fileprivate var check: String {
        let suffix = Self.quote(String(path.dropFirst("/sdcard".count)))
        return #"[ "$(realpath \#(quoted))" = "$(realpath /sdcard)"\#(suffix) ] || { echo '目录已变化或无法访问'; exit 1; }"#
    }
}

struct PhoneItem: Identifiable, Hashable {
    let location: PhonePath
    let isFolder: Bool
    let bytes: Int64
    let modified: Date
    let inode: UInt64
    var id: String { location.name }
    var isAPK: Bool { !isFolder && id.lowercased().hasSuffix(".apk") }
    var isText: Bool {
        let ext = (id as NSString).pathExtension.lowercased()
        return !isFolder && ["txt", "md", "log", "json", "xml", "csv", "html", "css", "ini", "yaml", "yml", "js", "conf"].contains(ext)
    }

    // Names that can't be addressed reliably are left out and counted, so one
    // odd name doesn't hide the folder. Malformed records still fail.
    static func parse(_ output: String, in folder: PhonePath) throws -> PhoneListing {
        var found = [PhoneItem]()
        var uses = [String: Int]()
        var skipped = 0
        // Split by scalar. A name may start with a combining mark that would join the separator.
        for record in output.unicodeScalars.split(separator: "\0") {
            let parts = record.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false).map { String($0) }
            guard parts.count == 5, let type = parts[0].first,
                  let size = Int64(parts[1]), size >= 0,
                  let time = Double(parts[2]), time.isFinite, let inode = UInt64(parts[3]) else {
                throw DeskError("无法读取目录信息，请刷新后重试。")
            }
            let name = parts[4]
            guard !name.isEmpty, name != ".", name != "..", !name.unicodeScalars.contains("/") else {
                throw DeskError("无法读取目录信息，请刷新后重试。")
            }
            guard type == "-" || type == "d" else { continue }
            guard let child = try? folder.child(name) else { skipped += 1; continue }
            uses[name, default: 0] += 1
            found.append(PhoneItem(location: child, isFolder: type == "d", bytes: size,
                                   modified: Date(timeIntervalSince1970: time), inode: inode))
        }
        // Swift treats canonically equivalent names as equal, while Android keeps them apart.
        let items = found.filter { uses[$0.id] == 1 }
        return PhoneListing(items: items, skipped: skipped + found.count - items.count)
    }

    fileprivate func check() throws -> String {
        guard location != .root else { throw DeskError("请选择手机存储中的项目。") }
        let path = location.quoted
        let flag = isFolder ? "-d" : "-f"
        return """
        \(location.check)
        [ \(flag) \(path) ] && [ "$(stat -c %i \(path))" = '\(inode)' ] || { echo '项目已变化，请刷新后重试'; exit 1; }
        """
    }
}

struct PhoneListing {
    let items: [PhoneItem]
    let skipped: Int
}

struct PhoneDocument {
    let file: PhoneItem
    let text: String
    let digest: String
}

struct UploadProgress: Equatable {
    let itemIndex: Int
    let bytesSent: Int64
    let totalBytes: Int64

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, Double(bytesSent) / Double(totalBytes))
    }
}

struct AndroidFiles: Equatable {
    let tools: Toolchain
    let device: AndroidDevice
    let wireless: SavedWirelessDevice?

    // Whether a new connection reaches the phone this one was made for.
    func isSamePhone(as other: AndroidFiles) -> Bool {
        guard device.kind == other.device.kind, device.model == other.device.model else { return false }
        switch device.kind {
        case .usb: return device.id == other.device.id
        case .wireless: return wireless?.serial != nil && wireless?.serial == other.wireless?.serial
        case .emulator: return false
        }
    }

    // Recheck the selection after modal dialogs. Pin every subsequent command
    // to its original transport, even if the phone reconnects at the same IP.
    func verify() async throws {
        guard device.ready, try await tools.listedDevices().contains(device) else {
            throw DeskError("设备连接已变化，请重新选择设备。")
        }
        if device.kind == .wireless {
            guard let wireless, wireless.matches(device.id) else { throw WirelessLookupError.unverified }
            if wireless.hasIdentity {
                _ = try await tools.resolveWireless(wireless, among: [device], allowConnect: false)
            }
        }
    }

    private func run(_ args: [String], _ action: String, timeout: TimeInterval = 20) async throws -> String {
        let target = device.transportID.map { ["-t", $0] } ?? ["-s", device.id]
        let result = try await tools.runADB(target + args, timeout: timeout)
        return try result.checked(action)
    }

    @discardableResult
    private func shell(_ command: String, _ action: String, timeout: TimeInterval = 20) async throws -> String {
        try await run(["shell", "-T", command], action, timeout: timeout)
    }

    func list(_ folder: PhonePath) async throws -> PhoneListing {
        // Null-separated records preserve spaces, quotes and embedded newlines.
        // Earlier Android toybox builds lack find -printf.
        let command = #"""
        \#(folder.check)
        cd \#(folder.quoted) || exit 1
        if find . -maxdepth 0 -printf '' >/dev/null 2>&1; then
            find . -mindepth 1 -maxdepth 1 -printf '%M %s %T@ %i %f\000'
        else
            find . -mindepth 1 -maxdepth 1 -exec sh -c '
                for f do
                    meta=$(stat -c "%A %s %Y %i" "$f") || exit 1
                    printf "%s %s\000" "$meta" "${f#./}"
                done' sh {} +
        fi
        """#
        let output = try await shell(command, "打开文件夹", timeout: 60)
        return try PhoneItem.parse(output, in: folder)
    }

    func createFolder(in folder: PhonePath, name: String) async throws {
        let new = try folder.child(name)
        try await shell(folder.check + "\nmkdir " + new.quoted, "新建文件夹")
    }

    private func requireAvailable(_ to: PhonePath) -> String {
        """
        [ ! -e \(to.quoted) ] && [ ! -L \(to.quoted) ] || { echo '已存在同名项目，请先重命名'; exit 1; }
        """
    }

    private func moveIfFree(_ from: PhonePath, to: PhonePath) -> String {
        """
        \(requireAvailable(to))
        mv -nT \(from.quoted) \(to.quoted) && [ ! -e \(from.quoted) ]
        """
    }

    func rename(_ item: PhoneItem, to name: String) async throws {
        let destination = try item.location.parent.child(name)
        guard destination != item.location else { return }
        try await shell(try item.check() + "\n" + moveIfFree(item.location, to: destination), "重命名")
    }

    func delete(_ item: PhoneItem) async throws {
        let remove = item.isFolder ? "rm -r " : "rm "
        try await shell(try item.check() + "\n" + remove + item.location.quoted, "删除", timeout: 300)
    }

    private func uploadSize(_ url: URL) throws -> Int64 {
        guard url.isFileURL else { throw DeskError("请从 Mac 选择文件。") }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        func fileSize(_ file: URL) throws -> Int64? {
            let info = try file.resourceValues(forKeys: keys)
            if info.isDirectory == true, info.isSymbolicLink != true { return nil }
            guard info.isSymbolicLink != true, info.isRegularFile == true, let size = info.fileSize else {
                throw DeskError("仅支持普通文件和文件夹，请移除链接或特殊文件「\(file.lastPathComponent)」。")
            }
            return Int64(size)
        }
        if let size = try fileSize(url) { return size }
        var total: Int64 = 0
        var failure: Error?
        guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys),
            errorHandler: { _, error in failure = error; return false }) else { throw DeskError("无法读取 Mac 文件夹。") }
        for case let file as URL in files {
            try Task.checkCancellation()
            total += try fileSize(file) ?? 0
        }
        if let failure { throw failure }
        return total
    }

    func upload(_ url: URL, into folder: PhonePath) async throws {
        try await upload([url], into: folder, progress: nil)
    }

    func upload(_ urls: [URL], into folder: PhonePath,
                progress: (@MainActor @Sendable (UploadProgress) -> Void)?) async throws {
        let sizes = try urls.map { url in
            try Task.checkCancellation()
            return try uploadSize(url)
        }
        let total = sizes.reduce(0, +)
        var completed: Int64 = 0
        for (index, url) in urls.enumerated() {
            try Task.checkCancellation()
            let base = completed
            let size = sizes[index]
            let report: @MainActor @Sendable (Int64) -> Void = { bytes in
                // Only count the whole item once the staging file has been committed.
                guard !Task.isCancelled, bytes == 0 || bytes < size else { return }
                progress?(UploadProgress(itemIndex: index, bytesSent: base + bytes, totalBytes: total))
            }
            await report(0)
            do {
                // Recheck later selections and the device after waiting for the preceding transfers.
                if index > 0 { try await verify() }
                if index > 0, try uploadSize(url) != size { throw DeskError("文件大小已变化，请重新选择。") }
                try await publish(url, to: folder.child(url.lastPathComponent), replacing: nil,
                                  progress: progress == nil || size == 0 ? nil : report)
            } catch {
                try Task.checkCancellation()
                throw DeskError("已上传 \(index)/\(urls.count) 项。「\(url.lastPathComponent)」\(error.localizedDescription)")
            }
            try Task.checkCancellation()
            completed += size
            await progress?(UploadProgress(itemIndex: index, bytesSent: completed, totalBytes: total))
        }
    }

    // Redirected adb push output may stay silent until exit. Read only this
    // job's staging payload, excluding directory metadata from the byte count.
    private func observeUpload(_ payload: PhonePath, progress: (@MainActor @Sendable (Int64) -> Void)?) async {
        guard let progress else { return }
        let command = """
        if [ -f \(payload.quoted) ]; then
            stat -c %s \(payload.quoted)
        elif [ -d \(payload.quoted) ]; then
            find \(payload.quoted) -type f -exec stat -c %s {} + | awk '{n+=$1} END {printf "%.0f", n}'
        fi
        """
        var last: Int64 = 0
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(300)) }
            catch { return }
            guard let reply = try? await shell(command, "读取上传进度", timeout: 4),
                  let bytes = Int64(reply), bytes > last else { continue }
            last = bytes
            await progress(bytes)
        }
    }

    private func push(_ local: URL, to payload: PhonePath, progress: (@MainActor @Sendable (Int64) -> Void)?) async throws {
        // Keep the observer inside the push lifetime, including on failure or cancellation.
        async let _: Void = observeUpload(payload, progress: progress)
        _ = try await run(["push", local.path, payload.path], "上传到手机", timeout: 3600)
    }

    private func publish(_ local: URL, to destination: PhonePath, replacing document: PhoneDocument?,
                         progress: (@MainActor @Sendable (Int64) -> Void)? = nil) async throws {
        let stage = try destination.parent.child(".mirrordesk-" + UUID().uuidString)
        let payload = try stage.child("payload")
        let preflight = document == nil ? requireAvailable(destination) : ""
        do {
            // A cancelled mkdir may still have run on the phone, so it shares the cleanup below.
            try await shell(destination.parent.check + "\n" + preflight + "\nmkdir " + stage.quoted, "准备上传")
            try await push(local, to: payload, progress: progress)
            try Task.checkCancellation()
            let commit: String
            if let document {
                commit = """
                \(try document.file.check())
                digest=$(sha256sum < \(destination.quoted)) || exit 1
                [ "${digest%% *}" = '\(document.digest)' ] || { echo '文件已被修改，请重新打开后编辑'; exit 1; }
                mv -fT \(payload.quoted) \(destination.quoted)
                """
            } else {
                commit = moveIfFree(payload, to: destination)
            }
            try await shell(stage.check + "\n" + commit, "保存到手机")
        } catch {
            // Cancellation must not interrupt cleanup of this job's staging area.
            _ = await Task.detached { try? await shell(stage.check + "\nrm -r " + stage.quoted, "清理上传缓存") }.value
            throw error
        }
        _ = await Task.detached { try? await shell("rmdir " + stage.quoted, "清理上传缓存") }.value
    }

    @discardableResult
    func download(_ item: PhoneItem, into folder: URL) async throws -> URL {
        var check = try item.check()
        if item.isFolder {
            check += """

            special=$(find \(item.location.quoted) ! -type f ! -type d -print -quit) || exit 1
            [ -z "$special" ] || { echo '目录包含链接或特殊文件'; exit 1; }
            """
        }
        try await shell(check, "核对手机文件", timeout: 120)
        let fm = FileManager.default
        let destination = folder.appendingPathComponent(item.id)
        guard !fm.fileExists(atPath: destination.path) else { throw DeskError("Mac 上已有同名项目，请选择其他文件夹。") }
        let stage = folder.appendingPathComponent(".mirrordesk-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let payload = stage.appendingPathComponent("payload")
        _ = try await run(["pull", item.location.path, payload.path], "下载到 Mac", timeout: 3600)
        try Task.checkCancellation()
        try fm.moveItem(at: payload, to: destination)
        return destination
    }

    func readText(_ item: PhoneItem) async throws -> PhoneDocument {
        guard !item.isFolder, item.bytes <= 2_097_152 else { throw DeskError("可以编辑 2 MB 以内的 UTF-8 文本文件。") }
        let folder = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try await download(item, into: folder)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 2_097_153) ?? Data()
        guard data.count <= 2_097_152, !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            throw DeskError("请使用快速查看，或下载到 Mac 后编辑。仅支持 2 MB 以内的 UTF-8 文本。")
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return PhoneDocument(file: item, text: text, digest: digest)
    }

    func writeText(_ text: String, name: String, in folder: PhonePath, replacing original: PhoneDocument?) async throws {
        let destination = try folder.child(name)
        if let original, original.file.location != destination { throw DeskError("编辑的文件路径已变化。") }
        guard text.utf8.count <= 2_097_152, !text.contains("\0") else { throw DeskError("请输入 2 MB 以内的 UTF-8 文本。") }
        let dir = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("document")
        try Data(text.utf8).write(to: url)
        try await publish(url, to: destination, replacing: original)
    }

    static func temporaryFolder() throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("MirrorDesk-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return dir
    }

    func installAPK(_ url: URL) async throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "apk",
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw DeskError("请从 Mac 选择单个 APK 文件。")
        }
        let reply = try await run(["install", "-r", "--user", "current", url.path], "安装 APK", timeout: 600)
        try checkInstall(reply)
    }

    func installAPK(_ item: PhoneItem) async throws {
        guard item.isAPK else { throw DeskError("请选择一个 APK 文件。") }
        // A pipe keeps Package Manager from receiving a shared-storage file descriptor.
        let path = item.location.quoted
        let command = """
        \(try item.check())
        size=$(stat -c %s \(path)) || exit 1
        cat \(path) | pm install -r --user current -S "$size"
        """
        let reply = try await shell(command, "安装 APK", timeout: 600)
        try checkInstall(reply)
    }

    private func checkInstall(_ reply: String) throws {
        guard reply.components(separatedBy: .newlines).contains("Success") else {
            throw DeskError("安装未完成，请检查设备上的安装提示。\n" + String(reply.suffix(900)))
        }
    }
}
