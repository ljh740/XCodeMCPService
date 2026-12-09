import Foundation
import MCP

typealias LLDBToolResponse = CallTool.Result

protocol LLDBMCPClient: Actor, Sendable {
    func start() async throws
    func stop() async
    func isRunning() async -> Bool
    func processIdentifier() async -> Int32?
    func capturedBackendEntries() async -> [LLDBRegistryEntry]
    func listTools() async throws -> [Tool]
    func callTool(name: String, arguments: [String: Value]?) async throws -> LLDBToolResponse
    func listResources() async throws -> [Resource]
    func readResource(uri: String) async throws -> [Resource.Content]
}

extension LLDBMCPClient {
    func capturedBackendEntries() async -> [LLDBRegistryEntry] { [] }
}

typealias LLDBMCPClientFactory = @Sendable (XcodeRuntime) -> any LLDBMCPClient

actor StdioLLDBMCPClient: LLDBMCPClient {
    private static let serverName = "lldb"

    private let manager: StdioClientManager
    private let registryManager: any LLDBRegistryManaging
    private var launchedPID: Int32?
    private var baseline: LLDBRegistrySnapshot = .empty
    private var capturedBackends: [Int32: LLDBRegistryEntry] = [:]
    private var startupObservation: Task<Void, Never>?
    private var startupTask: Task<Void, any Error>?


    init(
        runtime: XcodeRuntime,
        registryManager: any LLDBRegistryManaging = DefaultLLDBRegistryManager(),
        manager: StdioClientManager? = nil
    ) {
        self.registryManager = registryManager
        let config = ServerConfig(
            name: Self.serverName,
            command: "xcrun",
            args: ["lldb-mcp"],
            env: ["DEVELOPER_DIR": runtime.developerDirectoryURL.path]
        )
        self.manager = manager ?? StdioClientManager(configs: [config])
    }

    func start() async throws {
        baseline = await registryManager.snapshot()
        launchedPID = nil
        capturedBackends.removeAll()
        defer {
            startupObservation?.cancel()
            startupObservation = nil
        }
        let task = Task {
            try await manager.startServer(
                name: Self.serverName,
                onProcessStarted: { pid in await self.observeStartup(processIdentifier: pid) },
                beforeConnectionFailure: { _ in await self.captureOwnedBackends() }
            )
        }
        startupTask = task
        defer { startupTask = nil }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        await captureOwnedBackends()
    }

    func stop() async {
        // 等待已取消握手完成自己的失败清理，避免 stop 返回后仍发布新进程。
        if let startupTask {
            startupTask.cancel()
            _ = await startupTask.result
        }
        await captureOwnedBackends()
        startupObservation?.cancel()
        startupObservation = nil
        await manager.stopAll()
    }

    func isRunning() async -> Bool {
        await manager.isServerRunning(name: Self.serverName)
    }

    func processIdentifier() async -> Int32? {
        await manager.processIdentifier(name: Self.serverName) ?? launchedPID
    }

    func capturedBackendEntries() async -> [LLDBRegistryEntry] {
        await captureOwnedBackends()
        return Array(capturedBackends.values)
    }

    private func observeStartup(processIdentifier: Int32) async {
        launchedPID = processIdentifier
        await captureOwnedBackends()
        startupObservation = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                await self?.captureOwnedBackends()
            }
        }
    }

    private func captureOwnedBackends() async {
        guard let launchedPID else { return }
        let snapshot = await registryManager.snapshot()
        for entry in snapshot.backendsSpawnedByMultiplexer(since: baseline)
        where entry.parentProcessIdentifier == launchedPID {
            if let pid = entry.processIdentifier { capturedBackends[pid] = entry }
        }
    }

    func listTools() async throws -> [Tool] {
        let client = try await runningClient()
        return try await client.listTools().tools
    }

    func callTool(name: String, arguments: [String: Value]?) async throws -> LLDBToolResponse {
        let client = try await runningClient()
        let context: RequestContext<CallTool.Result> = try await client.callTool(name: name, arguments: arguments)
        return try await withTaskCancellationHandler {
            try await context.value
        } onCancel: {
            Task {
                do {
                    try await client.cancelRequest(context.requestID, reason: "LLDB request cancelled by bridge")
                } catch {
                    bridgeLogger.warning("Unable to notify LLDB request cancellation", metadata: ["error": "\(error)"])
                }
            }
        }
    }

    func listResources() async throws -> [Resource] {
        let client = try await runningClient()
        return try await client.listResources().resources
    }

    func readResource(uri: String) async throws -> [Resource.Content] {
        let client = try await runningClient()
        return try await client.readResource(uri: uri)
    }

    private func runningClient() async throws -> Client {
        guard await manager.isServerRunning(name: Self.serverName),
              let client = await manager.getClient(name: Self.serverName)
        else {
            throw BridgeError.serverNotFound("LLDB MCP adapter is not running")
        }
        return client
    }
}
