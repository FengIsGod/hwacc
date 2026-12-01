import Foundation
import Network

/// TCP listener reached from the PC through usbmuxd (`iproxy 5555 5555`).
/// Only one session at a time: a new connection replaces the previous one.
final class Server {
    private let port: UInt16
    private let stats: Stats
    private let queue = DispatchQueue(label: "hwacc.server")
    private var listener: NWListener?
    private var current: Session?

    init(port: UInt16 = 5555, stats: Stats) {
        self.port = port
        self.stats = stats
    }

    func start() {
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.stats.setState("Waiting for PC on port \(self.port)")
                case .failed(let error):
                    self.stats.error("listener failed: \(error) — restarting")
                    self.queue.asyncAfter(deadline: .now() + 1) { self.restart() }
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                if self.current != nil { self.stats.post("new connection replaces the previous one") }
                self.current?.cancel()
                self.current = Session(connection: connection, stats: self.stats)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            stats.error("cannot listen on \(port): \(error)")
        }
    }

    private func restart() {
        listener?.cancel()
        listener = nil
        start()
    }
}
