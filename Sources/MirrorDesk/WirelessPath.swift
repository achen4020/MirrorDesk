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
        guard let parts = WirelessAddress.parts(of: endpoint),
              let number = UInt16(parts.port), let port = NWEndpoint.Port(rawValue: number) else { return .unavailable }
        let connection = NWConnection(host: NWEndpoint.Host(parts.host), port: port, using: .tcp)
        return await withCheckedContinuation { continuation in
            let probe = EndpointProbe(connection: connection, continuation: continuation)
            probe.start()
        }
    }
}

private final class EndpointProbe: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.mirrordesk.android.wireless-path")
    private let connection: NWConnection
    // State updates and the deadline both finish on the connection's serial queue.
    private var continuation: CheckedContinuation<WirelessPath, Never>?

    init(connection: NWConnection, continuation: CheckedContinuation<WirelessPath, Never>) {
        self.connection = connection
        self.continuation = continuation
    }

    func start() {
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
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [self] in
            finish(connection.currentPath?.unsatisfiedReason == .localNetworkDenied ? .localNetworkDenied : .unavailable)
        }
    }

    private func finish(_ result: WirelessPath) {
        guard let continuation else { return }
        self.continuation = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(returning: result)
    }
}
