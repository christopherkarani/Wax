#if MCPServer
import Foundation
import MCP
import Testing
@testable import Wax
@testable import wax_mcp
@testable import WaxBroker

private actor RequestRecorder {
    private(set) var requests: [AgentBrokerRequest] = []
    func record(_ request: AgentBrokerRequest) { requests.append(request) }
}

private func stubViewer(
    recorder: RequestRecorder = RequestRecorder(),
    response: AgentBrokerResponse = .success(payload: .object(["status": .string("ok")]))
) -> MCPMemoryViewer {
    MCPMemoryViewer { request in
        await recorder.record(request)
        return response
    }
}

private func viewerRequest(
    method: String = "POST",
    path: String,
    body: [String: Any]? = [:],
    contentType: String? = "application/json",
    host: String = "127.0.0.1:3000",
    origin: String? = "http://127.0.0.1:3000",
    authorization: String? = nil
) throws -> HTTPRequest {
    var headers = ["Host": host]
    if let contentType { headers["Content-Type"] = contentType }
    if let origin { headers["Origin"] = origin }
    if let authorization { headers["Authorization"] = authorization }
    let data = try body.map { try JSONSerialization.data(withJSONObject: $0) }
    return HTTPRequest(method: method, headers: headers, body: data, path: path)
}

private func noServer() -> MCPHTTPApplication.ServerFactory {
    { _, _ in
        Issue.record("viewer requests must not create MCP sessions")
        throw MCP.MCPError.invalidRequest("unexpected server creation")
    }
}

@Test
func viewerServesSelfContainedPageWithStrictHeaders() async throws {
    let viewer = stubViewer()
    let response = await viewer.handle(
        path: MCPMemoryViewer.pagePath,
        request: try viewerRequest(method: "GET", path: MCPMemoryViewer.pagePath, body: nil, contentType: nil)
    )
    #expect(response.statusCode == 200)
    #expect(response.headers["Content-Type"]?.hasPrefix("text/html") == true)
    let csp = try #require(response.headers["Content-Security-Policy"])
    #expect(csp.contains("default-src 'none'"))
    #expect(csp.contains("connect-src 'self'"))
    #expect(response.headers["X-Frame-Options"] == "DENY")
    let html = try #require(response.bodyData.flatMap { String(data: $0, encoding: .utf8) })
    #expect(html.contains("/viewer/api/memories"))
    #expect(html.contains("/viewer/api/forget"))
    // Memory text must never be injected as HTML.
    #expect(!html.contains("innerHTML"))
    #expect(!html.contains("http://") && !html.contains("https://"))

    let post = await viewer.handle(path: MCPMemoryViewer.pagePath, request: try viewerRequest(path: MCPMemoryViewer.pagePath))
    #expect(post.statusCode == 405)
}

@Test
func viewerListForwardsOnlyViewerArguments() async throws {
    let recorder = RequestRecorder()
    let viewer = stubViewer(
        recorder: recorder,
        response: .success(payload: .object(["status": .string("ok"), "total": .int(0)]))
    )
    let response = await viewer.handle(
        path: MCPMemoryViewer.listPath,
        request: try viewerRequest(path: MCPMemoryViewer.listPath, body: [
            "query": "auth",
            "host": "claude-code",
            "limit": 25,
            "output_dir": "/tmp/should-not-pass",
        ])
    )
    #expect(response.statusCode == 200)
    #expect(response.headers["Content-Type"]?.hasPrefix("application/json") == true)
    let body = try #require(response.bodyData)
    let decoded = try JSONDecoder().decode(AgentBrokerValue.self, from: body)
    #expect(decoded.objectValue?["total"] == .int(0))

    let requests = await recorder.requests
    #expect(requests.count == 1)
    #expect(requests.first?.command == "memory_list")
    #expect(requests.first?.arguments == [
        "query": .string("auth"),
        "host": .string("claude-code"),
        "limit": .int(25),
    ])
}

@Test
func viewerForgetForwardsMemoryIDAndReportsRefusals() async throws {
    let recorder = RequestRecorder()
    let refusing = stubViewer(
        recorder: recorder,
        response: .failure(message: "memory_id durable:3 is locked; locked memories are protected from forget.")
    )
    let response = await refusing.handle(
        path: MCPMemoryViewer.forgetPath,
        request: try viewerRequest(path: MCPMemoryViewer.forgetPath, body: ["memory_id": "durable:3"])
    )
    #expect(response.statusCode == 400)
    let text = try #require(response.bodyData.flatMap { String(data: $0, encoding: .utf8) })
    #expect(text.contains("locked"))
    let requests = await recorder.requests
    #expect(requests.first?.command == "forget")
    #expect(requests.first?.arguments == ["memory_id": .string("durable:3")])
}

