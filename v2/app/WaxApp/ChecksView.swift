import AppKit
import Checks
import SwiftUI

/// Runs the checks one after another, also while another part of the window is shown.
@MainActor @Observable
final class CheckRunner {
    enum State {
        case waiting
        case running(String)
        case done(Check.Report)
    }
    private(set) var states: [Check.ID: State] = [:]
    private(set) var isRunning = false

    private let helper = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
        .deletingLastPathComponent().appending(path: "wax-check")

    func run(_ checks: [Check]) {
        guard !isRunning else { return }
        isRunning = true
        for check in checks { states[check.id] = .waiting }
        Task {
            for check in checks {
                states[check.id] = .running("")
                let report = await check.run(helper: helper) { text in
                    Task { @MainActor in
                        if case .running = self.states[check.id] { self.states[check.id] = .running(text) }
                    }
                }
                states[check.id] = .done(report)
            }
            isRunning = false
        }
    }

    /// What was seen, to be passed on.
    var report: String {
        let system = ProcessInfo.processInfo
        var lines = ["Wax checks, macOS \(system.operatingSystemVersionString), \(system.activeProcessorCount) cores"]
        for check in Check.all + Check.long {
            guard case .done(let report) = states[check.id] else { continue }
            lines.append("\(report.passed ? "ok" : "FAILED"): \(check.title)")
            lines += report.lines.map { "  \($0.ok ? "" : "✗ ")\($0.text)" }
        }
        return lines.joined(separator: "\n")
    }
}

struct ChecksView: View {
    @Environment(Model.self) private var model

    var body: some View {
        let runner = model.checks
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text("Each check works in a store of its own. Your memories are not touched.").foregroundStyle(.secondary)
                ForEach(Check.all) { CheckView(check: $0) }
                Text("These take longer").font(.headline).padding(.top, 8)
                ForEach(Check.long) { CheckView(check: $0) }
            }
            .padding(16)
        }
        .navigationTitle("Checks")
        .toolbar {
            Group {
                Button("Copy Report", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(runner.report, forType: .string)
                }
                Button("Run All", systemImage: "play.fill") { runner.run(Check.all) }.disabled(runner.isRunning)
            }
            .labelStyle(.titleAndIcon)
        }
    }
}

struct CheckView: View {
    @Environment(Model.self) private var model
    let check: Check

    var body: some View {
        let state = model.checks.states[check.id]
        HStack(alignment: .top, spacing: 12) {
            symbol(state).frame(width: 20)
            VStack(alignment: .leading, spacing: 6) {
                Text(check.title).font(.headline)
                Text(check.about).foregroundStyle(.secondary)
                switch state {
                case .running(let text) where !text.isEmpty:
                    Text(text).font(.callout).monospacedDigit()
                case .done(let report):
                    ForEach(report.lines, id: \.self) { line in
                        Text(line.text).font(.callout).foregroundStyle(line.ok ? AnyShapeStyle(.primary) : AnyShapeStyle(.red))
                            .textSelection(.enabled)
                    }
                default:
                    EmptyView()
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Run") { model.checks.run([check]) }.disabled(model.checks.isRunning)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
    }

    @ViewBuilder private func symbol(_ state: CheckRunner.State?) -> some View {
        switch state {
        case nil:
            Image(systemName: "circle").foregroundStyle(.tertiary)
        case .waiting:
            Image(systemName: "clock").foregroundStyle(.secondary)
        case .running:
            ProgressView().controlSize(.small)
        case .done(let report):
            Image(systemName: report.passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(report.passed ? .green : .red)
        }
    }
}
