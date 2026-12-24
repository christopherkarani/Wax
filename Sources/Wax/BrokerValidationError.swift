import Foundation

package enum BrokerValidationError: LocalizedError, Sendable, Equatable {
    case missing(String)
    case invalid(String)

    package var errorDescription: String? {
        switch self {
        case .missing(let key):
            return "Missing required argument '\(key)'."
        case .invalid(let message):
            return message
        }
    }
}
