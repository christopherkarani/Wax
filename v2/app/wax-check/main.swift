// The checks of the app, without the app.

import Checks
import Foundation
import Wax

/// Prints a line at once, also into a file. Nobody may be reading any more, as with `| head`.
func say(_ line: String) {
    do {
        try FileHandle.standardOutput.write(contentsOf: Data("\(line)\n".utf8))
    } catch {
        exit(1)
    }
}

let arguments = CommandLine.arguments.dropFirst()

if arguments.first == "writer", arguments.count == 4 {
    try await write(to: arguments[2], as: arguments[3], pause: Int(arguments[4]) ?? 0)
}

if arguments.first == "examples", arguments.count == 2 {
    let wax = try await WaxStore.open(at: URL(filePath: arguments[2], directoryHint: .isDirectory))
    try await wax.remember(Examples.all)
    try await wax.remember("The user wants commit messages in English.", from: .agent, in: Examples.space, isRule: true)
    try await wax.settle()
    exit(0)
}

let helper = Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])
let every = Check.all + Check.long
let wanted = arguments.isEmpty ? Check.all : every.filter { arguments.contains($0.id) }
guard !wanted.isEmpty else {
    say("There is no such check. There are: \(every.map(\.id).joined(separator: ", "))")
    exit(2)
}
var failed = 0
for check in wanted {
    say("       \(check.title)…")
    // As it goes on, so that it is clear where it was if it is stopped.
    let report = await check.run(helper: helper) { say("         \($0)") }
    say("\(report.passed ? "ok    " : "FAILED") \(check.title) (\(String(format: "%.1f", report.seconds)) s)")
    if !report.passed { failed += 1 }
}
exit(failed == 0 ? 0 : 1)
