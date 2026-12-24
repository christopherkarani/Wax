#if MCPServer
import Foundation
import MCP
import Wax
import WaxBroker

/// Local web viewer for durable memory, served by the HTTP transport.
///
/// `GET /viewer` returns one self-contained page. The page calls two JSON
/// endpoints that forward to the shared broker: `memory_list` to browse and
/// search, and `forget` to retire a memory (the same path agents use, so
/// locked memories stay protected).
///
/// The HTTP application applies its loopback Host/Origin policy to every
/// viewer path and its bearer-token policy to the API paths. The API also
/// requires a JSON body and a same-origin `Origin`, so another local site
/// cannot drive it from a browser.
struct MCPMemoryViewer: Sendable {
    typealias Perform = @Sendable (AgentBrokerRequest) async throws -> AgentBrokerResponse

    static let pagePath = "/viewer"
    static let listPath = "/viewer/api/memories"
    static let forgetPath = "/viewer/api/forget"

    static let listArgumentKeys: Set<String> = ["query", "project", "memory_type", "host", "limit", "offset"]
    static let forgetArgumentKeys: Set<String> = ["memory_id"]

    let perform: Perform

    init(perform: @escaping Perform) {
        self.perform = perform
    }

    init(brokerConfiguration: AgentBrokerConfiguration) {
        self.init { request in
            try await AgentBrokerClient.perform(request: request, configuration: brokerConfiguration)
        }
    }

    static func handles(path: String) -> Bool {
        path == pagePath || path == pagePath + "/" || path.hasPrefix(pagePath + "/")
    }

    /// The page itself carries no memory data, so it is served without the
    /// bearer token; the API calls it makes must send one when configured.
    static func requiresBearerToken(path: String) -> Bool {
        path != pagePath && path != pagePath + "/"
    }

    func handle(path: String, request: HTTPRequest) async -> HTTPResponse {
        let method = request.method.uppercased()
        switch path {
        case Self.pagePath, Self.pagePath + "/":
            guard method == "GET" || method == "HEAD" else {
                return Self.methodNotAllowed(allow: "GET, HEAD")
            }
            return .data(Data(MCPMemoryViewerPage.html.utf8), headers: Self.pageHeaders)
        case Self.listPath:
            return await forward(request, command: "memory_list", allowedKeys: Self.listArgumentKeys)
        case Self.forgetPath:
            return await forward(request, command: "forget", allowedKeys: Self.forgetArgumentKeys)
        default:
            return .error(statusCode: 404, .invalidRequest("Not Found"))
        }
    }

    private func forward(
        _ request: HTTPRequest,
        command: String,
        allowedKeys: Set<String>
    ) async -> HTTPResponse {
        guard request.method.uppercased() == "POST" else {
            return Self.methodNotAllowed(allow: "POST")
        }
        guard Self.isJSONContentType(request.value(forHeader: HTTPHeaderName.contentType)) else {
            return .error(statusCode: 415, .invalidRequest("Content-Type must be application/json"))
        }
        guard Self.isSameOrigin(
            originHeader: request.value(forHeader: HTTPHeaderName.origin),
            hostHeader: request.value(forHeader: HTTPHeaderName.host)
        ) else {
            return .error(statusCode: 403, .invalidRequest("Forbidden: cross-origin viewer request"))
        }
        let arguments: [String: AgentBrokerValue]
        do {
            arguments = try Self.decodeArguments(request.body, allowedKeys: allowedKeys)
        } catch {
            return .error(statusCode: 400, .invalidRequest("Body must be a JSON object"))
        }

        let response: AgentBrokerResponse
        do {
            response = try await perform(AgentBrokerRequest(command: command, arguments: arguments))
        } catch {
            return .error(
                statusCode: 502,
                .internalError("Wax broker unavailable: \(error.localizedDescription)")
            )
        }
        switch response.outcome {
        case .success(let payload):
            guard let data = try? JSONEncoder().encode(payload) else {
                return .error(statusCode: 500, .internalError("Could not encode broker response"))
            }
            return .data(data, headers: Self.jsonHeaders)
        case .failure(_, let message):
            return .error(statusCode: 400, .invalidRequest(message))
        }
    }

    /// Unknown keys are dropped rather than forwarded, so the page can only
    /// reach the arguments this viewer means to expose.
    static func decodeArguments(_ body: Data?, allowedKeys: Set<String>) throws -> [String: AgentBrokerValue] {
        guard let body, !body.isEmpty else { return [:] }
        let value = try JSONDecoder().decode(AgentBrokerValue.self, from: body)
        guard let object = value.objectValue else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "expected object"))
        }
        return object.filter { allowedKeys.contains($0.key) && $0.value != .null }
    }

    static func isJSONContentType(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let mediaType = raw.split(separator: ";", maxSplits: 1).first.map(String.init) ?? raw
        return mediaType.trimmingCharacters(in: .whitespaces).lowercased() == "application/json"
    }

    /// A browser always sends `Origin` on a POST. When present it must name
    /// the same authority the request was sent to; a missing `Origin` is a
    /// non-browser client (curl, scripts), which the loopback and token
    /// policies already cover.
    static func isSameOrigin(originHeader: String?, hostHeader: String?) -> Bool {
        guard let rawOrigin = originHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawOrigin.isEmpty
        else { return true }
        guard let host = hostHeader?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty,
              let origin = URL(string: rawOrigin),
              let scheme = origin.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let originHost = origin.host?.lowercased()
        else { return false }
        // Foundation may or may not keep the brackets of an IPv6 host.
        let bracketed = originHost.contains(":") && !originHost.hasPrefix("[") ? "[\(originHost)]" : originHost
        let authority = origin.port.map { "\(bracketed):\($0)" } ?? bracketed
        return authority == host
    }

    static func methodNotAllowed(allow: String) -> HTTPResponse {
        .error(
            statusCode: 405,
            .invalidRequest("Method Not Allowed"),
            headers: [HTTPHeaderName.allow: allow]
        )
    }

    static let jsonHeaders: [String: String] = [
        HTTPHeaderName.contentType: "application/json; charset=utf-8",
        HTTPHeaderName.cacheControl: "no-store",
        "X-Content-Type-Options": "nosniff",
    ]

    static let pageHeaders: [String: String] = [
        HTTPHeaderName.contentType: "text/html; charset=utf-8",
        HTTPHeaderName.cacheControl: "no-store",
        "X-Content-Type-Options": "nosniff",
        "X-Frame-Options": "DENY",
        "Referrer-Policy": "no-referrer",
        "Content-Security-Policy":
            "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
            + "connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'; "
            + "frame-ancestors 'none'",
    ]
}
#endif
