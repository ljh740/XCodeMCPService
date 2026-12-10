import Foundation
import Testing
import MCP
@testable import MCPServiceCore

@Suite("Runtime Health Timeout Reporting")
struct RuntimeHealthTimeoutTests {

    @Test("A business timeout rebuilds a connection whose ping still succeeds")
    func timeoutDespiteSuccessfulPing() async throws {
        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let server = Server(name: "HealthyPing", version: "1", capabilities: .init())
        try await server.start(transport: serverTransport)
        let client = Client(name: "test", version: "1")
        _ = try await client.connect(transport: clientTransport)
        let mock = MockStdioClientManager()
        await mock.addActiveServer("xcode-tools")
        await mock.setClient(client, forServer: "xcode-tools")
        let policy = RestartPolicy(backoffBaseMs: 1, backoffMaxMs: 2, healthCheckIntervalMs: 5, hangTimeoutMs: 500, hangThreshold: 2)
        let manager = ProcessLifecycleManager(clientManager: mock, policy: policy)
        await manager.monitorAll()
        let deadline = ContinuousClock.now + .seconds(2)
        while await manager.getProcessState(serverName: "xcode-tools")?.lastHealthCheckAt == nil {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await mock.startCallCount == 0)
        let generation = await manager.currentHealthGeneration(serverName: "xcode-tools")
        await manager.recordRequestTimeout(serverName: "xcode-tools", operation: "tool:XcodeListWorkspaces", generation: generation)
        #expect(await mock.startCallCount == 1)
        #expect(await manager.currentHealthGeneration(serverName: "xcode-tools") == 2)
        await manager.dispose()
        await client.disconnect()
        await server.stop()
    }

    @Test("Request timeout failures trigger hang reconnection")
    func requestTimeoutTriggersReconnect() async throws {
        let mock = MockStdioClientManager()
        await mock.addActiveServer("xcode-tools")

        let tracker = CallbackTracker()
        let policy = RestartPolicy(
            maxRestarts: 2,
            backoffBaseMs: 10,
            backoffMaxMs: 20,
            resetAfterMs: 1000,
            healthCheckIntervalMs: 30000,
            hangTimeoutMs: 10000,
            hangThreshold: 2
        )
        let manager = ProcessLifecycleManager(
            clientManager: mock,
            policy: policy,
            callbacks: tracker.makeCallbacks()
        )
        await manager.monitorAll()
        let initialGeneration = await manager.currentHealthGeneration(serverName: "xcode-tools")
        #expect(initialGeneration == 1)

        await manager.recordRequestTimeout(
            serverName: "xcode-tools",
            operation: "tool:GetBuildLog",
            generation: initialGeneration
        )
        let stateAfterFirstTimeout = await manager.getProcessState(serverName: "xcode-tools")
        #expect(stateAfterFirstTimeout?.consecutiveHealthFailures == 0)
        #expect(await mock.startCallCount == 1)

        await manager.recordRequestTimeout(
            serverName: "xcode-tools",
            operation: "tool:XcodeListNavigatorIssues",
            generation: initialGeneration
        )

        let stopCallCount = await mock.stopCallCount
        let startCallCount = await mock.startCallCount
        let hangDetectedNames = await tracker.hangDetectedNames
        let didRestart = await tracker.waitUntilRestarted(name: "xcode-tools")
        let stateAfterReconnect = await manager.getProcessState(serverName: "xcode-tools")
        let generationAfterReconnect = await manager.currentHealthGeneration(serverName: "xcode-tools")

        #expect(stopCallCount == 1)
        #expect(startCallCount == 1)
        #expect(hangDetectedNames.contains("xcode-tools"))
        #expect(didRestart)
        #expect(stateAfterReconnect?.consecutiveHealthFailures == 0)
        #expect(generationAfterReconnect == 2)

        await manager.dispose()
    }

    @Test("Stale timeout from previous generation is ignored after reconnection")
    func staleRequestTimeoutIsIgnoredAfterReconnect() async throws {
        let mock = MockStdioClientManager()
        await mock.addActiveServer("xcode-tools")

        let policy = RestartPolicy(
            maxRestarts: 2,
            backoffBaseMs: 10,
            backoffMaxMs: 20,
            resetAfterMs: 1000,
            healthCheckIntervalMs: 30000,
            hangTimeoutMs: 10000,
            hangThreshold: 2
        )
        let manager = ProcessLifecycleManager(
            clientManager: mock,
            policy: policy
        )
        await manager.monitorAll()

        let initialGeneration = await manager.currentHealthGeneration(serverName: "xcode-tools")
        #expect(initialGeneration == 1)

        await manager.recordRequestTimeout(
            serverName: "xcode-tools",
            operation: "tool:GetBuildLog",
            generation: initialGeneration
        )
        await manager.recordRequestTimeout(
            serverName: "xcode-tools",
            operation: "tool:XcodeListNavigatorIssues",
            generation: initialGeneration
        )

        let stopCallsAfterReconnect = await mock.stopCallCount
        let startCallsAfterReconnect = await mock.startCallCount
        let generationAfterReconnect = await manager.currentHealthGeneration(serverName: "xcode-tools")
        let stateAfterReconnect = await manager.getProcessState(serverName: "xcode-tools")

        #expect(generationAfterReconnect == 2)
        #expect(stateAfterReconnect?.consecutiveHealthFailures == 0)

        await manager.recordRequestTimeout(
            serverName: "xcode-tools",
            operation: "tool:late-timeout",
            generation: initialGeneration
        )

        let finalState = await manager.getProcessState(serverName: "xcode-tools")
        let finalStopCalls = await mock.stopCallCount
        let finalStartCalls = await mock.startCallCount

        #expect(finalState?.consecutiveHealthFailures == 0)
        #expect(finalStopCalls == stopCallsAfterReconnect)
        #expect(finalStartCalls == startCallsAfterReconnect)

        await manager.dispose()
    }
}
