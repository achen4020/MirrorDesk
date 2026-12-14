import Darwin
import Foundation

struct CommandOutput {
    let status: Int32
    let text: String

    func checked(_ action: String) throws -> String {
        guard status == 0 else {
            throw DeskError("\(action)失败。\n" + (text.isEmpty ? "退出码 \(status)" : String(text.suffix(1900))))
        }
        return text
    }

    func checkAccess(to endpoint: String) throws {
        let address = endpoint.lowercased()
        for line in text.components(separatedBy: .newlines) {
            let message = line.lowercased().trimmingCharacters(in: .whitespaces)
            guard let separator = message.range(of: ": ", options: .backwards) else { continue }
            let prefix = message[..<separator.lowerBound]
            guard prefix.hasSuffix(" '\(address)'") || prefix.hasSuffix(" \(address)") else { continue }
            let reason: ADBAddressFailure.Reason
            switch message[separator.upperBound...] {
            case "operation not permitted", "permission denied": reason = .denied
            case "no route to host", "host is down", "network is unreachable", "network is down": reason = .noRoute
            case "operation timed out", "connection timed out": reason = .timeout
            default: continue
            }
            throw ADBAddressFailure(endpoint: endpoint, reason: reason, reply: String(line.suffix(600)))
        }
    }

    func connected(to endpoint: String) throws {
        try checkAccess(to: endpoint)
        if text.localizedCaseInsensitiveContains("failed to authenticate") {
            throw DeskError("手机未接受这台 Mac 的调试授权。请解锁手机确认授权，或在「无线调试」中重新配对。")
        }
        // Some adb versions omit the TLS failure reason and still exit successfully.
        let bareFailure = "failed to connect to " + endpoint.lowercased()
        for line in text.components(separatedBy: .newlines) {
            let message = line.trimmingCharacters(in: .whitespaces).lowercased()
            if message == bareFailure || message == "failed to connect to '\(endpoint.lowercased())'" {
                throw ADBAddressFailure(endpoint: endpoint, reason: .incomplete, reply: line)
            }
        }
        let reply = try checked("无线连接")
        let ok = reply.components(separatedBy: .newlines).contains {
            let line = $0.lowercased()
            return line.hasPrefix("connected to ") || line.hasPrefix("already connected to ")
        }
        guard ok else { throw DeskError("无线连接未成功。请核对手机 IP、连接端口和 Wi-Fi。\n" + String(reply.suffix(600))) }
    }
}

private final class ProcessGate: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var expired = false

    func attach(_ process: Process) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            terminate(process)
            return false
        }
        self.process = process
        lock.unlock()
        return true
    }

    func detach() {
        lock.lock()
        process = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let target = process
        lock.unlock()
        terminate(target)
    }

    func expire() {
        lock.lock()
        guard let target = process, target.isRunning, !cancelled else {
            lock.unlock()
            return
        }
        expired = true
        lock.unlock()
        terminate(target)
    }

    var isCancelled: Bool { lock.withLock { cancelled } }
    var isExpired: Bool { lock.withLock { expired } }

    private func terminate(_ process: Process?) {
        guard let process, process.isRunning else { return }
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}

enum Command {
    // Short commands write to a private file so a noisy child or a long-lived
    // adb daemon cannot keep the result pipe open after the client exits.
    static func run(_ executable: URL, _ arguments: [String], input: String? = nil,
                    environment: [String: String]? = nil, timeout: TimeInterval = 9) async throws -> CommandOutput {
        try Task.checkCancellation()
        let gate = ProcessGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let fm = FileManager.default
                        let capture = fm.temporaryDirectory.appendingPathComponent("mirrordesk-cmd-" + UUID().uuidString)
                        guard fm.createFile(atPath: capture.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                            throw DeskError("无法创建临时日志文件。")
                        }
                        defer { try? fm.removeItem(at: capture) }
                        let output = try FileHandle(forWritingTo: capture)
                        defer { try? output.close() }
                        let process = Process()
                        process.executableURL = executable
                        process.arguments = arguments
                        process.environment = environment
                        process.standardOutput = output
                        process.standardError = output
                        let pipe = input == nil ? nil : Pipe()
                        if let pipe { process.standardInput = pipe }
                        else { process.standardInput = FileHandle.nullDevice }
                        if gate.isCancelled { throw CancellationError() }
                        try process.run()
                        guard gate.attach(process) else {
                            if let pipe {
                                try? pipe.fileHandleForReading.close()
                                try? pipe.fileHandleForWriting.close()
                            }
                            process.waitUntilExit()
                            throw CancellationError()
                        }
                        defer { gate.detach() }
                        let watchdog = DispatchWorkItem { gate.expire() }
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
                        if let pipe, let input {
                            try? pipe.fileHandleForReading.close()
                            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                            try? pipe.fileHandleForWriting.write(contentsOf: Data((input + "\n").utf8))
                            try? pipe.fileHandleForWriting.close()
                        }
                        // Foundation delivers child-exit events through a run loop.
                        // Wait on the launching thread so short-lived clients cannot
                        // lose their notification while the launch thread is blocked.
                        process.waitUntilExit()
                        watchdog.cancel()
                        if gate.isCancelled { throw CancellationError() }
                        if gate.isExpired {
                            throw DeskError("\(executable.lastPathComponent) 响应超时，请检查设备连接后重试。")
                        }
                        let data = try Data(contentsOf: capture)
                        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        continuation.resume(returning: CommandOutput(status: process.terminationStatus, text: text))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            gate.cancel()
        }
    }
}

