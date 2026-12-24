#if MCPServer
import Foundation
import MCP
import NIOEmbedded
import NIOHTTP1
import Testing
@testable import Wax
import WaxCore
@testable import wax_mcp

@Test
func httpRequestBodyLimitRejectsContentLengthAndStreamingOverflow() {
    #expect(HTTPRequestBodyLimit.exceedsLimit(
        currentBytes: 0,
        incomingBytes: 0,
        contentLength: 1_049,
        maxBytes: 1_048
    ))
    #expect(HTTPRequestBodyLimit.exceedsLimit(
        currentBytes: 1_000,
        incomingBytes: 49,
        contentLength: nil,
        maxBytes: 1_048
    ))
    #expect(!HTTPRequestBodyLimit.exceedsLimit(
        currentBytes: 1_000,
        incomingBytes: 48,
        contentLength: nil,
        maxBytes: 1_048
    ))
}

@Test
func httpHandlerRejectsOversizedContentLengthBeforeReadingBody() async throws {
    let app = MCPHTTPApplication(
        configuration: .init(maxRequestBodyBytes: 10),
        serverFactory: { _, _ in
            Issue.record("oversized request should not reach MCP server creation")
            throw MCP.MCPError.invalidRequest("unexpected server creation")
        }
    )
    let channel = EmbeddedChannel(handler: HTTPHandler(app: app))
    var headers = HTTPHeaders()
    headers.add(name: "content-length", value: "11")
    let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "/mcp", headers: headers)

    try channel.writeInbound(HTTPServerRequestPart.head(head))
    try expectImmediatePayloadTooLargeResponse(on: channel)
    let trailingResponsePart = try channel.readOutbound(as: HTTPServerResponsePart.self)
    #expect(trailingResponsePart == nil)
    _ = try channel.finish()
}

@Test
func httpHandlerReturns404AfterRequestEndForUnknownPath() async throws {
    let app = MCPHTTPApplication(
        configuration: .init(maxRequestBodyBytes: 1_048),
        serverFactory: { _, _ in
            Issue.record("unknown path should not reach MCP server creation")
            throw MCP.MCPError.invalidRequest("unexpected server creation")
        }
    )
    let channel = await NIOAsyncTestingChannel(handler: HTTPHandler(app: app))
    let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "/not-mcp")

    try await channel.writeInbound(HTTPServerRequestPart.head(head))
    try await channel.writeInbound(HTTPServerRequestPart.end(nil))

    let responseHeadPart = try await channel.waitForOutboundWrite(as: HTTPServerResponsePart.self)
    guard case .head(let response) = responseHeadPart else {
        Issue.record("expected response head, got \(responseHeadPart)")
        return
    }
    #expect(response.status == HTTPResponseStatus(statusCode: 404))
    _ = try await channel.finish()
}

@Test
func httpHandlerRejectsStreamingOverflowBeforeRequestEnd() async throws {
    let app = MCPHTTPApplication(
        configuration: .init(maxRequestBodyBytes: 10),
        serverFactory: { _, _ in
            Issue.record("oversized request should not reach MCP server creation")
            throw MCP.MCPError.invalidRequest("unexpected server creation")
        }
    )
    let channel = EmbeddedChannel(handler: HTTPHandler(app: app))
    let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "/mcp")
    var body = channel.allocator.buffer(capacity: 11)
    body.writeString("01234567890")

    try channel.writeInbound(HTTPServerRequestPart.head(head))
    try channel.writeInbound(HTTPServerRequestPart.body(body))
    try expectImmediatePayloadTooLargeResponse(on: channel)
    let trailingResponsePart = try channel.readOutbound(as: HTTPServerResponsePart.self)
    #expect(trailingResponsePart == nil)
    _ = try channel.finish()
}

@Test
func httpAuthPolicyRequiresTokenOffLoopbackOnly() {
    #expect(!HTTPAuthPolicy.requiresAuthentication(host: "127.0.0.1"))
    #expect(!HTTPAuthPolicy.requiresAuthentication(host: "localhost"))
    #expect(!HTTPAuthPolicy.requiresAuthentication(host: "::1"))
    #expect(HTTPAuthPolicy.requiresAuthentication(host: "0.0.0.0"))
    #expect(HTTPAuthPolicy.requiresAuthentication(host: "::"))
    #expect(HTTPAuthPolicy.requiresAuthentication(host: "192.168.1.10"))
}

@Test
func httpAuthPolicyValidatesBearerToken() {
    let token = "test-http-token"
    #expect(HTTPAuthPolicy.isAuthorized(requestToken: "Bearer \(token)", configuredToken: token))
    #expect(HTTPAuthPolicy.isAuthorized(requestToken: "  Bearer \(token)  ", configuredToken: token))
    #expect(!HTTPAuthPolicy.isAuthorized(requestToken: nil, configuredToken: token))
    #expect(!HTTPAuthPolicy.isAuthorized(requestToken: "Bearer wrong", configuredToken: token))
    #expect(!HTTPAuthPolicy.isAuthorized(requestToken: token, configuredToken: token))
}

@Test
func loopbackHTTPRejectsDNSRebindingHostAndForeignOrigin() {
    #expect(HTTPAuthPolicy.isSafeLoopbackRequest(
        hostHeader: "127.0.0.1:3000",
        originHeader: "http://localhost:3000"
    ))
    #expect(HTTPAuthPolicy.isSafeLoopbackRequest(
        hostHeader: "[::1]:3000",
        originHeader: nil
    ))
    #expect(!HTTPAuthPolicy.isSafeLoopbackRequest(
        hostHeader: "attacker.example:3000",
        originHeader: nil
    ))
    #expect(!HTTPAuthPolicy.isSafeLoopbackRequest(
        hostHeader: "127.0.0.1:3000",
        originHeader: "https://attacker.example"
    ))
    #expect(!HTTPAuthPolicy.isSafeLoopbackRequest(
        hostHeader: "127.0.0.1:3000",
        originHeader: "null"
    ))
}

