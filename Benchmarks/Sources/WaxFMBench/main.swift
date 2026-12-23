import Foundation

// wax-fm-bench teach      --data fm-recall.json --out taught.jsonl
// wax-fm-bench answer     --data fm-recall.json --taught taught.jsonl --condition full --out answers.jsonl
// wax-fm-bench chat       --data fm-recall.json --taught taught.jsonl --session modifier --turns 150
// wax-fm-bench concurrent --data fm-recall.json --taught taught.jsonl --sessions 8
//
// Measures `.waxMemory(memory)` with Apple's on-device model. `teach` tells the model each fact
// in its own session and records the reply. `answer` rebuilds a store from those turns and asks
// every question in a new session. Score with scripts/fm_recall_score.py. See README.md.

#if canImport(FoundationModels) && compiler(>=6.4)
guard #available(macOS 27.0, *) else {
    fatalError("wax-fm-bench needs macOS 27")
}
do {
    try await FMBench(arguments: Array(CommandLine.arguments.dropFirst())).run()
} catch {
    FileHandle.standardError.write(Data("wax-fm-bench: \(error)\n".utf8))
    exit(1)
}
#else
FileHandle.standardError.write(Data("wax-fm-bench needs macOS 27 and Xcode 27\n".utf8))
exit(1)
#endif
