import Foundation
import HWCore
import Network

enum SessionError: Error, CustomStringConvertible {
    case notAV1(String)
    case noSequenceHeader
    case closedEarly

    var description: String {
        switch self {
        case .notAV1(let fourcc): return "input is \(fourcc), expected AV01"
        case .noSequenceHeader: return "first frame has no AV1 sequence header (not a keyframe?)"
        case .closedEarly: return "PC closed the connection before the end marker"
        }
    }
}

/// One PC connection: config line → IVF → Transcoder → HEVC back on the same socket.
/// The stream ends with the in-band IVF end marker (usbmuxd cannot carry a TCP half-close).
final class Session {
    private let connection: NWConnection
    private let stats: Stats
    private let net = DispatchQueue(label: "hwacc.session.net")
    private let work = DispatchQueue(label: "hwacc.session.work")

    // Shared between the server queue (cancel) and `work`.
    private let stateLock = NSLock()
    private var cancelled = false
    private var _transcoder: Transcoder?

    // Accessed only on `work`.
    private var configBuffer = Data()
    private var config: SessionConfig?
    private let reader = IVFReader()
    private var header: IVFHeader?
    private var closed = false

    init(connection: NWConnection, stats: Stats) {
        self.connection = connection
        self.stats = stats
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.stats.setState("Connected")
            case .failed(let error): self?.stats.post("connection failed: \(error)")
            default: break
            }
        }
        connection.start(queue: net)
        receive()
    }

    private var transcoder: Transcoder? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _transcoder }
        set { stateLock.lock(); _transcoder = newValue; stateLock.unlock() }
    }

    private var isCancelled: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return cancelled
    }

    /// Called from the server queue when a new connection replaces this one.
    func cancel() {
        stateLock.lock()
        cancelled = true
        let t = _transcoder
        stateLock.unlock()
        t?.abort() // unblocks a submit() waiting for in-flight frames
        work.async { self.close() } // keeps self alive until VT has drained
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            // Process off the network queue: submit() may block for backpressure, and send
            // completions (which unblock it) arrive on `net`.
            self.work.async { self.handle(data: data, isComplete: isComplete, error: error) }
        }
    }

    private func handle(data: Data?, isComplete: Bool, error: NWError?) {
        guard !closed else { return }
        do {
            if let data, !data.isEmpty, try process(data) {
                finish()
                return
            }
            if isCancelled { close(); return }
            if let error { throw error }
            if isComplete { throw SessionError.closedEarly }
            receive() // only ask for more after this chunk is in the pipeline
        } catch {
            if isCancelled {
                // replaced by a newer connection: not an error
            } else if config == nil {
                stats.post("connection closed before any data (probe)") // yt4k --check / port probes
            } else {
                stats.error("\(error)")
            }
            close()
        }
    }

    /// Returns true when the end marker was reached.
    private func process(_ data: Data) throws -> Bool {
        var bytes = data
        if config == nil {
            configBuffer.append(data)
            guard let (cfg, rest) = try ConfigLine.split(configBuffer) else { return false }
            config = cfg
            configBuffer = Data()
            bytes = rest
            stats.post("config: \(cfg.bitrate / 1_000_000) Mbps, keyframe every \(cfg.keyint)")
        }
        guard !bytes.isEmpty, let config else { return false }

        for event in try reader.feed(bytes) {
            if isCancelled { return false }
            switch event {
            case .header(let h):
                guard h.fourcc == "AV01" else { throw SessionError.notAV1(h.fourcc) }
                header = h
            case .frame(let frame):
                if transcoder == nil {
                    guard let h = header, let seq = try AV1.findSequenceHeader(in: frame.data) else {
                        throw SessionError.noSequenceHeader
                    }
                    transcoder = try Transcoder(header: h, sequence: seq, config: config, stats: stats) { [weak self] data, done in
                        self?.send(data, done) ?? done()
                    }
                    let fps = config.fpsNum.flatMap { n in config.fpsDen.map { Double(n) / Double($0) } }
                    stats.setSource("AV1 \(h.width)x\(h.height) \(seq.bitDepth)-bit"
                        + (fps.map { String(format: " @ %.3f fps", $0) } ?? ""))
                    stats.setState("Transcoding")
                }
                try transcoder?.submit(frame)
            case .end:
                return true
            }
        }
        return false
    }

    private func send(_ data: Data, _ done: @escaping () -> Void) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            done()
            if let error { self?.stats.post("send failed: \(error)") }
        })
    }

    private func finish() {
        closed = true
        if let t = transcoder {
            t.finish() // every encoded frame is queued on the connection after this
            t.shutdown()
        }
        stats.setState("Finished — waiting for PC")
        // Close only after the queued HEVC has been handed to the network stack.
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in self?.connection.cancel() })
    }

    private func close() {
        guard !closed else { return }
        closed = true
        if let t = transcoder {
            t.abort()
            t.shutdown()
        }
        connection.cancel()
        stats.setState(isCancelled ? "Replaced by a new connection" : "Disconnected — waiting for PC")
    }
}