@Test
func viewerReportsUnreachableBrokerAs502() async throws {
    struct Down: Error {}
    let viewer = MCPMemoryViewer { _ in throw Down() }
    let response = await viewer.handle(
        path: MCPMemoryViewer.listPath,
        request: try viewerRequest(path: MCPMemoryViewer.listPath)
    )
    #expect(response.statusCode == 502)
}

@Test
func viewerAPIRejectsNonJSONGetAndCrossOriginRequests() async throws {
    let recorder = RequestRecorder()
    let viewer = stubViewer(recorder: recorder)
    let path = MCPMemoryViewer.forgetPath

    let form = await viewer.handle(path: path, request: try viewerRequest(
        path: path, body: ["memory_id": "durable:1"], contentType: "application/x-www-form-urlencoded"
    ))
    #expect(form.statusCode == 415)

    let get = await viewer.handle(path: path, request: try viewerRequest(method: "GET", path: path, body: nil))
    #expect(get.statusCode == 405)

    // Another loopback site on a different port is still a different origin.
    let crossPort = await viewer.handle(path: path, request: try viewerRequest(
        path: path, body: ["memory_id": "durable:1"], origin: "http://127.0.0.1:8080"
    ))
    #expect(crossPort.statusCode == 403)

    let notObject = HTTPRequest(
        method: "POST",
        headers: ["Content-Type": "application/json", "Host": "127.0.0.1:3000"],
        body: Data("[1,2]".utf8),
        path: path
    )
    #expect(await viewer.handle(path: path, request: notObject).statusCode == 400)

    #expect(await recorder.requests.isEmpty)
}

@Test
func viewerSameOriginCheck() {
    #expect(MCPMemoryViewer.isSameOrigin(originHeader: nil, hostHeader: "127.0.0.1:3000"))
    #expect(MCPMemoryViewer.isSameOrigin(originHeader: "http://127.0.0.1:3000", hostHeader: "127.0.0.1:3000"))
    #expect(MCPMemoryViewer.isSameOrigin(originHeader: "http://LOCALHOST:3000", hostHeader: "localhost:3000"))
    #expect(MCPMemoryViewer.isSameOrigin(originHeader: "http://[::1]:3000", hostHeader: "[::1]:3000"))
    #expect(!MCPMemoryViewer.isSameOrigin(originHeader: "http://localhost:3000", hostHeader: "127.0.0.1:3000"))
    #expect(!MCPMemoryViewer.isSameOrigin(originHeader: "http://127.0.0.1:3001", hostHeader: "127.0.0.1:3000"))
    #expect(!MCPMemoryViewer.isSameOrigin(originHeader: "null", hostHeader: "127.0.0.1:3000"))
    #expect(!MCPMemoryViewer.isSameOrigin(originHeader: "http://127.0.0.1:3000", hostHeader: nil))
}

@Test
func httpAppRoutesViewerBehindLoopbackAndTokenPolicy() async throws {
    let recorder = RequestRecorder()
    let app = MCPHTTPApplication(
        configuration: .init(authToken: "secret-token"),
        viewer: stubViewer(recorder: recorder),
        serverFactory: noServer()
    )

    // The page has no data, so the browser can load it before it has the token.
    let page = await app.handleViewerRequest(
        path: MCPMemoryViewer.pagePath,
        request: try viewerRequest(method: "GET", path: MCPMemoryViewer.pagePath, body: nil, contentType: nil, origin: nil)
    )
    #expect(page?.statusCode == 200)

    let anonymous = await app.handleViewerRequest(
        path: MCPMemoryViewer.listPath,
        request: try viewerRequest(path: MCPMemoryViewer.listPath)
    )
    #expect(anonymous?.statusCode == 401)
    #expect(await recorder.requests.isEmpty)

    let authorized = await app.handleViewerRequest(
        path: MCPMemoryViewer.listPath,
        request: try viewerRequest(path: MCPMemoryViewer.listPath, authorization: "Bearer secret-token")
    )
    #expect(authorized?.statusCode == 200)
    #expect(await recorder.requests.count == 1)

    // DNS rebinding: a non-loopback Host is refused even for the page.
    let rebound = await app.handleViewerRequest(
        path: MCPMemoryViewer.pagePath,
        request: try viewerRequest(method: "GET", path: MCPMemoryViewer.pagePath, body: nil,
                                   contentType: nil, host: "evil.example:3000", origin: nil)
    )
    #expect(rebound?.statusCode == 403)

    // The MCP endpoint is never treated as a viewer route.
    #expect(await app.handleViewerRequest(path: "/mcp", request: try viewerRequest(path: "/mcp")) == nil)
}

@Test
func httpAppWithoutViewerLeavesViewerPathsUnrouted() async throws {
    let app = MCPHTTPApplication(serverFactory: noServer())
    let response = await app.handleViewerRequest(
        path: MCPMemoryViewer.pagePath,
        request: try viewerRequest(method: "GET", path: MCPMemoryViewer.pagePath, body: nil, contentType: nil)
    )
    #expect(response == nil)
}
#endif
