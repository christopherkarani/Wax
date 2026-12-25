import SwiftUI
import UIKit
import WaxFMBenchCore

/// Runs `wax-fm-bench` commands on an iPhone. Start it with the same arguments through
/// `xcrun devicectl device process launch`; see Benchmarks/README.md.
///
/// `--data` is always the bundled question set. `--out`, `--taught` and `--prompts` are file
/// names in the app's Documents folder.
@main
struct FMBenchApp: App {
    @State private var status = "Running. Keep the phone unlocked and this app open."

    var body: some Scene {
        WindowGroup {
            Text(status)
                .padding()
                .task { await run() }
        }
    }

    private func run() async {
        // The on-device model limits apps in the background, so keep the screen on.
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        let started = ContinuousClock.now
        report("start")
        do {
            try await FMBenchCommand.run(arguments: Self.resolved(Array(CommandLine.arguments.dropFirst())))
            status = "Done."
        } catch {
            status = "Failed: \(error)"
        }
        report("end")
        print("fm-bench-app: \(status) after \(started.duration(to: .now))")
        exit(status == "Done." ? 0 : 1)
    }

    private func report(_ moment: String) {
        let device = UIDevice.current
        print("fm-bench-app: \(moment) battery=\(device.batteryLevel) charging=\(device.batteryState != .unplugged) "
            + "thermal=\(ProcessInfo.processInfo.thermalState.rawValue) os=\(device.systemVersion)")
    }

    private static func resolved(_ arguments: [String]) -> [String] {
        var arguments = arguments
        for index in arguments.indices.dropLast() where ["--out", "--taught", "--prompts"].contains(arguments[index]) {
            arguments[index + 1] = URL.documentsDirectory.appending(path: arguments[index + 1]).path
        }
        if let data = Bundle.main.url(forResource: "fm-recall", withExtension: "json") {
            arguments += ["--data", data.path]
        }
        return arguments
    }
}
