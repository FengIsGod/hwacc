import SwiftUI
import UIKit

@main
struct HWAccApp: App {
    @StateObject private var stats = Stats()
    @State private var server: Server?
    @State private var logServer: LogServer?
    @State private var capabilities: [String] = []

    var body: some Scene {
        WindowGroup {
            StatusView(stats: stats, capabilities: capabilities)
                .onAppear {
                    // The app must stay in the foreground: iOS suspends background apps.
                    UIApplication.shared.isIdleTimerDisabled = true
                    if capabilities.isEmpty {
                        capabilities = Capabilities.report()
                        capabilities.forEach { stats.append($0) }
                    }
                    if logServer == nil {
                        let l = LogServer(port: 5556, stats: stats)
                        l.start()
                        logServer = l
                    }
                    if server == nil {
                        let s = Server(port: 5555, stats: stats)
                        s.start()
                        server = s
                    }
                }
        }
    }
}