@Test
func httpApplicationRejectsUnauthorizedOffLoopbackRequests() async throws {
    let app = MCPHTTPApplication(
        configuration: .init(host: "0.0.0.0", authToken: "secret-token"),
        serverFactory: { _, _ in
            Issue.record("unauthorized request should not create an MCP server")
            throw MCP.MCPError.invalidRequest("unexpected server creation")
        }
    )
    let body = try JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": [:],
    ])

    let response = await app.handleHTTPRequest(HTTPRequest(
        method: "POST",
        headers: ["Content-Type": "application/json"],
        body: body,
        path: "/mcp"
    ))

    #expect(response.statusCode == 401)
    #expect(response.headers["WWW-Authenticate"] == "Bearer")
}

@Test
func httpInitializeReusesClientSessionIDWhenUnknown() async throws {
    let preferredID = "cursor-stale-session-reuse-001"
    let app = MCPHTTPApplication(
        serverFactory: { _, _ in
            Server(
                name: "wax-mcp-test",
                version: "0.0.0",
                capabilities: .init(tools: .init(listChanged: false))
            )
        }
    )
    let body = try JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": [
            "protocolVersion": "2024-11-05",
            "capabilities": [:] as [String: Any],
            "clientInfo": ["name": "cursor-probe", "version": "0"],
        ],
    ])

    let response = await app.handleHTTPRequest(HTTPRequest(
        method: "POST",
        headers: [
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            HTTPHeaderName.sessionID: preferredID,
        ],
        body: body,
        path: "/mcp"
    ))

    #expect(response.statusCode == 200)
    #expect(response.headers[HTTPHeaderName.sessionID] == preferredID)
}

@Test
func httpRecoversUnknownSessionForToolsListWithoutClientReinit() async throws {
    let staleID = "cursor-stale-session-tools-002"
    let app = MCPHTTPApplication(
        serverFactory: { _, _ in
            Server(
                name: "wax-mcp-test",
                version: "0.0.0",
                capabilities: .init(tools: .init(listChanged: false))
            )
        }
    )
    let body = try JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/list",
        "params": [:] as [String: Any],
    ])

    let response = await app.handleHTTPRequest(HTTPRequest(
        method: "POST",
        headers: [
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            HTTPHeaderName.sessionID: staleID,
        ],
        body: body,
        path: "/mcp"
    ))

    #expect(response.statusCode == 200)
    #expect(response.headers[HTTPHeaderName.sessionID] == staleID)
    // Second call should hit the live map, not recover again.
    let again = await app.handleHTTPRequest(HTTPRequest(
        method: "POST",
        headers: [
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            HTTPHeaderName.sessionID: staleID,
        ],
        body: body,
        path: "/mcp"
    ))
    #expect(again.statusCode == 200)
    #expect(again.headers[HTTPHeaderName.sessionID] == staleID)
}

@Test
func httpMissingSessionHeaderOnNonInitializeStillFails() async throws {
    let app = MCPHTTPApplication(
        serverFactory: { _, _ in
            Issue.record("missing session header should not create a server")
            throw MCP.MCPError.invalidRequest("unexpected server creation")
        }
    )
    let body = try JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/list",
        "params": [:] as [String: Any],
    ])
    let response = await app.handleHTTPRequest(HTTPRequest(
        method: "POST",
        headers: [
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        ],
        body: body,
        path: "/mcp"
    ))
    #expect(response.statusCode == 400)
}

@Test
func httpSessionCleanupTaskStopsWithApplicationStop() async throws {
    let app = MCPHTTPApplication(
        configuration: .init(port: 0, sessionCleanupInterval: .milliseconds(10)),
        serverFactory: { _, _ in
            Issue.record("cleanup lifecycle test should not create an MCP server")
            throw MCP.MCPError.invalidRequest("unexpected server creation")
        }
    )

    let startTask = Task { try await app.start() }
    while !(await app.hasActiveSessionCleanupTask()) {
        try await Task.sleep(for: .milliseconds(1))
    }
    #expect(await app.hasActiveSessionCleanupTask())
    await app.stop()
    try await startTask.value
    #expect(!(await app.hasActiveSessionCleanupTask()))
}

private func expectImmediatePayloadTooLargeResponse(on channel: EmbeddedChannel) throws {
    let responseHeadPart = try channel.readOutbound(as: HTTPServerResponsePart.self)
    let responseHead = try #require(responseHeadPart)
    guard case .head(let head) = responseHead else {
        Issue.record("expected response head, got \(responseHead)")
        return
    }
    #expect(head.status == HTTPResponseStatus(statusCode: 413))

    let nextResponsePartValue = try channel.readOutbound(as: HTTPServerResponsePart.self)
    let nextResponsePart = try #require(nextResponsePartValue)
    let responseEnd: HTTPServerResponsePart
    if case .body = nextResponsePart {
        let endPartValue = try channel.readOutbound(as: HTTPServerResponsePart.self)
        responseEnd = try #require(endPartValue)
    } else {
        responseEnd = nextResponsePart
    }
    guard case .end = responseEnd else {
        Issue.record("expected response end, got \(responseEnd)")
        return
    }
}
#endif
