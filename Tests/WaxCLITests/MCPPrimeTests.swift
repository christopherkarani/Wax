import Foundation
import Dispatch
import Testing
@testable import Wax
@testable import WaxBroker
@testable import WaxCore
@testable import wax_cli

struct MCPPrimeTests {
    @Test func primeCommandParsesHostCwdAndFormatFlags() throws {
        let command = try WaxCLI.MCP.Prime.parse([
            "--host", "claude",
            "--cwd", "/tmp/wax-prime",
            "--format", "cursor",
            "--include-person",
        ])
        #expect(command.host == .claude)
        #expect(command.cwd == "/tmp/wax-prime")
        #expect(command.format == .cursor)
        #expect(command.includePerson)
        #expect(command.timeoutSeconds == MCPPrimeRunner.defaultTimeoutSeconds)
        // Session-start prime must survive a cold broker.
        #expect(MCPPrimeRunner.defaultTimeoutSeconds == 10)

        // The global person lane stays off unless the operator opts in.
        let minimal = try WaxCLI.MCP.Prime.parse([
            "--host", "claude",
            "--cwd", "/tmp/wax-prime",
        ])
        #expect(!minimal.includePerson)
    }

    @Test func primeBrokerDownExitsZeroWithSignaledFailureAndStderr() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-down-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let startedFlag = root.appendingPathComponent("started")
        let canary = root.appendingPathComponent("canary-broker")
        try """
        #!/bin/sh
        echo started > '\(startedFlag.path)'
        exit 1
        """.write(to: canary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canary.path)

        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: canary.path,
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )

        let started = Date()
        let outcome = MCPPrimeRunner.run(
            MCPPrimeRunner.Request(
                host: "claude",
                cwd: root.path,
                includePerson: true,
                format: .json,
                timeoutSeconds: 1.5,
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                // The wait for a starting broker has its own tests; here it
                // would only blur the no-start timing bound.
                brokerStartGraceSeconds: 0,
                configuration: configuration
            )
        )
        // Well under the 10s broker-start timeout: proves no broker was started,
        // with margin for loaded CI runners.
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(outcome.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: startedFlag.path) == false)
        #expect(FileManager.default.fileExists(atPath: configuration.socketPath) == false)

        let raw = try JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))
        let object = try #require(raw as? [String: Any])
        #expect(object["schema_version"] as? String == MCPPrimeAssembly.schemaVersion)
        #expect(object["ownership_level"] as? String == "B")
        #expect(object["share_prompt"] == nil)
        #expect(object["session_id"] == nil)
        #expect((object["person"] as? [Any])?.isEmpty == true)
        #expect((object["project_memories"] as? [Any])?.isEmpty == true)
        #expect(outcome.stdout.contains(MCPPrimeAssembly.trustHeader) == false)
        // Broker-down must be distinguishable from genuinely empty recall.
        #expect(object["probe_failed"] as? Bool == true)
        #expect((object["probe_error"] as? String)?.isEmpty == false)
        #expect(object["probe_reason"] as? String == "broker_down")
        // Host formats drop probe_error, so the same message travels on stderr.
        #expect(outcome.stderr == object["probe_error"] as? String)
        #expect(outcome.stderr.isEmpty == false)
    }

    @Test func fiveConcurrentPrimesWithBrokerDownSignalFailureAndStartNothing() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-concurrent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let startedFlag = root.appendingPathComponent("started")
        let canary = root.appendingPathComponent("canary-broker")
        try """
        #!/bin/sh
        echo started > '\(startedFlag.path)'
        exit 1
        """.write(to: canary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canary.path)

        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: canary.path,
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )

        let outcomes = LockBox<[MCPPrimeOutcome]>([])
        let started = Date()
        DispatchQueue.concurrentPerform(iterations: 5) { _ in
            let outcome = MCPPrimeRunner.run(
                MCPPrimeRunner.Request(
                    host: "cursor",
                    cwd: root.path,
                    includePerson: false,
                    format: .claude,
                    timeoutSeconds: 1.5,
                    storePath: configuration.storePath,
                    noEmbedder: true,
                    embedderChoice: "minilm",
                    // On a loaded runner the five primes can run one after
                    // another, so a per-prime wait would add up past the bound.
                    brokerStartGraceSeconds: 0,
                    configuration: configuration
                )
            )
            outcomes.mutate { $0.append(outcome) }
        }
        // Same bound rationale as the single-prime test: proves no broker start.
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(outcomes.value.count == 5)
        #expect(outcomes.value.allSatisfy { $0.exitCode == 0 && !$0.stderr.isEmpty })
        #expect(outcomes.value.allSatisfy { !$0.stdout.contains(MCPPrimeAssembly.trustHeader) })
        #expect(outcomes.value.allSatisfy { $0.stdout.contains(MCPPrimeAssembly.probeFailureLine) })
        #expect(outcomes.value.allSatisfy { $0.stdout.contains("(broker_down)") })
        #expect(FileManager.default.fileExists(atPath: startedFlag.path) == false)
    }

    @Test func primeHostFormatsBeginWithTrustHeaderWhenProbeReturnsHits() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        let project = root.lastPathComponent
        let payload = AgentBrokerResponse.success(
            payload: .object([
                "project_miss": .bool(false),
                "project": .string(project),
                "repo": .string(project),
                "results": .array([
                    .object([
                        "text": .string("Keep prime read-only."),
                        "memory_type": .string("lesson"),
                        "project": .string(project),
                        "score": .double(1.0),
                        "created_at_ms": .int(1),
                    ]),
                ]),
            ])
        )

        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/true",
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        let outcome = MCPPrimeRunner.run(
            MCPPrimeRunner.Request(
                host: "claude",
                cwd: root.path,
                includePerson: false,
                format: .claude,
                timeoutSeconds: 1.5,
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                configuration: configuration,
                probe: { request, _, _ in
                    #expect(request.command != "session_open")
                    if request.command == "recall" {
                        return payload
                    }
                    return AgentBrokerResponse.success(payload: .object(["found": .bool(false)]))
                }
            )
        )
        #expect(outcome.exitCode == 0)
        #expect(outcome.stderr.isEmpty)
        let raw = try JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))
        let object = try #require(raw as? [String: Any])
        let hook = try #require(object["hookSpecificOutput"] as? [String: Any])
        let context = try #require(hook["additionalContext"] as? String)
        #expect(context.hasPrefix(MCPPrimeAssembly.trustHeader))
        #expect(context.contains("Keep prime read-only."))
    }

    @Test func primePartialProbeFailureKeepsItemsAndFlagsFailure() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-partial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        struct ProbeBlast: Error {}
        let calls = LockBox(0)
        let personPayload = AgentBrokerResponse.success(
            payload: .object([
                "results": .array([
                    .object([
                        "text": .string("Prefers tabs."),
                        "memory_type": .string("user_preference"),
                        "score": .double(1.0),
                        "created_at_ms": .int(1),
                    ]),
                ]),
            ])
        )
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/true",
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        let outcome = MCPPrimeRunner.run(
            MCPPrimeRunner.Request(
                host: "claude",
                cwd: root.path,
                includePerson: true,
                format: .json,
                timeoutSeconds: 1.5,
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                configuration: configuration,
                probe: { request, _, _ in
                    if request.command == "recall", calls.value == 0 {
                        calls.value += 1
                        throw ProbeBlast()
                    }
                    if request.command == "recall" {
                        return personPayload
                    }
                    return AgentBrokerResponse.success(payload: .object(["found": .bool(false)]))
                }
            )
        )
        #expect(outcome.exitCode == 0)
        let raw = try JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))
        let object = try #require(raw as? [String: Any])
        #expect(object["probe_failed"] as? Bool == true)
        #expect((object["probe_error"] as? String)?.isEmpty == false)
        #expect(object["probe_reason"] as? String == "broker_down")
        #expect(outcome.stderr.isEmpty == false)
        #expect((object["person"] as? [Any])?.count == 1)
    }

    @Test func primeBrokerFailureOutcomeSurfacesMessage() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-failmsg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/true",
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        let outcome = MCPPrimeRunner.run(
            MCPPrimeRunner.Request(
                host: "claude",
                cwd: root.path,
                includePerson: true,
                format: .json,
                timeoutSeconds: 1.5,
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                configuration: configuration,
                probe: { _, _, _ in
                    AgentBrokerResponse.failure(message: "recall exploded")
                }
            )
        )
        #expect(outcome.exitCode == 0)
        let raw = try JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))
        let object = try #require(raw as? [String: Any])
        #expect(object["probe_failed"] as? Bool == true)
        #expect(object["probe_error"] as? String == "recall exploded")
        #expect(outcome.stderr == "recall exploded")
    }

    @Test func primeProjectRecallKeepsNotesEligibleWithoutQueryKeyword() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-types-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        let seen = LockBox<[AgentBrokerRequest]>([])
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/true",
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        _ = MCPPrimeRunner.run(
            MCPPrimeRunner.Request(
                host: "claude",
                cwd: root.path,
                includePerson: false,
                format: .json,
                timeoutSeconds: 1.5,
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                configuration: configuration,
                probe: { request, _, _ in
                    seen.mutate { $0.append(request) }
                    return AgentBrokerResponse.success(payload: .object(["results": .array([])]))
                }
            )
        )
        let recalls = seen.value.filter { $0.command == "recall" }
        let project = try #require(recalls.first)
        guard case .array(let types) = project.arguments["memory_types"] else {
            Issue.record("project recall must carry a memory_types filter")
            return
        }
        let names = types.compactMap { value -> String? in
            if case .string(let name) = value { name } else { nil }
        }
        #expect(names.contains("note"))
        guard case .string(let query) = project.arguments["query"] else {
            Issue.record("project recall must carry a query")
            return
        }
        // Notes stay eligible via the types filter, but the text query must
        // not bias broker-side scoring toward them.
        #expect(query.split(separator: " ").contains("notes") == false)
    }

    @Test func primeColdBrokerSucceedsAfterTimeoutRetry() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-cold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        let project = root.lastPathComponent
        let payload = AgentBrokerResponse.success(
            payload: .object([
                "project_miss": .bool(false),
                "project": .string(project),
                "repo": .string(project),
                "results": .array([
                    .object([
                        "text": .string("Cold broker answered on retry."),
                        "memory_type": .string("lesson"),
                        "project": .string(project),
                        "score": .double(1.0),
                        "created_at_ms": .int(1),
                    ]),
                ]),
            ])
        )
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/true",
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        let projectCalls = LockBox(0)
        let outcome = MCPPrimeRunner.run(
            MCPPrimeRunner.Request(
                host: "claude",
                cwd: root.path,
                includePerson: false,
                format: .json,
                timeoutSeconds: MCPPrimeRunner.defaultTimeoutSeconds,
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                configuration: configuration,
                probe: { request, _, _ in
                    if request.command == "recall" {
                        projectCalls.mutate { $0 += 1 }
                        if projectCalls.value == 1 {
                            throw ProbeTimeout()
                        }
                        return payload
                    }
                    return AgentBrokerResponse.success(payload: .object(["found": .bool(false)]))
                }
            )
        )
        #expect(outcome.exitCode == 0)
        #expect(outcome.stderr.isEmpty)
        // Exactly one retry: the cold broker is rescued, not hammered.
        #expect(projectCalls.value == 2)
        let raw = try JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))
        let object = try #require(raw as? [String: Any])
        #expect(object["probe_failed"] as? Bool == false)
        #expect(object["probe_error"] == nil)
        #expect(object["probe_reason"] == nil)
        #expect((object["project_memories"] as? [Any])?.count == 1)
        #expect(outcome.stdout.contains("Cold broker answered on retry."))
    }

    /// Hosts launch the MCP server, which starts the broker, alongside the
    /// session-start hook. A prime that finds no listener must wait for that
    /// broker to bind instead of reporting broker_down at once.
    @Test func primeWaitsForBrokerStartingAlongsideTheSession() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-starting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        let project = root.lastPathComponent
        let payload = AgentBrokerResponse.success(
            payload: .object([
                "project_miss": .bool(false),
                "project": .string(project),
                "repo": .string(project),
                "results": .array([
                    .object([
                        "text": .string("Broker bound while the session started."),
                        "memory_type": .string("lesson"),
                        "project": .string(project),
                        "score": .double(1.0),
                        "created_at_ms": .int(1),
                    ]),
                ]),
            ])
        )
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/false",
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("starting.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        // The broker binds on the fourth liveness check, a few polls in.
        let livenessChecks = LockBox(0)
        let listening = LockBox(false)
        let outcome = MCPPrimeRunner.run(
            MCPPrimeRunner.Request(
                host: "claude",
                cwd: root.path,
                includePerson: false,
                format: .json,
                timeoutSeconds: MCPPrimeRunner.defaultTimeoutSeconds,
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                configuration: configuration,
                probe: { request, _, _ in
                    guard listening.value else { return nil }
                    if request.command == "recall" {
                        return payload
                    }
                    return AgentBrokerResponse.success(payload: .object(["found": .bool(false)]))
                },
                isBrokerListening: { _ in
                    livenessChecks.mutate { $0 += 1 }
                    if livenessChecks.value >= 4 {
                        listening.value = true
                    }
                    return listening.value
                }
            )
        )
        #expect(outcome.exitCode == 0)
        #expect(outcome.stderr.isEmpty)
        let raw = try JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))
        let object = try #require(raw as? [String: Any])
        #expect(object["probe_failed"] as? Bool == false)
        #expect(object["probe_reason"] == nil)
        #expect(outcome.stdout.contains("Broker bound while the session started."))
    }

    /// A broker that never comes up costs the grace once, not once per lane,
    /// and still reports broker_down.
    @Test func primeWaitsForAMissingBrokerOnceWithinTheGrace() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-grace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/false",
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        let probeCalls = LockBox(0)
        let livenessChecks = LockBox(0)
        let started = Date()
        let outcome = MCPPrimeRunner.run(
            MCPPrimeRunner.Request(
                host: "claude",
                cwd: root.path,
                includePerson: true,
                format: .json,
                timeoutSeconds: MCPPrimeRunner.defaultTimeoutSeconds,
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                brokerStartGraceSeconds: 0.4,
                configuration: configuration,
                probe: { _, _, _ in
                    probeCalls.mutate { $0 += 1 }
                    return nil
                },
                isBrokerListening: { _ in
                    livenessChecks.mutate { $0 += 1 }
                    return false
                }
            )
        )
        #expect(Date().timeIntervalSince(started) >= 0.4)
        // One attempt per lane: project, person, handoff.
        #expect(probeCalls.value == 3)
        // Three attempt classifications plus one wait polling every 50ms for
        // 0.4s. Polls only sleep longer on a loaded host, never shorter, so a
        // wait per lane is the only way past this bound.
        #expect(livenessChecks.value <= 13)
        let raw = try JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))
        let object = try #require(raw as? [String: Any])
        #expect(object["probe_failed"] as? Bool == true)
        #expect(object["probe_reason"] as? String == "broker_down")
    }

    /// Hosts kill a hook at the installed timeout; a prime still probing then
    /// injects nothing. The hook budget, with the broker-start wait inside it,
    /// must end first.
    @Test func hookPrimeBudgetEndsBeforeTheHostKillsTheHook() {
        #expect(MCPPrimeRunner.defaultBrokerStartGraceSeconds < MCPPrimeRunner.defaultTimeoutSeconds)
        #expect(MCPPrimeRunner.defaultTimeoutSeconds < TimeInterval(HostHookInstallPolicy.primeTimeoutSeconds))
    }

    @Test func primeTimeoutReportsReasonClass() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/true",
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        func run(format: MCPPrimeAssembly.Format, calls: LockBox<Int>) -> MCPPrimeOutcome {
            MCPPrimeRunner.run(
                MCPPrimeRunner.Request(
                    host: "claude",
                    cwd: root.path,
                    includePerson: false,
                    format: format,
                    timeoutSeconds: MCPPrimeRunner.defaultTimeoutSeconds,
                    storePath: configuration.storePath,
                    noEmbedder: true,
                    embedderChoice: "minilm",
                    configuration: configuration,
                    probe: { _, _, _ in
                        calls.mutate { $0 += 1 }
                        throw ProbeTimeout()
                    }
                )
            )
        }

        let jsonOutcome = run(format: .json, calls: LockBox(0))
        #expect(jsonOutcome.exitCode == 0)
        let raw = try JSONSerialization.jsonObject(with: Data(jsonOutcome.stdout.utf8))
        let object = try #require(raw as? [String: Any])
        #expect(object["probe_failed"] as? Bool == true)
        #expect(object["probe_reason"] as? String == "timeout")
        #expect((object["probe_error"] as? String)?.contains("Timed out") == true)
        #expect(jsonOutcome.stderr == object["probe_error"] as? String)

        let hostCalls = LockBox(0)
        let hostOutcome = run(format: .claude, calls: hostCalls)
        let hostRaw = try JSONSerialization.jsonObject(with: Data(hostOutcome.stdout.utf8))
        let hostObject = try #require(hostRaw as? [String: Any])
        let hook = try #require(hostObject["hookSpecificOutput"] as? [String: Any])
        let context = try #require(hook["additionalContext"] as? String)
        #expect(context == MCPPrimeAssembly.failureLine(reason: .timeout))
        #expect(context.hasPrefix(MCPPrimeAssembly.probeFailureLine))
        #expect(context.hasSuffix("(timeout)"))
        // Project + handoff lanes, each attempted once and retried once.
        #expect(hostCalls.value == 4)
    }

    @Test func primePersonSurvivesProjectMissWhenProbeOk() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-person-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        let personPayload = AgentBrokerResponse.success(
            payload: .object([
                "results": .array([
                    .object([
                        "text": .string("Prefers tabs."),
                        "memory_type": .string("user_preference"),
                        "score": .double(1.0),
                        "created_at_ms": .int(1),
                    ]),
                ]),
            ])
        )
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/true",
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        let commands = LockBox<[String]>([])
        let outcome = MCPPrimeRunner.run(
            MCPPrimeRunner.Request(
                host: "claude",
                cwd: root.path,
                includePerson: true,
                format: .json,
                timeoutSeconds: MCPPrimeRunner.defaultTimeoutSeconds,
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                configuration: configuration,
                probe: { request, _, _ in
                    commands.mutate { $0.append(request.command) }
                    if request.command == "recall",
                       request.arguments["scope"]?.stringValue == "project" {
                        return AgentBrokerResponse.success(
                            payload: .object([
                                "project_miss": .bool(true),
                                "results": .array([]),
                            ])
                        )
                    }
                    if request.command == "recall" {
                        return personPayload
                    }
                    return AgentBrokerResponse.success(payload: .object(["found": .bool(false)]))
                }
            )
        )
        #expect(outcome.exitCode == 0)
        #expect(outcome.stderr.isEmpty)
        let raw = try JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))
        let object = try #require(raw as? [String: Any])
        #expect(object["project_miss"] as? Bool == true)
        #expect(object["probe_failed"] as? Bool == false)
        #expect(object["probe_error"] == nil)
        #expect((object["person"] as? [Any])?.count == 1)
        #expect((object["project_memories"] as? [Any])?.isEmpty == true)
        // A project miss skips handoff, never the opted-in person lane.
        #expect(commands.value.contains("handoff_latest") == false)
        #expect(commands.value.filter { $0 == "recall" }.count == 2)
    }

    @Test func primeLiveBrokerProbeDoesNotStartASecondWriter() async throws {
        let binary = try #require(waxCLIBinary())
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prime-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        let token = UUID().uuidString.prefix(8)
        let store = root.appendingPathComponent("store.wax")
        let sessions = root.appendingPathComponent("sessions", isDirectory: true)
        let socket = URL(fileURLWithPath: "/tmp/wxp-\(token).sock")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: socket) }

        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: binary.path,
            storePath: store.path,
            sessionRootPath: sessions.path,
            socketPath: socket.path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        let started = try await AgentBrokerClient.ensureAvailable(configuration: configuration)
        #expect(started)
        // The shutdown polls with Thread.sleep, so it runs on a private queue, not in a
        // `defer` on this cooperative thread.
        let shutDown: @Sendable () async -> Void = {
            _ = try? await BlockingWork.run {
                try AgentBrokerClient.shutdownOwnedBrokerIfReachable(configuration: configuration)
            }
        }
        do {
            let remembered = try await AgentBrokerClient.probeOffPool(
                request: AgentBrokerRequest(
                    command: "remember",
                    arguments: [
                        "content": .string("Prime must reuse the long-lived broker socket."),
                        "memory_type": .string("lesson"),
                        "project": .string(root.lastPathComponent),
                        "cwd": .string(root.path),
                    ]
                ),
                configuration: configuration,
                timeoutSeconds: 8
            )
            let rememberedOK = try #require(remembered)
            #expect(rememberedOK.ok)

            // A fresh broker parses the cl100k tokenizer in the background, and its first
            // recall waits for that parse: most of a second of CPU in a debug build, and
            // more than the prime's 1.5 s on a loaded runner. Warm it here so the prime
            // below measures socket reuse, not the cold parse.
            let warmed = try await AgentBrokerClient.probeOffPool(
                request: AgentBrokerRequest(
                    command: "recall",
                    arguments: [
                        "query": .string("long-lived broker socket"),
                        "scope": .string("project"),
                        "project": .string(root.lastPathComponent),
                        "cwd": .string(root.path),
                    ]
                ),
                configuration: configuration,
                timeoutSeconds: 8
            )
            #expect(try #require(warmed).ok)

            let primeRequest = MCPPrimeRunner.Request(
                host: "claude",
                cwd: root.path,
                includePerson: false,
                format: .json,
                timeoutSeconds: 1.5,
                storePath: store.path,
                noEmbedder: true,
                embedderChoice: "minilm",
                configuration: configuration
            )
            // The prime waits on the broker socket; keep that wait off the cooperative pool.
            let outcome = await BlockingWork.run { MCPPrimeRunner.run(primeRequest) }
            #expect(outcome.exitCode == 0)
            #expect(outcome.stderr.isEmpty)
            #expect(outcome.stdout.contains("Prime must reuse the long-lived broker socket."))

            let reused = try await AgentBrokerClient.ensureAvailable(configuration: configuration)
            #expect(reused == false)
            #expect(FileManager.default.fileExists(atPath: socket.path))
        } catch {
            await shutDown()
            throw error
        }
        await shutDown()
    }
}

/// Injected-probe stand-in for a cold broker's first-attempt timeout.
private struct ProbeTimeout: Error, CustomStringConvertible {
    var description: String { "Timed out waiting for broker response" }
}

private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { storage = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); defer { lock.unlock() }; storage = newValue }
    }
    /// Atomic read-modify-write; the get/set pair of `value` is not atomic.
    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&storage)
    }
}

private func waxCLIBinary() -> URL? {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let candidates = [
        repoRoot.appendingPathComponent(".build/debug/wax-cli"),
        repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/wax-cli"),
        repoRoot.appendingPathComponent(".build/x86_64-apple-macosx/debug/wax-cli"),
        repoRoot.appendingPathComponent(".build/aarch64-unknown-linux-gnu/debug/wax-cli"),
        repoRoot.appendingPathComponent(".build/x86_64-unknown-linux-gnu/debug/wax-cli"),
    ]
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
}
