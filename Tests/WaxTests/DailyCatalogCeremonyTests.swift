import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

/// W3-b: daily remember/recall tool summaries must not teach `session_open`.
/// Absence checks throw — Swift Testing 0.99 can pass `#expect(contains == false)`.
@Suite
struct DailyCatalogCeremonyTests {
    @Test(arguments: BrokerCommandCatalog.Profile.daily.toolNames)
    func dailyToolSummaryOmitsSessionOpen(_ name: String) throws {
        let entry = try #require(BrokerCommandCatalog.entry(for: name))
        if entry.summary.contains("session_open") {
            throw CeremonyCatalogError.summaryMentionsSessionOpen(name: name, summary: entry.summary)
        }
        for argument in entry.arguments {
            if let description = argument.description, description.contains("session_open") {
                throw CeremonyCatalogError.argumentMentionsSessionOpen(
                    name: name,
                    argument: argument.name,
                    description: description
                )
            }
        }
    }

    @Test
    func rememberAndRecallSummariesStayUsableWithoutSessionOpen() throws {
        let remember = try #require(BrokerCommandCatalog.entry(for: "remember"))
        #expect(remember.summary.contains("memory_type"))
        let scope = try #require(remember.arguments.first { $0.name == "scope" }?.description)
        #expect(scope.contains("inherited from the connection session"))

        let recall = try #require(BrokerCommandCatalog.entry(for: "recall"))
        #expect(recall.summary.contains("Preferred read path"))
        #expect(recall.summary.contains("scope=global"))
        let mode = try #require(recall.arguments.first { $0.name == "mode" }?.description)
        #expect(mode.contains("Omit it unless you need one"))
    }

    /// Every connected agent carries these schemas in every conversation. If this fails, make
    /// the text shorter or mark the argument `advanced` before raising the limit.
    @Test
    func dailyToolListingStaysSmall() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let bytes = try BrokerCommandCatalog.toolRows(profile: .daily, structuredMemoryEnabled: true)
            .map { row in
                let schema = BrokerCommandCatalog.schema(for: row.entry, listedIn: .daily)
                return try encoder.encode(schema).count + row.name.utf8.count + row.summary.utf8.count
            }
            .reduce(0, +)
        #expect(bytes < 5_000, "daily tools take \(bytes) bytes")
    }

    /// The daily listing leaves arguments out, so it must not tell hosts to refuse them, and
    /// the broker must still take them.
    @Test(arguments: BrokerCommandCatalog.Profile.daily.toolNames)
    func argumentsLeftOutOfTheDailyListingStillWork(_ name: String) throws {
        let entry = try #require(BrokerCommandCatalog.entry(for: name))
        let listed = try #require(BrokerCommandCatalog.schema(for: entry, listedIn: .daily).objectValue)
        let properties = try #require(listed["properties"]?.objectValue)
        #expect(listed["additionalProperties"] == nil)
        #expect(Set(entry.requiredArgumentNames).isSubset(of: properties.keys))
        #expect(properties["session_id"] == nil)

        #expect(BrokerCommandCatalog.schema(for: entry, listedIn: .full) == BrokerCommandCatalog.schema(for: entry))
        try BrokerCommandCatalog.validateArgumentSurface(
            command: name, providedKeys: entry.acceptedArgumentKeys
        )
    }
}

private enum CeremonyCatalogError: Error, CustomStringConvertible {
    case summaryMentionsSessionOpen(name: String, summary: String)
    case argumentMentionsSessionOpen(name: String, argument: String, description: String)

    var description: String {
        switch self {
        case .summaryMentionsSessionOpen(let name, let summary):
            return "\(name) summary still mentions session_open: \(summary)"
        case .argumentMentionsSessionOpen(let name, let argument, let description):
            return "\(name).\(argument) still mentions session_open: \(description)"
        }
    }
}
