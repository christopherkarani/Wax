// The checks of the app, without the app.

import Checks
import Foundation
import Wax

// So that every line can be seen at once, also in a log.
setvbuf(stdout, nil, _IOLBF, 0)

let arguments = CommandLine.arguments.dropFirst()

if arguments.first == "writer", arguments.count == 4 {
    try await write(to: arguments[2], as: arguments[3], pause: Int(arguments[4]) ?? 0)
}

if arguments.first == "examples", arguments.count == 2 {
    let wax = try await WaxStore.open(at: URL(filePath: arguments[2], directoryHint: .isDirectory))
    try await wax.remember(Examples.all)
    try await wax.settle()
    exit(0)
}

let helper = Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])
let every = Check.all + Check.long
let wanted = arguments.isEmpty ? Check.all : every.filter { arguments.contains($0.id) }
guard !wanted.isEmpty else {
    print("There is no such check. There are: \(every.map(\.id).joined(separator: ", "))")
    exit(2)
}
var failed = 0
for check in wanted {
    print("       \(check.title)…")
    let report = await check.run(helper: helper) { _ in }
    print("\(report.passed ? "ok    " : "FAILED") \(check.title) (\(String(format: "%.1f", report.seconds)) s)")
    for line in report.lines { print("       \(line.ok ? " " : "✗") \(line.text)") }
    if !report.passed { failed += 1 }
}
exit(failed == 0 ? 0 : 1)
