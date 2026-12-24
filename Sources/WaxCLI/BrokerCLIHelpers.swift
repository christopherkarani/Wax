import Foundation
import Wax
import WaxBroker

func brokerPayloadObject(_ response: AgentBrokerResponse) throws -> [String: AgentBrokerValue] {
    guard let payload = response.payload, let object = payload.objectValue else {
        throw CLIError("Broker returned an unexpected payload")
    }
    return object
}

/// The `memory_id` the broker gives each of `frameIds`, for commands that open the store
/// themselves. A chunk of a long memory gets the ID of the whole memory.
func brokerMemoryIDs(ofFrames frameIds: [UInt64], in memory: MemoryOrchestrator) async -> [UInt64: String] {
    await memory.rootFrames(ofFrames: frameIds).mapValues { BrokerMemoryID.durable(frameID: $0.id).wire }
}

/// The memory ID of a hit. Recall and search results call it `id`.
func brokerMemoryID(_ hit: [String: AgentBrokerValue]) -> String {
    brokerString(hit, "memory_id") ?? brokerString(hit, "id") ?? ""
}

func brokerString(_ object: [String: AgentBrokerValue], _ key: String) -> String? {
    object[key]?.stringValue
}

func brokerInt(_ object: [String: AgentBrokerValue], _ key: String) -> Int? {
    object[key]?.intValue.map(Int.init)
}

func brokerInt64(_ object: [String: AgentBrokerValue], _ key: String) -> Int64? {
    object[key]?.intValue
}

func brokerBool(_ object: [String: AgentBrokerValue], _ key: String) -> Bool? {
    object[key]?.boolValue
}

func brokerArray(_ object: [String: AgentBrokerValue], _ key: String) -> [AgentBrokerValue] {
    object[key]?.arrayValue ?? []
}

extension AgentBrokerValue {
    func toJSONObject() -> Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let value):
            return value
        case .int(let value):
            return value
        case .double(let value):
            return value
        case .string(let value):
            return value
        case .array(let values):
            return values.map { $0.toJSONObject() }
        case .object(let values):
            return values.mapValues { $0.toJSONObject() }
        }
    }
}

extension Dictionary where Key == String, Value == AgentBrokerValue {
    func toJSONObject() -> [String: Any] {
        mapValues { $0.toJSONObject() }
    }
}
