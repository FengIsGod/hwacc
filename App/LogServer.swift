import Foundation
import Network

/// Serves the status + log as plain text on port 5556 (`yt4k --log`), then closes.
final class LogServer {
    private let port: UInt16
    private let stats: Stats
    private let queue = DispatchQueue(label: "hwacc.logserver")
    private var listener: NWListener?

    init(port: UInt16 = 5556, stats: Stats) {
        self.port = port
        self.stats = stats
    }

    func start() {
        guard let listener = try? NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!) else {
            stats.post("log server: cannot listen on \(port)")
            return
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            Task { @MainActor in
                let text = self.stats.snapshotText()
                connection.send(content: Data(text.utf8), contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }
}
