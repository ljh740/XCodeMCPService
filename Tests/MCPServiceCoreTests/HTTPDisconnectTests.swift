import Foundation
import MCP
import Network
import Testing
@testable import MCPServiceCore

@Suite("HTTP request cancellation")
struct HTTPDisconnectTests {
    actor Probe {
        var started = false
        var cancelled = false
        func start() { started = true }
        func cancel() { cancelled = true }
    }

    private func waitUntil(_ label: String = "condition", _ condition: @escaping () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw NSError(domain: label, code: 1) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("Disconnected request cancels the MCP handler without closing its session")
    func cancelledRoute() async throws {
        let probe = Probe()
        let http = HTTPServer(port: 0)
        await http.setMcpServerFactory {
            let server = Server(name: "CancellationFixture", version: "1", capabilities: .init(tools: .init()))
            await server.withMethodHandler(CallTool.self) { _ in
                await probe.start()
                do {
                    try await Task.sleep(for: .seconds(30))
                    return CallTool.Result(content: [.text("unexpected")])
                } catch {
                    await probe.cancel()
                    throw error
                }
            }
            return McpServerSession(server: server)
        }
        func request(_ body: String, session: String? = nil) -> MCPServiceCore.HTTPRequest {
            MCPServiceCore.HTTPRequest(method: "POST", path: "/mcp", headers: session.map { ["mcp-session-id": $0] } ?? [:], body: Data(body.utf8), clientIP: nil)
        }
        let initialized = await http.routeRequest(request(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#))
        let session = try #require(initialized.headers["Mcp-Session-Id"])
        _ = await http.routeRequest(request(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, session: session))
        let call = Task { await http.routeRequest(request(#"{"jsonrpc":"2.0","id":"cancel-me","method":"tools/call","params":{"name":"slow","arguments":{}}}"#, session: session)) }
        try await waitUntil { await probe.started }
        call.cancel()
        _ = await call.value
        try await waitUntil { await probe.cancelled }
        #expect(await http.getSessionCount() == 1)
        let ping = await http.routeRequest(request(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#, session: session))
        #expect(JSONRPCMessage.jsonObject(from: ping.body ?? Data())?["result"] != nil)
        await http.stop()
    }

    @Test("TCP peer close is detected while a response is pending")
    func peerClose() async throws {
        let probe = Probe()
        let listener = try NWListener(using: HTTPServer.makeListenerParameters(host: "127.0.0.1", port: 0))
        let listenerProbe = Probe()
        listener.stateUpdateHandler = { state in
            if case .ready = state { Task { await listenerProbe.start() } }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            TCPConnectionHelper.watchDisconnect(on: connection) {
                Task { await probe.cancel() }
                connection.cancel()
            }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        try await waitUntil("listener ready") { await listenerProbe.started }
        let connection = NWConnection(host: "127.0.0.1", port: try #require(listener.port), using: .tcp)
        connection.stateUpdateHandler = { state in
            if case .ready = state { Task { await probe.start() } }
        }
        connection.start(queue: .global())
        try await waitUntil("client connected") { await probe.started }
        connection.cancel()
        try await waitUntil("peer close observed") { await probe.cancelled }
    }
}
