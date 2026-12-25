import ArgumentParser
import Foundation
import Wax
import WaxBroker

/// Shares chosen memories with other apps. These are the person's choices, so agents have no
/// tool for them.
struct SharedFolderCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "shared-folder",
        abstract: "Share chosen memories with other apps through a folder (off by default)",
        discussion: """
        Every app writes one file of its own to the folder and reads the others'. What other apps
        share shows up in recall as their claims. Anyone who can read the folder can read what is shared.
        """,
        subcommands: [
            Status.self, On.self, Off.self, Share.self, Unshare.self, Ignore.self, Unignore.self, Forget.self,
        ],
        defaultSubcommand: Status.self
    )

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show what is shared, and what other apps share")
        @OptionGroup var store: VectorStoreOptions

        func runAsync() async throws { try await SharedFolderCommand.run("status", store: store) }
    }

    struct On: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Join a folder. Shares nothing yet")
        @OptionGroup var store: VectorStoreOptions
        @Argument(help: "The folder the other apps use, for example in iCloud Drive.")
        var folder: String
        @Option(name: .customLong("name"), help: "What other apps show as the source of these memories.")
        var name = "Claude Code"

        func runAsync() async throws {
            let path = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL.path
            try await SharedFolderCommand.run("on", ["folder": .string(path), "name": .string(name)], store: store)
        }
    }

    struct Off: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Take everything shared from here out of the folder, and stop reading it"
        )
        @OptionGroup var store: VectorStoreOptions

        func runAsync() async throws { try await SharedFolderCommand.run("off", store: store) }
    }

    struct Share: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Let the other apps read one memory")
        @OptionGroup var store: VectorStoreOptions
        @Argument(help: "Durable memory ID from recall, such as durable:42.")
        var memoryID: String

        func runAsync() async throws {
            try await SharedFolderCommand.run("share", ["memory_id": .string(memoryID)], store: store)
        }
    }

    struct Unshare: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Take one memory out of the folder, and keep it here"
        )
        @OptionGroup var store: VectorStoreOptions
        @Argument(help: "Durable memory ID, such as durable:42.")
        var memoryID: String

        func runAsync() async throws {
            try await SharedFolderCommand.run("unshare", ["memory_id": .string(memoryID)], store: store)
        }
    }

    struct Ignore: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Leave out what one app shares")
        @OptionGroup var store: VectorStoreOptions
        @Argument(help: "The app's name, or its file in the folder.")
        var app: String

        func runAsync() async throws { try await SharedFolderCommand.run("ignore", ["app": .string(app)], store: store) }
    }

    struct Unignore: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Take in what an ignored app shares again")
        @OptionGroup var store: VectorStoreOptions
        @Argument(help: "The app's name, or its file in the folder.")
        var app: String

        func runAsync() async throws { try await SharedFolderCommand.run("unignore", ["app": .string(app)], store: store) }
    }

    struct Forget: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Forget a memory here, or one that another app shared, in every app"
        )
        @OptionGroup var store: VectorStoreOptions
        @Argument(help: "Memory ID, such as durable:42 or shared:<uuid>.")
        var memoryID: String

        func runAsync() async throws {
            try await SharedFolderCommand.send("forget", ["memory_id": .string(memoryID)], store: store)
        }
    }

    private static func run(
        _ action: String,
        _ arguments: [String: AgentBrokerValue] = [:],
        store: VectorStoreOptions
    ) async throws {
        try await send("shared_folder", arguments.merging(["action": .string(action)]) { $1 }, store: store)
    }

    private static func send(
        _ command: String,
        _ arguments: [String: AgentBrokerValue],
        store: VectorStoreOptions
    ) async throws {
        guard !store.directStore else {
            throw CLIError("--direct-store is not supported for shared-folder")
        }
        let response = try await AgentBrokerCLI.perform(
            command: command,
            arguments: arguments,
            storePath: store.storePath,
            embedderChoice: store.embedder.rawValue,
            noEmbedder: store.noEmbedder,
            requireVector: store.requireVector,
            embedderTuning: store.embedderTuning
        )
        let payload = try brokerPayloadObject(response)
        switch store.format {
        case .json:
            printJSON(payload.toJSONObject())
        case .text:
            print(brokerString(payload, "display_text") ?? "OK")
        }
    }
}
