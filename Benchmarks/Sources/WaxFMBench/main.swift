import Foundation
import WaxFMBenchCore

// wax-fm-bench teach      --data fm-recall.json --out taught.jsonl
// wax-fm-bench answer     --data fm-recall.json --taught taught.jsonl --condition full --out answers.jsonl
// wax-fm-bench chat       --data fm-recall.json --taught taught.jsonl --session modifier --turns 150
// wax-fm-bench concurrent --data fm-recall.json --taught taught.jsonl --sessions 8
//
// Measures `.waxMemory(memory)` with Apple's on-device model. `teach` tells the model each fact
// in its own session and records the reply. `answer` rebuilds a store from those turns and asks
// every question in a new session. Score with scripts/fm_recall_score.py. See README.md.

do {
    try await FMBenchCommand.run(arguments: Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("wax-fm-bench: \(error)\n".utf8))
    exit(1)
}
