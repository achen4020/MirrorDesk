import Foundation
import Network

struct ADBAddressFailure: LocalizedError {
    enum Reason { case denied, noRoute, timeout, incomplete }
    let endpoint: String
    let reason: Reason
    let reply: String
    var errorDescription: String? { "ADB 未能连接 \(endpoint)。\n" + reply }
}

enum WirelessPath {
    case reachable, localNetworkDenied, accessRestricted, refused, noRoute, reachableViaWiFi, unavailable

    // Probe only the reported endpoint, from the app's own network context.
    // Opening the TCP connection sends no pairing code or ADB commands.
    static func check(_ endpoint: String) async -> Self {
        guard !Task.isCancelled,
              let parts = WirelessAddress.parts(of: endpoint),
              let number = UInt16(parts.port), let port = NWEndpoint.Port(rawValue: number) else { return .unavailable }
        let host = NWEndpoint.Host(parts.host)
        let result = await probe(NWConnection(host: host, port: port, using: .tcp))
        guard result == .noRoute, !Task.isCancelled else { return result }
        // A wired interface can own the default route to the same subnet.
        // Check Wi-Fi separately without changing the Mac's network settings.
        let wifi = NWParameters.tcp
        wifi.requiredInterfaceType = .wifi
        let alternate = await probe(NWConnection(host: host, port: port, using: wifi))
        switch alternate {
        case .reachable: return .reachableViaWiFi
        case .localNetworkDenied, .refused: return alternate
        default: return result
        }
    }

    private static func probe(_ connection: NWConnection) async -> Self {
        let probe = EndpointProbe(connection: connection)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                probe.start(continuation: continuation)
            }
        } onCancel: {
            probe.cancel()
        }
    }

    static func failure(_ error: NWError, localNetworkDenied: Bool) -> Self {
        if localNetworkDenied { return .localNetworkDenied }
        switch error {
        case .posix(.ECONNREFUSED): return .refused
        case .posix(.EPERM), .posix(.EACCES): return .accessRestricted
        case .posix(.EHOSTUNREACH), .posix(.EHOSTDOWN), .posix(.ENETUNREACH), .posix(.ENETDOWN): return .noRoute
        default: return .unavailable
        }
    }
}

private final class EndpointProbe: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.mirrordesk.android.wireless-path")
    private let connection: NWConnection
    // State updates, cancellation, and the deadline all finish on the connection's serial queue.
    private var continuation: CheckedContinuation<WirelessPath, Never>?
    private var timeout: DispatchWorkItem?
    private var cancelled = false

    init(connection: NWConnection) {
        self.connection = connection
    }

    func start(continuation: CheckedContinuation<WirelessPath, Never>) {
        queue.async { [self] in
            if cancelled {
                continuation.resume(returning: .unavailable)
                return
            }
            self.continuation = continuation
            connection.stateUpdateHandler = { [self] state in
                switch state {
                case .ready: finish(.reachable)
                case .waiting(let error), .failed(let error):
                    let result = WirelessPath.failure(error, localNetworkDenied: connection.currentPath?.unsatisfiedReason == .localNetworkDenied)
                    if result != .unavailable { finish(result) }
                    else if case .failed = state { finish(.unavailable) }
                default: break
                }
            }
            let deadline = DispatchWorkItem { [weak self] in
                guard let self else { return }
                finish(connection.currentPath?.unsatisfiedReason == .localNetworkDenied ? .localNetworkDenied : .unavailable)
            }
            timeout = deadline
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 5, execute: deadline)
        }
    }

    func cancel() {
        queue.async { [self] in
            cancelled = true
            finish(.unavailable)
        }
    }

    private func finish(_ result: WirelessPath) {
        timeout?.cancel()
        timeout = nil
        guard let continuation else { return }
        self.continuation = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(returning: result)
    }
}
