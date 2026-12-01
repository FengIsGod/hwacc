import Foundation
import QuartzCore

/// Thread-safe counters written from VideoToolbox / network threads, read by `Stats.tick()`.
final class Counters: @unchecked Sendable {
    private let lock = NSLock()
    private var framesIn = 0
    private var framesOut = 0
    private var bytesOut = 0
    private var latencySum = 0.0
    private var latencyCount = 0

    func frameIn() {
        lock.lock(); framesIn += 1; lock.unlock()
    }

    func frameOut(bytes: Int, latency: Double) {
        lock.lock()
        framesOut += 1
        bytesOut += bytes
        latencySum += latency
        latencyCount += 1
        lock.unlock()
    }

    /// Returns and resets the counts accumulated since the last call.
    func drain() -> (framesIn: Int, framesOut: Int, bytesOut: Int, avgLatency: Double) {
        lock.lock()
        defer {
            framesIn = 0; framesOut = 0; bytesOut = 0; latencySum = 0; latencyCount = 0
            lock.unlock()
        }
        return (framesIn, framesOut, bytesOut, latencyCount > 0 ? latencySum / Double(latencyCount) : 0)
    }
}

@MainActor
final class Stats: ObservableObject {
    @Published var state = "Starting"
    @Published var source = "—"
    @Published var inFPS = 0.0
    @Published var outFPS = 0.0
    @Published var latencyMs = 0.0
    @Published var outMbps = 0.0
    @Published var thermal = ProcessInfo.processInfo.thermalState
    @Published var errors = 0
    @Published var dropped = 0
    @Published var log: [String] = []

    nonisolated let counters = Counters()
    private var lastTick = CACurrentMediaTime()

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func append(_ line: String) {
        log.append("\(Self.timeFormat.string(from: Date())) \(line)")
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }

    func tick() {
        let now = CACurrentMediaTime()
        let dt = max(now - lastTick, 0.001)
        lastTick = now
        let c = counters.drain()
        inFPS = Double(c.framesIn) / dt
        outFPS = Double(c.framesOut) / dt
        outMbps = Double(c.bytesOut) * 8 / dt / 1_000_000
        if c.framesOut > 0 { latencyMs = c.avgLatency * 1000 }
        thermal = ProcessInfo.processInfo.thermalState
    }

    /// Plain-text status + log for `yt4k --log`.
    func snapshotText() -> String {
        var lines = [
            "State: \(state)", "Source: \(source)", "Errors: \(errors)", "Dropped frames: \(dropped)",
            String(format: "Input: %.1f fps  Output: %.1f fps  Latency: %.0f ms  Out: %.1f Mbps", inFPS, outFPS, latencyMs, outMbps),
            "Thermal: \(thermal.label)", "--- log (oldest first) ---",
        ]
        lines += log
        return lines.joined(separator: "\n") + "\n"
    }

    // Helpers callable from any thread.
    nonisolated func post(_ line: String) {
        Task { @MainActor in self.append(line) }
    }

    nonisolated func setState(_ s: String) {
        Task { @MainActor in self.state = s; self.append(s) }
    }

    nonisolated func setSource(_ s: String) {
        Task { @MainActor in self.source = s; self.append("source: \(s)") }
    }

    nonisolated func frameDropped() {
        Task { @MainActor in self.dropped += 1 }
    }

    nonisolated func error(_ s: String) {
        Task { @MainActor in self.errors += 1; self.append("ERROR: \(s)") }
    }
}

extension ProcessInfo.ThermalState {
    var label: String {
        switch self {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "CRITICAL"
        @unknown default: return "unknown"
        }
    }
}
