import SwiftUI

struct StatusView: View {
    @ObservedObject var stats: Stats
    let capabilities: [String]
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            List {
                Section("Status") {
                    row("State", stats.state)
                    row("Source", stats.source)
                    row("Errors", "\(stats.errors)")
                    row("Dropped frames", "\(stats.dropped)")
                }
                Section("Performance") {
                    row("Input", String(format: "%.1f fps", stats.inFPS))
                    row("Output", String(format: "%.1f fps", stats.outFPS))
                    row("Latency", String(format: "%.0f ms", stats.latencyMs))
                    row("Bitrate out", String(format: "%.1f Mbps", stats.outMbps))
                    row("Thermal", stats.thermal.label)
                        .foregroundStyle(stats.thermal.rawValue >= 2 ? Color.red : Color.primary)
                }
                Section("Device") {
                    ForEach(capabilities, id: \.self) { Text($0).font(.footnote) }
                    Text("Keep this app open and the screen on while watching.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Log") {
                    ForEach(Array(stats.log.suffix(80).reversed().enumerated()), id: \.offset) { _, line in
                        Text(line).font(.system(.caption2, design: .monospaced))
                    }
                }
            }
            .navigationTitle("HWAcc")
        }
        .onReceive(timer) { _ in stats.tick() }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}
