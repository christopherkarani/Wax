import Foundation
import Wax

extension BrokerCommandCatalog {
    // MARK: - Schema derivation (target-neutral trees)

    /// The schema of every argument `entry` accepts.
    package static func schema(for entry: Entry) -> AgentBrokerValue {
        schema(for: entry, includingAdvanced: true)
    }

    /// The schema `profile` publishes in `tools/list`. The daily one lists only everyday
    /// arguments. It stays open to others (no `additionalProperties: false`), because hosts
    /// may check a call against it and the unlisted arguments still work; the server itself
    /// refuses unknown ones.
    package static func schema(for entry: Entry, listedIn profile: Profile) -> AgentBrokerValue {
        schema(for: entry, includingAdvanced: profile != .daily)
    }

    private static func schema(for entry: Entry, includingAdvanced: Bool) -> AgentBrokerValue {
        var properties: [String: AgentBrokerValue] = [:]
        for argument in entry.arguments where includingAdvanced || !argument.advanced {
            properties[argument.name] = schemaFragment(for: argument)
        }
        if includingAdvanced, entry.exposure == .publicCommand {
            properties["verbosity"] = responseVerbosity
        }
        var schema: [String: AgentBrokerValue] = [
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(entry.requiredArgumentNames.map(AgentBrokerValue.string)),
        ]
        if includingAdvanced { schema["additionalProperties"] = .bool(false) }
        return .object(schema)
    }

    /// Shared filters fragment, exposed for the schema contract tests.
    package static func schemaFragment(for argument: Argument) -> AgentBrokerValue {
        let description = argument.description.map(AgentBrokerValue.string)
        func withDescription(_ pairs: [(String, AgentBrokerValue)]) -> AgentBrokerValue {
            var dict = Dictionary(uniqueKeysWithValues: pairs)
            if let description {
                dict["description"] = description
            }
            return .object(dict)
        }
        func boundedInt() -> [(String, AgentBrokerValue)] {
            var pairs: [(String, AgentBrokerValue)] = [("type", .string("integer"))]
            if let minimumInt = argument.minimumInt {
                pairs.append(("minimum", .int(Int64(minimumInt))))
            }
            if let maximumInt = argument.maximumInt {
                pairs.append(("maximum", .int(Int64(maximumInt))))
            }
            return pairs
        }
        func boundedNumber() -> [(String, AgentBrokerValue)] {
            var pairs: [(String, AgentBrokerValue)] = [("type", .string("number"))]
            if let minimumDouble = argument.minimumDouble {
                pairs.append(("minimum", .double(minimumDouble)))
            }
            if let maximumDouble = argument.maximumDouble {
                pairs.append(("maximum", .double(maximumDouble)))
            }
            return pairs
        }
        switch argument.kind {
        case .string:
            var pairs: [(String, AgentBrokerValue)] = [("type", .string("string"))]
            if !argument.enumValues.isEmpty {
                pairs.append(("enum", .array(argument.enumValues.map(AgentBrokerValue.string))))
            }
            if let maxLength = argument.maxLength {
                pairs.append(("maxLength", .int(Int64(maxLength))))
            }
            return withDescription(pairs)
        case .integer:
            return withDescription(boundedInt())
        case .number:
            return withDescription(boundedNumber())
        case .boolean:
            return withDescription([("type", .string("boolean"))])
        case .stringArray:
            var items: [(String, AgentBrokerValue)] = [("type", .string("string"))]
            if !argument.enumValues.isEmpty {
                items.append(("enum", .array(argument.enumValues.map(AgentBrokerValue.string))))
            }
            var pairs: [(String, AgentBrokerValue)] = [
                ("type", .string("array")),
                ("items", .object(Dictionary(uniqueKeysWithValues: items))),
            ]
            if let maxItems = argument.maxItems {
                pairs.append(("maxItems", .int(Int64(maxItems))))
            }
            return withDescription(pairs)
        case .integerArray:
            return withDescription([
                ("type", .string("array")),
                ("items", .object(Dictionary(uniqueKeysWithValues: boundedInt()))),
            ])
        case .metadataMap:
            return withDescription([
                ("type", .string("object")),
                ("additionalProperties", scalarMetadataValue),
            ])
        case .filters:
            return searchFilters
        case .factValue:
            return withDescription([("oneOf", factObjectValue)])
        case .freeform:
            // Description-only shape, matching today's knowledge_capture object.
            return withDescription([])
        case .evidenceArray:
            return withDescription([
                ("type", .string("array")),
                ("items", evidenceItem),
            ])
        }
    }

    private static let scalarMetadataValue: AgentBrokerValue = .object([
        "oneOf": .array([
            .object(["type": .string("string")]),
            .object(["type": .string("number")]),
            .object(["type": .string("boolean")]),
        ]),
    ])

    package static let responseVerbosity: AgentBrokerValue = .object([
        "type": .string("string"),
        "description": .string("compact (default), or verbose to add diagnostics and store paths."),
        "enum": .array([.string("compact"), .string("verbose")]),
    ])