// Only this instance's scrcpy child is signalled. The shared adb server stays
// available for Android Studio and other devices.
final class MirrorProcess {
    private let process = Process()
    private let reader: FileHandle
    private let writer: FileHandle
    private let wakeReader: FileHandle
    private let wakeWriter: FileHandle
    private let onLine: (String) -> Void
    private let onExit: (Int32) -> Void

    init(executable: URL, arguments: [String], environment: [String: String],
         onLine: @escaping (String) -> Void, onExit: @escaping (Int32) -> Void) throws {
        // scrcpy buffers its client-side INFO logs until exit when stdout is a
        // pipe. A terminal makes resolution, renderer and recorder events live.
        var master: Int32 = -1
        var slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw DeskError("无法打开投屏日志通道。请重新启动映台后再试。") }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(slave, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(master, F_GETFL)
        if flags >= 0 { _ = fcntl(master, F_SETFL, flags | O_NONBLOCK) }
        var wake: [Int32] = [-1, -1]
        guard Darwin.pipe(&wake) == 0 else {
            Darwin.close(master)
            Darwin.close(slave)
            throw DeskError("无法打开投屏状态通道。请重新启动映台后再试。")
        }
        _ = fcntl(wake[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(wake[1], F_SETFD, FD_CLOEXEC)
        reader = FileHandle(fileDescriptor: master, closeOnDealloc: true)
        writer = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        wakeReader = FileHandle(fileDescriptor: wake[0], closeOnDealloc: true)
        wakeWriter = FileHandle(fileDescriptor: wake[1], closeOnDealloc: true)
        process.executableURL = executable
        process.arguments = arguments
        var terminalEnvironment = environment
        terminalEnvironment["TERM"] = "dumb"
        terminalEnvironment["NO_COLOR"] = "1"
        process.environment = terminalEnvironment
        process.standardOutput = writer
        process.standardError = writer
        process.standardInput = FileHandle.nullDevice
        self.onLine = onLine
        self.onExit = onExit
    }

    func start() throws {
        defer { try? writer.close() }
        // Closing wakeWriter on exit wakes the PTY poll loop even if a grandchild
        // (such as a forked adb daemon) inherited the slave terminal fd.
        process.terminationHandler = { [wakeWriter] _ in
            try? wakeWriter.close()
        }
        try process.run()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var buffer = Data()
            var bytes = [UInt8](repeating: 0, count: 8192)
            let masterFD = reader.fileDescriptor
            let wakeFD = wakeReader.fileDescriptor
            var exited = false
            var drainDeadline = ContinuousClock.now
            while true {
                var fds = exited
                    ? [pollfd(fd: masterFD, events: Int16(POLLIN), revents: 0)]
                    : [pollfd(fd: masterFD, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0)]
                let timeoutMs: Int32
                if exited {
                    let remaining = ContinuousClock.now.duration(to: drainDeadline)
                    let ms = remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000
                    if ms <= 0 { break }
                    timeoutMs = Int32(min(ms, 200))
                } else {
                    timeoutMs = -1
                }
                let ready = fds.withUnsafeMutableBufferPointer { Darwin.poll($0.baseAddress, nfds_t($0.count), timeoutMs) }
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 {
                    if exited { break }
                    continue
                }
                if !exited && fds[1].revents != 0 {
                    exited = true
                    drainDeadline = ContinuousClock.now.advanced(by: .milliseconds(150))
                }
                let masterEvents = fds[0].revents
                if (masterEvents & Int16(POLLIN)) != 0 {
                    let count = bytes.withUnsafeMutableBytes { Darwin.read(masterFD, $0.baseAddress, $0.count) }
                    if count < 0 {
                        if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                        break
                    }
                    if count == 0 { break }
                    buffer.append(contentsOf: bytes.prefix(count))
                    while let end = buffer.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                        emit(buffer[..<end])
                        buffer.removeSubrange(...end)
                    }
                    if buffer.count > 32_768 {
                        emit(buffer[...])
                        buffer.removeAll(keepingCapacity: true)
                    }
                    if exited && ContinuousClock.now >= drainDeadline { break }
                } else if (masterEvents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                    break
                }
            }
            if !buffer.isEmpty { emit(buffer[...]) }
            try? reader.close()
            try? wakeReader.close()
            process.waitUntilExit()
            let status = process.terminationStatus
            DispatchQueue.main.async { [onExit] in onExit(status) }
        }
    }

    private func emit(_ bytes: Data.SubSequence) {
        var text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        if text.contains("\u{1B}") {
            let terminalCodes = #"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)|\x1B\[[0-?]*[ -/]*[@-~]"#
            text = text.replacingOccurrences(of: terminalCodes, with: "", options: .regularExpression)
        }
        if !text.isEmpty { DispatchQueue.main.async { [onLine] in onLine(text) } }
    }

    func stop() {
        guard process.isRunning else { return }
        process.interrupt()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [process] in
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}
