import Foundation
import HWCore
import Network

enum SessionError: Error, CustomStringConvertible {
    case notAV1(String)
    case noSequenceHeader

    var description: String {
        switch self {
        case .notAV1(let fourcc): return "input is \(fourcc), expected AV01"
        case .noSequenceHeader: return "first frame has no AV1 sequence header (not a keyframe?)"
        }
    }
}

/// One PC connection: config line → IVF → Transcoder → HEVC back on the same socket.
final class Session {
    private let connection: NWConnection
    private let stats: Stats
    private let net = DispatchQueue(label: "hwacc.session.net")
    private let work = DispatchQueue(label: "hwacc.session.work")

    // Accessed only on `work`.
    private var configBuffer = Data()
    private var config: SessionConfig?
    private let reader = IVFReader()
    private var header: IVFHeader?
    private var transcoder: Transcoder?
    private var closed = false

    init(connection: NWConnection, stats: Stats) {
        self.connection = connection
        self.stats = stats
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.stats.setState("Connected")
            case .failed(let error): self?.stats.error("connection failed: \(error)")
            default: break
            }
        }
        connection.start(queue: net)
        receive()
    }

    func cancel() {
        work.async { [self] in close() }
        transcoder?.abort()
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
            if let data, !data.isEmpty { try process(data) }
            if let error { throw error }
            if isComplete {
                finish()
                return
            }
            receive() // only ask for more after this chunk is in the pipeline
        } catch {
            stats.error("\(error)")
            transcoder?.abort()
            close()
        }
    }

    private func process(_ data: Data) throws {
        var bytes = data
        if config == nil {
            configBuffer.append(data)
            guard let (cfg, rest) = try ConfigLine.split(configBuffer) else { return }
            config = cfg
            configBuffer = Data()
            bytes = rest
            stats.post("config: \(cfg.bitrate / 1_000_000) Mbps, keyframe every \(cfg.keyint)")
        }
        guard !bytes.isEmpty, let config else { return }

        for event in try reader.feed(bytes) {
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
                    let fps = Double(h.timebaseDen) / Double(max(h.timebaseNum, 1))
                    stats.setSource("AV1 \(h.width)x\(h.height) \(seq.bitDepth)-bit @ \(String(format: "%.2f", fps)) fps")
                    stats.setState("Transcoding")
                }
                try transcoder?.submit(frame)
            }
        }
    }

    private func send(_ data: Data, _ done: @escaping () -> Void) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            done()
            if let error { self?.stats.error("send failed: \(error)") }
        })
    }

    private func finish() {
        transcoder?.finish()
        closed = true
        stats.setState("Finished — waiting for PC")
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in self?.connection.cancel() })
    }

    private func close() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        stats.setState("Disconnected — waiting for PC")
    }
}