    private static let searchFilters: AgentBrokerValue = .object([
        "type": .string("object"),
        "properties": .object([
            "metadata": .object([
                "type": .string("object"),
                "description": .string("Exact metadata entry matches as a flat object, or wrapped as {\"exact\": {...}}. Scalar values are coerced to strings."),
                "oneOf": .array([
                    .object([
                        "type": .string("object"),
                        "additionalProperties": scalarMetadataValue,
                        "not": .object(["required": .array([.string("exact")])]),
                    ]),
                    .object([
                        "type": .string("object"),
                        "properties": .object([
                            "exact": .object([
                                "type": .string("object"),
                                "additionalProperties": scalarMetadataValue,
                            ]),
                        ]),
                        "required": .array([.string("exact")]),
                        "additionalProperties": .bool(false),
                    ]),
                ]),
            ]),
            "labels": .object([
                "type": .string("array"),
                "description": .string("Frame labels that must all be present."),
                "items": .object(["type": .string("string")]),
            ]),
            "time_after_ms": .object([
                "type": .string("integer"),
                "description": .string("Optional inclusive lower bound timestamp (ms since epoch)."),
            ]),
            "time_before_ms": .object([
                "type": .string("integer"),
                "description": .string("Optional exclusive upper bound timestamp (ms since epoch)."),
            ]),
            "include_deleted": .object([
                "type": .string("boolean"),
                "description": .string("Whether deleted frames can be included. Default: false."),
            ]),
            "include_superseded": .object([
                "type": .string("boolean"),
                "description": .string("Whether frames superseded by newer frames can be included. Default: false."),
            ]),
            "include_surrogates": .object([
                "type": .string("boolean"),
                "description": .string("Whether surrogate frames can be included. Default: false."),
            ]),
            "frame_ids": .object([
                "type": .string("array"),
                "description": .string("Optional allow-list of frame IDs to search."),
                "items": .object([
                    "type": .string("integer"),
                    "minimum": .int(0),
                ]),
            ]),
        ]),
        "required": .array([]),
        "additionalProperties": .bool(false),
    ])

    private static let factObjectValue: AgentBrokerValue = .array([
        .object(["type": .string("string")]),
        .object(["type": .string("number")]),
        .object(["type": .string("boolean")]),
        .object([
            "type": .string("object"),
            "properties": .object(["entity": .object(["type": .string("string")])]),
            "required": .array([.string("entity")]),
            "additionalProperties": .bool(false),
        ]),
        .object([
            "type": .string("object"),
            "properties": .object(["time_ms": .object(["type": .string("integer")])]),
            "required": .array([.string("time_ms")]),
            "additionalProperties": .bool(false),
        ]),
        .object([
            "type": .string("object"),
            "properties": .object(["data_base64": .object(["type": .string("string")])]),
            "required": .array([.string("data_base64")]),
            "additionalProperties": .bool(false),
        ]),
        .object([
            "type": .string("object"),
            "properties": .object([
                "type": .object(["type": .string("string"), "enum": .array([.string("entity")])]),
                "value": .object(["type": .string("string")]),
            ]),
            "required": .array([.string("type"), .string("value")]),
            "additionalProperties": .bool(false),
        ]),
        .object([
            "type": .string("object"),
            "properties": .object([
                "type": .object(["type": .string("string"), "enum": .array([.string("time_ms")])]),
                "value": .object(["type": .string("integer")]),
            ]),
            "required": .array([.string("type"), .string("value")]),
            "additionalProperties": .bool(false),
        ]),
        .object([
            "type": .string("object"),
            "properties": .object([
                "type": .object(["type": .string("string"), "enum": .array([.string("data_base64")])]),
                "value": .object(["type": .string("string")]),
            ]),
            "required": .array([.string("type"), .string("value")]),
            "additionalProperties": .bool(false),
        ]),
    ])

    private static let evidenceItem: AgentBrokerValue = .object([
        "type": .string("object"),
        "properties": .object([
            "source_frame_id": .object(["type": .string("integer"), "minimum": .int(0)]),
            "chunk_index": .object(["type": .string("integer"), "minimum": .int(0)]),
            "span_start_utf8": .object(["type": .string("integer"), "minimum": .int(0)]),
            "span_end_utf8": .object(["type": .string("integer"), "minimum": .int(1)]),
            "extractor_id": .object(["type": .string("string")]),
            "extractor_version": .object(["type": .string("string")]),
            "confidence": .object([
                "type": .string("number"), "minimum": .double(0.0), "maximum": .double(1.0),
            ]),
            "asserted_at_ms": .object(["type": .string("integer")]),
        ]),
        "required": .array([
            .string("source_frame_id"), .string("extractor_id"),
            .string("extractor_version"), .string("asserted_at_ms"),
        ]),
        "additionalProperties": .bool(false),
    ])
}
