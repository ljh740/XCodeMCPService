import Foundation
import MCP
import Testing
@testable import MCPServiceCore

private struct StaticLLDBRuntimeResolver: XcodeRuntimeResolving {
    let runtime: XcodeRuntime

    func resolve(developerDirectoryOverride: String?) async throws -> XcodeRuntime {
        runtime
    }
}

private actor LLDBTestGate {
    private var opened = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    func isWaiting() -> Bool { !continuations.isEmpty }
    func open() {
        opened = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

private actor MutableLLDBRegistryManager: LLDBRegistryManaging {
    private var currentSnapshot: LLDBRegistrySnapshot
    private var queuedSnapshots: [LLDBRegistrySnapshot]
    private let quarantinedEntries: [String]
    private var terminatedProcessIdentifiers: [Int32] = []
    private var failTermination = false
    private var snapshotGate: LLDBTestGate?

    init(
        snapshot: LLDBRegistrySnapshot = .empty,
        quarantinedEntries: [String] = [],
        queuedSnapshots: [LLDBRegistrySnapshot] = []
    ) {
        currentSnapshot = snapshot
        self.quarantinedEntries = quarantinedEntries
        self.queuedSnapshots = queuedSnapshots
    }

    func setSnapshotGate(_ gate: LLDBTestGate?) { snapshotGate = gate }

    func snapshot() async -> LLDBRegistrySnapshot {
        if let snapshotGate { await snapshotGate.wait() }
        if !queuedSnapshots.isEmpty {
            return queuedSnapshots.removeFirst()
        }
        return currentSnapshot
    }

    func quarantineConfirmedStaleEntries() async -> [String] {
        quarantinedEntries
    }

    func terminateOwnedBackendProcesses(_ entries: [LLDBRegistryEntry]) async -> [Int32] {
        guard !failTermination else { return [] }
        let processIdentifiers = entries.compactMap(\.processIdentifier).sorted()
        terminatedProcessIdentifiers.append(contentsOf: processIdentifiers)
        return processIdentifiers
    }

    func setTerminationFailure(_ fails: Bool) { failTermination = fails }

    func setSnapshot(_ snapshot: LLDBRegistrySnapshot) {
        currentSnapshot = snapshot
    }

    func terminatedProcesses() -> [Int32] {
        terminatedProcessIdentifiers
    }
}

private actor FakeLLDBMCPClient: LLDBMCPClient {
    private var running = false
    private var startCount = 0
    private var stopCount = 0
    private var sessions: [String]
    private let toolNames: [String]
    private let adapterPID: Int32?
    private let failsStarting: Bool
    private let capturedBackends: [LLDBRegistryEntry]
    private let failsListingTools: Bool
    private let failsCreatingSession: Bool
    private let commandResult: LLDBToolResponse?
    private let onCreate: (@Sendable () async -> Void)?
    private let onStop: (@Sendable () async -> Void)?
    private var heldOperation: String?
    private var operationContinuation: CheckedContinuation<Void, Never>?

    init(
        sessions: [String] = ["lldb-mcp://instance/900/debugger/1"],
        toolNames: [String] = ["session_create", "command", "sessions_list", "session_close"],
        adapterPID: Int32? = 699,
        failsListingTools: Bool = false,
        failsStarting: Bool = false,
        capturedBackends: [LLDBRegistryEntry] = [],
        failsCreatingSession: Bool = false,
        commandResult: LLDBToolResponse? = nil,
        onCreate: (@Sendable () async -> Void)? = nil,
        onStop: (@Sendable () async -> Void)? = nil
    ) {
        self.sessions = sessions
        self.toolNames = toolNames
        self.adapterPID = adapterPID
        self.failsListingTools = failsListingTools
        self.failsStarting = failsStarting
        self.capturedBackends = capturedBackends
        self.failsCreatingSession = failsCreatingSession
        self.commandResult = commandResult
        self.onCreate = onCreate
        self.onStop = onStop
    }

    func start() async throws {
        running = true
        startCount += 1
        if failsStarting {
            running = false
            throw BridgeError.internalError("Fixture handshake failure")
        }
    }

    func capturedBackendEntries() async -> [LLDBRegistryEntry] { capturedBackends }

    func stop() async {
        await suspendIfNeeded("stop")
        if running {
            stopCount += 1
        }
        running = false
        await onStop?()
    }

    func isRunning() async -> Bool {
        running
    }

    func processIdentifier() async -> Int32? { running ? adapterPID : nil }

    func listTools() async throws -> [Tool] {
        await suspendIfNeeded("tools")
        if failsListingTools {
            throw BridgeError.internalError("Fixture capability failure")
        }
        return toolNames.map { name in
            Tool(name: name, description: name, inputSchema: [:])
        }
    }

    func callTool(name: String, arguments: [String: Value]?) async throws -> LLDBToolResponse {
        await suspendIfNeeded("tool")
        switch name {
        case "session_create":
            await onCreate?()
            if failsCreatingSession {
                return LLDBToolResponse(content: [textContent("Fixture creation failure")], isError: true)
            }
            let session = "lldb-mcp://instance/900/debugger/2"
            sessions.append(session)
            return LLDBToolResponse(content: [textContent(session)], isError: false)
        case "sessions_list", "debugger_list":
            return LLDBToolResponse(content: [textContent(sessions.joined(separator: "\n"))], isError: false)
        case "session_close":
            if let session = arguments?["session"]?.stringValue {
                sessions.removeAll { $0 == session }
            }
            return LLDBToolResponse(content: [textContent("closed")], isError: false)
        default:
            return commandResult ?? LLDBToolResponse(content: [textContent("ok")], isError: false)
        }
    }

    func listResources() async throws -> [Resource] {
        await suspendIfNeeded("list")
        return [Resource(name: "debugger", uri: "lldb://instance/900/debugger/1")]
    }

    func readResource(uri: String) async throws -> [Resource.Content] {
        await suspendIfNeeded("read")
        return [.text("{}", uri: uri, mimeType: "application/json")]
    }

    func hold(_ operation: String) { heldOperation = operation }

    func isSuspended() -> Bool { operationContinuation != nil }

    func resume() {
        heldOperation = nil
        operationContinuation?.resume()
        operationContinuation = nil
    }

    private func suspendIfNeeded(_ operation: String) async {
        guard heldOperation == operation else { return }
        await withCheckedContinuation { operationContinuation = $0 }
    }

    func counts() -> (starts: Int, stops: Int) {
        (startCount, stopCount)
    }

    private nonisolated func textContent(_ text: String) -> Tool.Content {
        .text(text: text, annotations: nil, _meta: nil)
    }
}

@Suite("LLDB Session Controller Tests")
struct LLDBSessionControllerTests {
    @Test("Hung LLDB operations time out and release the adapter", arguments: ["tool", "list", "read", "tools"])
    func hungOperationsReleaseAdapter(operation: String) async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let client = FakeLLDBMCPClient()
        let controller = LLDBSessionController(
            runtimeResolver: StaticLLDBRuntimeResolver(runtime: fixture.runtime),
            registryManager: MutableLLDBRegistryManager(),
            operationTimeoutMs: 50,
            clientFactory: { _ in client }
        )
        if operation != "tools" {
            _ = await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil)
        }
        await client.hold(operation)
        let call = Task {
            switch operation {
            case "list": _ = await controller.listResources()
            case "read": _ = await controller.routeResourceRead(prefixedURI: "lldb__lldb://debugger/1")
            default: _ = await controller.routeToolCall(toolName: "lldb__command", args: ["command": "bt"])
            }
        }
        try await waitUntil { await client.isSuspended() }
        // 非协作式下游仍挂起时，超时必须能关闭适配器。
        do {
            try await waitUntil { await client.counts().stops == 1 }
        } catch {
            await client.resume()
            await call.value
            await controller.shutdown()
            throw error
        }
        await call.value
        await client.resume()
        await controller.shutdown()
        #expect(await client.counts().stops == 1)
    }

    @Test("Idle adapters are reclaimed even with owned sessions and restart on demand")
    func idleReclaimsAndRestarts() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let client = FakeLLDBMCPClient()
        let controller = makeController(runtime: fixture.runtime, client: client, idleTimeout: .milliseconds(50))
        _ = await controller.routeToolCall(toolName: "lldb__session_create", args: nil)
        try await waitUntil { await client.counts().stops == 1 }
        #expect(await client.counts().starts == 1)
        let result = await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil)
        #expect(result?.data?.isError == false)
        #expect(await client.counts().starts == 2)
        await controller.shutdown()
    }

    @Test("Idle collection waits for tools and resource operations", arguments: ["tool", "list", "read"])
    func inFlightOperationsAreProtected(operation: String) async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let client = FakeLLDBMCPClient()
        let controller = makeController(runtime: fixture.runtime, client: client, idleTimeout: .milliseconds(50))
        _ = await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil)
        await client.hold(operation)
        let call = Task {
            switch operation {
            case "list": _ = await controller.listResources()
            case "read": _ = await controller.routeResourceRead(prefixedURI: "lldb__lldb://debugger/1")
            default: _ = await controller.routeToolCall(toolName: "lldb__command", args: ["command": "bt"])
            }
        }
        try await waitUntil { await client.isSuspended() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await client.counts().stops == 0)
        await client.resume()
        await call.value
        try await waitUntil { await client.counts().stops == 1 }
        await controller.shutdown()
    }

    @Test("New requests wait for idle cleanup before restarting")
    func requestDuringCleanup() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let client = FakeLLDBMCPClient()
        let controller = makeController(runtime: fixture.runtime, client: client, idleTimeout: .milliseconds(50))
        await client.hold("stop")
        _ = await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil)
        try await waitUntil { await client.isSuspended() }
        let call = Task { await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await client.counts().starts == 1)
        await client.resume()
        let result = await call.value
        #expect(result?.data?.isError == false)
        #expect(await client.counts() == (starts: 2, stops: 1))
        await controller.shutdown()
    }

    @Test("Explicit and automatic refresh preserve in-flight resource operations", arguments: ["list", "read"])
    func refreshPreservesResourceOperations(operation: String) async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let client = FakeLLDBMCPClient()
        let registry = MutableLLDBRegistryManager()
        let controller = makeController(runtime: fixture.runtime, registry: registry, client: client)
        _ = await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil)
        await client.hold(operation)
        let pending = Task {
            if operation == "list" {
                _ = await controller.listResources()
            } else {
                _ = await controller.routeResourceRead(prefixedURI: "lldb__lldb://debugger/1")
            }
        }
        try await waitUntil { await client.isSuspended() }

        let refresh = await controller.routeToolCall(toolName: "lldb_refresh_sessions", args: ["force": true])
        #expect(refresh?.data.map(text(from:))?.contains(#""action" : "blocked""#) == true)
        await registry.setSnapshot(snapshot(processIdentifier: 100))
        _ = await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil)
        #expect(await client.counts() == (starts: 1, stops: 0))

        await client.resume()
        await pending.value
        _ = await controller.routeToolCall(toolName: "lldb_refresh_sessions", args: nil)
        #expect(await client.counts() == (starts: 2, stops: 1))
        await controller.shutdown()
    }

    @Test("Capability failure captures owned backends before stopping the adapter", arguments: [true, false])
    func failedStartupCapturesOwnedBackends(hasAdapterPID: Bool) async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let registry = MutableLLDBRegistryManager(
            snapshot: LLDBRegistrySnapshot(entries: [
                backend(processIdentifier: 700, parent: 699, runtime: fixture.runtime),
                backend(processIdentifier: 800, parent: 799, runtime: fixture.runtime),
            ]),
            queuedSnapshots: [.empty, .empty]
        )
        let client = FakeLLDBMCPClient(
            adapterPID: hasAdapterPID ? 699 : nil,
            failsListingTools: true,
            onStop: { await registry.setSnapshot(.empty) }
        )
        let controller = makeController(runtime: fixture.runtime, registry: registry, client: client)
        let result = await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil)

        #expect(result?.data?.isError == true)
        #expect(await client.counts() == (starts: 1, stops: 1))
        #expect(await registry.terminatedProcesses() == (hasAdapterPID ? [700] : []))
        await controller.shutdown()
    }

    @Test("Session creation tracks only this adapter's backends, including error responses", arguments: [false, true])
    func creationTracksOwnedBackends(fails: Bool) async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let registry = MutableLLDBRegistryManager()
        let created = LLDBRegistrySnapshot(entries: [
            backend(processIdentifier: 700, parent: 699, runtime: fixture.runtime),
            backend(processIdentifier: 800, parent: 799, runtime: fixture.runtime),
        ])
        let client = FakeLLDBMCPClient(
            failsCreatingSession: fails,
            onCreate: { await registry.setSnapshot(created) }
        )
        let controller = makeController(runtime: fixture.runtime, registry: registry, client: client)
        let result = await controller.routeToolCall(toolName: "lldb__session_create", args: nil)
        #expect(result?.data?.isError == fails)
        await controller.shutdown()
        #expect(await registry.terminatedProcesses() == [700])
    }

    @Test("Timeout cleanup cannot race an already preparing request into a new adapter")
    func cleanupBlocksInFlightPreparation() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let stopGate = LLDBTestGate()
        let snapshotGate = LLDBTestGate()
        let registry = MutableLLDBRegistryManager()
        let client = FakeLLDBMCPClient(onStop: { await stopGate.wait() })
        let controller = LLDBSessionController(
            runtimeResolver: StaticLLDBRuntimeResolver(runtime: fixture.runtime),
            registryManager: registry, operationTimeoutMs: 200,
            clientFactory: { _ in client }
        )
        _ = await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil)
        await client.hold("tool")
        let timedOut = Task { await controller.routeToolCall(toolName: "lldb__command", args: nil) }
        try await waitUntil { await client.isSuspended() }
        await registry.setSnapshotGate(snapshotGate)
        let preparing = Task { await controller.listResources() }
        try await waitUntil { await snapshotGate.isWaiting() }
        try await waitUntil { await stopGate.isWaiting() }
        await snapshotGate.open()
        // 旧实现会在这里重入 transition，并卡在第二次 stop；有界等待直接检测该竞态。
        do {
            _ = try await asyncWithTimeout(1000) { await preparing.value }
        } catch {
            await stopGate.open()
            await client.resume()
            _ = await timedOut.value
            _ = await preparing.value
            await controller.shutdown()
            throw error
        }
        #expect(await client.counts().starts == 1)
        await stopGate.open()
        _ = await timedOut.value
        await client.resume()
        await controller.shutdown()
        #expect(await client.counts() == (starts: 1, stops: 1))
    }

    @Test("Refresh reports failure when session discovery times out and closes its adapter")
    func refreshDoesNotReportClosedAdapterAsReady() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let client = FakeLLDBMCPClient()
        await client.hold("tool")
        let controller = LLDBSessionController(
            runtimeResolver: StaticLLDBRuntimeResolver(runtime: fixture.runtime),
            registryManager: MutableLLDBRegistryManager(), operationTimeoutMs: 50,
            clientFactory: { _ in client }
        )
        let result = await controller.routeToolCall(toolName: "lldb_refresh_sessions", args: nil)
        #expect(result?.data?.isError == true)
        #expect(await client.counts().stops == 1)
        await client.resume()
        await controller.shutdown()
    }

    @Test("LLDB tools honor their explicit timeout override")
    func explicitToolTimeoutIsHonored() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let client = FakeLLDBMCPClient()
        let controller = LLDBSessionController(
            runtimeResolver: StaticLLDBRuntimeResolver(runtime: fixture.runtime),
            registryManager: MutableLLDBRegistryManager(), operationTimeoutMs: 50,
            toolTimeouts: ["lldb__command": 1000], clientFactory: { _ in client }
        )
        _ = await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil)
        await client.hold("tool")
        let call = Task { await controller.routeToolCall(toolName: "lldb__command", args: nil) }
        try await waitUntil { await client.isSuspended() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await client.counts().stops == 0)
        await client.resume()
        let result = await call.value
        #expect(result?.data?.isError == false)
        await controller.shutdown()
    }

    @Test("Stopping the concrete client during handshake leaves no late adapter")
    func stopDuringConcreteHandshake() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let registry = MutableLLDBRegistryManager()
        let manager = StdioClientManager(configs: [
            ServerConfig(name: "lldb", command: "/bin/sleep", args: ["30"])
        ])
        let client = StdioLLDBMCPClient(runtime: fixture.runtime, registryManager: registry, manager: manager)
        let starting = Task { try await client.start() }
        try await waitUntil { await client.processIdentifier() != nil }
        let pid = try #require(await client.processIdentifier())
        let owned = backend(processIdentifier: 700, parent: pid, runtime: fixture.runtime)
        await registry.setSnapshot(LLDBRegistrySnapshot(entries: [owned]))
        // 模拟在握手期间捕获后台进程，随后其父进程已经消失。
        #expect(await client.capturedBackendEntries() == [owned])
        await registry.setSnapshot(.empty)
        await client.stop()
        do {
            try await starting.value
            Issue.record("Stopped handshake must not succeed")
        } catch {
            #expect(await manager.getActiveServers().isEmpty)
        }
        #expect(await client.processIdentifier() == pid)
        #expect(await client.capturedBackendEntries() == [owned])
        try await waitUntil { !DefaultLLDBProcessChecker().isProcessRunning(pid) }
    }

    @Test("Handshake failure retains captured ownership after the adapter exits")
    func handshakeFailureRetainsOwnedBackends() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let registry = MutableLLDBRegistryManager()
        let client = FakeLLDBMCPClient(
            adapterPID: nil, failsStarting: true,
            capturedBackends: [backend(processIdentifier: 700, parent: 699, runtime: fixture.runtime)]
        )
        let controller = makeController(runtime: fixture.runtime, registry: registry, client: client)
        let result = await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil)
        #expect(result?.data?.isError == true)
        #expect(await registry.terminatedProcesses() == [700])
        await controller.shutdown()
    }

    @Test("Failed backend cleanup survives adapter release and is retried")
    func failedBackendCleanupIsRetried() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let registry = MutableLLDBRegistryManager()
        let client = FakeLLDBMCPClient(
            capturedBackends: [backend(processIdentifier: 700, parent: 699, runtime: fixture.runtime)]
        )
        let controller = makeController(runtime: fixture.runtime, registry: registry, client: client)
        _ = await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil)
        await registry.setTerminationFailure(true)
        await controller.shutdown()
        #expect(await registry.terminatedProcesses().isEmpty)
        await registry.setTerminationFailure(false)
        await controller.shutdown()
        #expect(await registry.terminatedProcesses() == [700])
    }

    @Test("Shutdown cancels a hung initialization without waiting for the operation deadline")
    func shutdownCancelsHungInitialization() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let client = FakeLLDBMCPClient()
        await client.hold("tools")
        let controller = makeController(runtime: fixture.runtime, client: client)
        let call = Task { await controller.routeToolCall(toolName: "lldb__sessions_list", args: nil) }
        try await waitUntil { await client.isSuspended() }
        await controller.shutdown()
        #expect(await client.counts().stops == 1)
        await client.resume()
        _ = await call.value
        await controller.shutdown()
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for lifecycle event")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("Stable surface includes refresh and all four LLDB tools")
    func advertisedToolsAreStable() {
        let names = Set(LLDBSessionController.advertisedTools().map(\.name))

        #expect(names == [
            "lldb_refresh_sessions",
            "lldb__session_create",
            "lldb__command",
            "lldb__sessions_list",
            "lldb__session_close",
        ])
    }

    @Test("Xcode 26 returns explicit unsupported feedback without starting LLDB")
    func xcode26Feedback() async throws {
        let fixture = try makeRuntime(version: "26.4", includesLLDBMCP: false)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let fakeClient = FakeLLDBMCPClient()
        let controller = makeController(runtime: fixture.runtime, client: fakeClient)

        let refresh = try #require(await controller.routeToolCall(
            toolName: "lldb_refresh_sessions",
            args: nil
        ))
        let refreshData = try #require(refresh.data)
        let refreshText = text(from: refreshData)

        #expect(refresh.success)
        #expect(refreshData.isError == false)
        #expect(refreshText.contains(#""supported" : false"#))
        #expect(refreshText.contains("Xcode 26.4 does not provide lldb-mcp"))
        #expect(refreshText.contains("Existing Xcode project, build, and test tools remain available"))

        let command = try #require(await controller.routeToolCall(
            toolName: "lldb__command",
            args: ["command": "frame variable"]
        ))
        #expect(command.data?.isError == true)
        #expect(await fakeClient.counts().starts == 0)
    }

    @Test("Xcode 27 starts the session-scoped adapter and proxies LLDB tools")
    func xcode27ProxiesTools() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let fakeClient = FakeLLDBMCPClient()
        let controller = makeController(runtime: fixture.runtime, client: fakeClient)

        let result = try #require(await controller.routeToolCall(
            toolName: "lldb__sessions_list",
            args: nil
        ))

        #expect(result.success)
        #expect(result.data?.isError == false)
        #expect(result.data.map(text(from:))?.contains("lldb-mcp://instance/900/debugger/1") == true)
        #expect(await fakeClient.counts().starts == 1)

        let resources = await controller.listResources()
        #expect(resources.map(\.uri) == ["lldb__lldb://instance/900/debugger/1"])
    }

    @Test("Early Xcode 27 beta maps debugger_list and reports missing session lifecycle tools")
    func earlyXcode27BetaCompatibility() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let fakeClient = FakeLLDBMCPClient(
            sessions: ["lldb-mcp://debugger/1"],
            toolNames: ["command", "debugger_list"]
        )
        let controller = makeController(runtime: fixture.runtime, client: fakeClient)

        let listed = try #require(await controller.routeToolCall(
            toolName: "lldb__sessions_list",
            args: nil
        ))
        #expect(listed.data.map(text(from:))?.contains("lldb-mcp://debugger/1") == true)

        let create = try #require(await controller.routeToolCall(
            toolName: "lldb__session_create",
            args: nil
        ))
        let message = create.data.map(text(from:)) ?? ""
        #expect(create.data?.isError == true)
        #expect(message.contains("early lldb-mcp tool set [command, debugger_list]"))
        #expect(message.contains("lldb__sessions_list"))
        #expect(message.contains("lldb__command"))
    }

    @Test("LLDB result metadata survives forwarding and appended warnings", arguments: [false, true])
    func preservesResultMetadata(withWarning: Bool) async throws {
        let fixture = try makeRuntime(version: "27.2", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let response = LLDBToolResponse(
            content: [.text(text: "value = 42", annotations: nil, _meta: nil)],
            structuredContent: .object(["value": .int(42)]),
            isError: false,
            _meta: Metadata(additionalFields: ["fixture/version": "27.2"])
        )
        let client = FakeLLDBMCPClient(commandResult: response)
        let registry = MutableLLDBRegistryManager(snapshot: snapshot(processIdentifier: 100))
        let controller = makeController(runtime: fixture.runtime, registry: registry, client: client)
        if withWarning {
            _ = await controller.routeToolCall(toolName: "lldb__session_create", args: nil)
            await registry.setSnapshot(snapshot(processIdentifier: 200))
        }

        let result = await controller.routeToolCall(
            toolName: "lldb__command", args: ["command": "frame variable"]
        )
        await controller.shutdown()
        let data = try #require(result?.data)

        #expect(data.structuredContent == response.structuredContent)
        #expect(data._meta == response._meta)
        #expect(data.isError == response.isError)
        #expect(data.content.first == response.content.first)
        #expect(data.content.count == (withWarning ? 2 : 1))
        if withWarning {
            #expect(text(from: data).contains("Warning:"))
        }
    }

    @Test("Refresh protects owned sessions unless force is explicit")
    func refreshProtectsOwnedSessions() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let fakeClient = FakeLLDBMCPClient()
        let controller = makeController(runtime: fixture.runtime, client: fakeClient)

        _ = try #require(await controller.routeToolCall(
            toolName: "lldb__session_create",
            args: nil
        ))

        let blocked = try #require(await controller.routeToolCall(
            toolName: "lldb_refresh_sessions",
            args: nil
        ))
        #expect(blocked.data.map(text(from:))?.contains(#""action" : "blocked""#) == true)
        #expect(await fakeClient.counts() == (starts: 1, stops: 0))

        let forced = try #require(await controller.routeToolCall(
            toolName: "lldb_refresh_sessions",
            args: ["force": true]
        ))
        let forcedText = forced.data.map(text(from:)) ?? ""
        #expect(forcedText.contains(#""destroyedOwnedSessionCount" : 1"#))
        #expect(await fakeClient.counts() == (starts: 2, stops: 1))
    }

    @Test("Registry changes trigger a safe automatic reconnect")
    func registryChangeReconnects() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let fakeClient = FakeLLDBMCPClient()
        let firstSnapshot = snapshot(processIdentifier: 100)
        let registry = MutableLLDBRegistryManager(snapshot: firstSnapshot)
        let controller = makeController(
            runtime: fixture.runtime,
            registry: registry,
            client: fakeClient
        )

        _ = try #require(await controller.routeToolCall(
            toolName: "lldb__sessions_list",
            args: nil
        ))
        await registry.setSnapshot(snapshot(processIdentifier: 200))
        _ = try #require(await controller.routeToolCall(
            toolName: "lldb__sessions_list",
            args: nil
        ))

        #expect(await fakeClient.counts() == (starts: 2, stops: 1))
    }

    @Test("Closing the HTTP session stops its LLDB adapter")
    func shutdownStopsAdapter() async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let fakeClient = FakeLLDBMCPClient()
        let controller = makeController(runtime: fixture.runtime, client: fakeClient)

        _ = try #require(await controller.routeToolCall(
            toolName: "lldb__sessions_list",
            args: nil
        ))
        await controller.shutdown()

        #expect(await fakeClient.counts() == (starts: 1, stops: 1))
    }

    @Test("Shutdown and idle collection terminate only this adapter's backends", arguments: [false, true])
    func shutdownTerminatesOwnedBackend(idle: Bool) async throws {
        let fixture = try makeRuntime(version: "27.0", includesLLDBMCP: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let fakeClient = FakeLLDBMCPClient()
        let ownedBackend = LLDBRegistryEntry(
            fileURL: URL(fileURLWithPath: "/tmp/lldb-mcp-700.json"),
            processIdentifier: 700,
            connectionURI: "connection://[127.0.0.1]:5700",
            contents: "owned",
            processExecutablePath: fixture.runtime.developerDirectoryURL
                .appendingPathComponent("usr/bin/lldb").path,
            parentProcessIdentifier: 699,
            parentProcessExecutablePath: fixture.runtime.developerDirectoryURL
                .appendingPathComponent("usr/bin/lldb-mcp").path
        )
        let registry = MutableLLDBRegistryManager(
            queuedSnapshots: [
                .empty,
                .empty,
                LLDBRegistrySnapshot(entries: [ownedBackend, LLDBRegistryEntry(
                    fileURL: URL(fileURLWithPath: "/tmp/lldb-mcp-800.json"),
                    processIdentifier: 800,
                    connectionURI: nil,
                    contents: "another adapter",
                    processExecutablePath: ownedBackend.processExecutablePath,
                    parentProcessIdentifier: 799,
                    parentProcessExecutablePath: ownedBackend.parentProcessExecutablePath
                )]),
            ]
        )
        let controller = makeController(
            runtime: fixture.runtime,
            registry: registry,
            client: fakeClient,
            idleTimeout: idle ? .milliseconds(50) : .seconds(1800)
        )

        _ = try #require(await controller.routeToolCall(
            toolName: "lldb__sessions_list",
            args: nil
        ))
        if idle {
            try await waitUntil { await registry.terminatedProcesses() == [700] }
        }
        await controller.shutdown()
        #expect(await registry.terminatedProcesses() == [700])
    }

    private struct RuntimeFixture {
        let rootURL: URL
        let runtime: XcodeRuntime
    }

    private func makeRuntime(version: String, includesLLDBMCP: Bool) throws -> RuntimeFixture {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("XCodeMCPService-LLDBSession-\(UUID().uuidString)", isDirectory: true)
        let applicationURL = rootURL.appendingPathComponent("Xcode.app", isDirectory: true)
        let developerDirectoryURL = applicationURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Developer", isDirectory: true)
        let binURL = developerDirectoryURL
            .appendingPathComponent("usr", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binURL, withIntermediateDirectories: true)
        if includesLLDBMCP {
            let executableURL = binURL.appendingPathComponent("lldb-mcp")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executableURL)
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o755))],
                ofItemAtPath: executableURL.path
            )
        }

        return RuntimeFixture(
            rootURL: rootURL,
            runtime: XcodeRuntime(
                applicationURL: applicationURL,
                developerDirectoryURL: developerDirectoryURL,
                version: version,
                buildVersion: version.hasPrefix("27") ? "27A123" : "18A123",
                mode: includesLLDBMCP ? .headlessCapable : .legacyUIBridge,
                selectionSource: .singleRunning
            )
        )
    }

    private func makeController(
        runtime: XcodeRuntime,
        registry: MutableLLDBRegistryManager = MutableLLDBRegistryManager(),
        client: FakeLLDBMCPClient,
        idleTimeout: Duration = .seconds(30 * 60)
    ) -> LLDBSessionController {
        LLDBSessionController(
            runtimeResolver: StaticLLDBRuntimeResolver(runtime: runtime),
            registryManager: registry,
            idleTimeout: idleTimeout,
            clientFactory: { _ in client }
        )
    }

    private func snapshot(processIdentifier: Int32) -> LLDBRegistrySnapshot {
        let fileURL = URL(fileURLWithPath: "/tmp/lldb-mcp-\(processIdentifier).json")
        return LLDBRegistrySnapshot(entries: [
            LLDBRegistryEntry(
                fileURL: fileURL,
                processIdentifier: processIdentifier,
                connectionURI: "connection://[127.0.0.1]:\(processIdentifier)",
                contents: "\(processIdentifier)"
            )
        ])
    }

    private func backend(processIdentifier: Int32, parent: Int32, runtime: XcodeRuntime) -> LLDBRegistryEntry {
        LLDBRegistryEntry(
            fileURL: URL(fileURLWithPath: "/tmp/lldb-mcp-\(processIdentifier).json"),
            processIdentifier: processIdentifier,
            connectionURI: nil,
            contents: "backend",
            processExecutablePath: runtime.developerDirectoryURL.appendingPathComponent("usr/bin/lldb").path,
            parentProcessIdentifier: parent,
            parentProcessExecutablePath: runtime.developerDirectoryURL.appendingPathComponent("usr/bin/lldb-mcp").path
        )
    }

    private func text(from result: ToolCallResult) -> String {
        result.content.compactMap { content in
            guard case .text(let text, _, _) = content else { return nil }
            return text
        }.joined(separator: "\n")
    }
}
