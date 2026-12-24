import Foundation
import Testing
import Wax
@testable import wax_cli

@Suite("RecallCommand")
struct RecallCommandTests {
    /// Without `cwd` the broker cannot resolve a project, so project-scoped recall kept
    /// only memories stamped with no project and returned nothing on a store written
    /// through MCP.
    @Test func brokerArgumentsAlwaysCarryTheCallersDirectory() {
        let arguments = RecallCommand.brokerArguments(
            query: "deploy day",
            limit: 5,
            scope: nil,
            project: nil,
            repo: nil,
            cwd: "/Users/someone/CodingProjects/Wax"
        )
        #expect(arguments["query"] == .string("deploy day"))
        #expect(arguments["limit"] == .int(5))
        #expect(arguments["cwd"] == .string("/Users/someone/CodingProjects/Wax"))
        #expect(arguments["verbosity"] == .string("verbose"))
        #expect(arguments["scope"] == nil)
        #expect(arguments["project"] == nil)
        #expect(arguments["repo"] == nil)
    }

    @Test func brokerArgumentsPassScopeProjectAndRepo() {
        let arguments = RecallCommand.brokerArguments(
            query: "deploy day",
            limit: 3,
            scope: " GLOBAL ",
            project: "Wax",
            repo: "wax",
            cwd: "/tmp"
        )
        #expect(arguments["scope"] == .string("global"))
        #expect(arguments["project"] == .string("Wax"))
        #expect(arguments["repo"] == .string("wax"))
    }

    @Test func blankScopeProjectAndRepoAreLeftOut() {
        let arguments = RecallCommand.brokerArguments(
            query: "q",
            limit: 1,
            scope: "  ",
            project: "",
            repo: " ",
            cwd: "/tmp"
        )
        #expect(arguments["scope"] == nil)
        #expect(arguments["project"] == nil)
        #expect(arguments["repo"] == nil)
    }

    @Test func parsesScopeProjectRepoAndCwdOptions() throws {
        let command = try RecallCommand.parse([
            "deploy day",
            "--scope", "global",
            "--project", "Wax",
            "--repo", "wax",
            "--cwd", "/tmp/somewhere",
        ])
        #expect(command.scope == "global")
        #expect(command.project == "Wax")
        #expect(command.repo == "wax")
        #expect(command.cwd == "/tmp/somewhere")
    }
}
