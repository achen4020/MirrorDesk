import Foundation
import Network

struct ADBAddressDenial: LocalizedError {
    let endpoint: String
    let reply: String
    var errorDescription: String? { "ADB 访问 \(endpoint) 时被拒绝。\n" + reply }
}

enum WirelessPath {
    case reachable, localNetworkDenied, accessRestricted, refused, unavailable

    // Probe only the reported endpoint, from the app's own network context.
    // Opening the TCP connection sends no pairing code or ADB commands.
    static func check(_ endpoint: String) async -> Self {
        guard !Task.isCancelled,
              let parts = WirelessAddress.parts(of: endpoint),
              let number = UInt16(parts.port), let port = NWEndpoint.Port(rawValue: number) else { return .unavailable }
        let connection = NWConnection(host: NWEndpoint.Host(parts.host), port: port, using: .tcp)
        let probe = EndpointProbe(connection: connection)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                probe.start(continuation: continuation)
            }
        } onCancel: {
            probe.cancel()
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
                    if connection.currentPath?.unsatisfiedReason == .localNetworkDenied { finish(.localNetworkDenied) }
                    else if case .posix(.ECONNREFUSED) = error { finish(.refused) }
                    else if case .posix(let code) = error, code == .EPERM || code == .EACCES { finish(.accessRestricted) }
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
