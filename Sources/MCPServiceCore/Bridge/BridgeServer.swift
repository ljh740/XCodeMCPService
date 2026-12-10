import Foundation
import MCP

// MARK: - BridgeServer

/// MCP 桥接服务器 Facade，串联所有组件实现完整的 MCP 桥接功能。
///
/// 按顺序启动：配置加载 → 子进程管理 → 能力聚合 → 请求路由 → HTTP 服务 → 生命周期监控。
/// 关闭时按逆序清理所有资源。
public actor BridgeServer {

    // MARK: - Constants

    private let version = "1.0.15"

    /// initialize 响应中的 server instructions。
    ///
    /// 只描述 bridge 自身新增的 LLDB 与 Apple 指南入口；正文由只读工具按需提供。
    /// 上游 Xcode 工具的用法引导由宿主侧提示词负责，此处不重复。
    /// 在 tool search 的 deferred 模式下该字段会常驻模型上下文，保持精简。
    static let serverInstructions = """
        Bridges the local Xcode MCP server for the currently selected Xcode installation, \
        and adds LLDB debugging tools that the Xcode server does not provide.

        LLDB tools reach debug sessions in the running Xcode: lldb__sessions_list enumerates \
        them, lldb__command runs a command against one. If an expected session is missing, \
        call lldb_refresh_sessions first. lldb__session_create and lldb__session_close depend \
        on the selected Xcode's lldb-mcp and may report the capability as unavailable; \
        sessions attached from Xcode still work.

        For Apple guidance on SwiftUI, App Intents, performance/xctrace, testing or device interaction, \
        call xcode_guides_list, then xcode_guides_read for the matching guide and references. \
        These are versioned read-only documents, not installed client skills; scripts are not executed.
        """

    // MARK: - Properties

    private let configPath: String?
    private let configManager: ConfigManager

    private var guideStore: XcodeGuideStore?
    private var clientManager: StdioClientManager?
    private var aggregator: CapabilityAggregator?
    private var router: RequestRouter?
    private var httpServer: HTTPServer?
    private var lifecycleManager: ProcessLifecycleManager?
    private var deviceLockMonitor: DeviceLockMonitor?
    private var xcodeSwitchCoordinator: XcodeRuntimeSwitchCoordinator?
    private var xcodeObserverTask: Task<Void, Never>?

    private var running = false
    private let logger: BridgeLogger

    /// 生命周期事件回调，供上层（BridgeManager）监听重连状态
    private var onLifecycleEvent: (@Sendable (LifecycleEvent) -> Void)?

    /// 真机锁屏事件回调，供上层（BridgeManager）发出或回收解锁提醒
    private var onDeviceLockEvent: (@Sendable (DeviceLockEvent) -> Void)?

    // MARK: - Init

    public init(configPath: String? = nil) {
        self.configPath = configPath
        self.configManager = ConfigManager()
        self.logger = bridgeLogger.child(label: "bridge-server")
    }

    // MARK: - Public API

    /// 服务器是否正在运行
    public var isRunning: Bool { running }

    /// 设置生命周期事件回调
    public func setLifecycleEventHandler(_ handler: (@Sendable (LifecycleEvent) -> Void)?) {
        self.onLifecycleEvent = handler
    }

    /// 设置真机锁屏事件回调
    public func setDeviceLockEventHandler(_ handler: (@Sendable (DeviceLockEvent) -> Void)?) {
        self.onDeviceLockEvent = handler
    }

    /// 启动桥接服务器
    ///
    /// 按顺序执行：加载配置 → 启动子进程 → 聚合能力 → 创建路由 → 启动 HTTP → 监控进程
    public func start() async throws {
        // 1. 加载配置
        let config = try await configManager.loadConfig(from: configPath)
        logger.info("Configuration loaded", metadata: [
            "port": "\(config.bridge.port)",
            "host": config.bridge.host,
        ])

        // 2. 获取 enabled servers
        let enabledServers = try await configManager.getEnabledServers()
        guard !enabledServers.isEmpty else {
            throw BridgeError.configError("No enabled servers found in configuration")
        }
        logger.info("Enabled servers", metadata: ["count": "\(enabledServers.count)"])

        // 3. 创建 StdioClientManager 并启动所有子进程
        let clientManager = StdioClientManager(configs: enabledServers)
        self.clientManager = clientManager
        do {
            try await clientManager.startAll()
        } catch {
            await clientManager.stopAll()
            self.clientManager = nil
            throw error
        }

        // 4. 创建 CapabilityAggregator 并刷新
        let aggregator = CapabilityAggregator(
            clientManager: clientManager,
            capabilityRequestTimeoutMs: config.bridge.capabilityTimeout
        )
        let capabilitySummary = await aggregator.refresh()
        self.aggregator = aggregator

        guard capabilitySummary.hasSuccessfulFetch else {
            let failureDetails = capabilitySummary.failures
                .sorted(by: { $0.key < $1.key })
                .map { "\($0.key): \($0.value)" }
                .joined(separator: "; ")
            await clientManager.stopAll()
            self.aggregator = nil
            self.clientManager = nil
            throw BridgeError.internalError(
                "All capability requests failed\(failureDetails.isEmpty ? "" : ": \(failureDetails)")"
            )
        }

        // 5. 日志输出聚合结果
        let tools = await aggregator.getAggregatedTools()
        let resources = await aggregator.getAggregatedResources()
        let prompts = await aggregator.getAggregatedPrompts()
        logger.info("Capabilities aggregated", metadata: [
            "tools": "\(tools.count)",
            "resources": "\(resources.count)",
            "prompts": "\(prompts.count)",
        ])

        // 6. 创建 RequestRouter
        let router = RequestRouter(
            clientManager: clientManager,
            aggregator: aggregator,
            timeout: config.bridge.timeout,
            toolTimeouts: config.bridge.toolTimeouts
        )
        self.router = router

        // 需要真机的工具调用期间关注锁屏状态
        let deviceLockEventHandler = self.onDeviceLockEvent
        let deviceLockMonitor = DeviceLockMonitor { event in
            deviceLockEventHandler?(event)
        }
        await router.setDeviceLockMonitor(deviceLockMonitor)
        self.deviceLockMonitor = deviceLockMonitor

        // 7. 创建 HTTPServer
        let httpServer = HTTPServer(config: config.bridge)
        self.httpServer = httpServer

        // 8. 设置 mcpServerFactory — 闭包 capture local let 避免 actor self 逃逸
        let serverVersion = version
        let serverInstructions = Self.serverInstructions
        // LLDB 先前只受 HTTP 最长等待限制，保留这个预算，避免合法长命令被默认 30 秒截断。
        let lldbOperationTimeoutMs = max(config.bridge.timeout, config.bridge.toolTimeouts.values.max() ?? config.bridge.timeout)
        let lldbInitializationTimeoutMs = config.bridge.capabilityTimeout
        let lldbToolTimeouts = config.bridge.toolTimeouts
        let lldbDeveloperDirectoryOverride = enabledServers.first(where: { server in
            URL(fileURLWithPath: server.command).lastPathComponent == "xcrun"
                && server.args.first == "mcpbridge"
        })?.env?["DEVELOPER_DIR"]
        let guideStore = XcodeGuideStore(sourceProvider: { serverName in
            try await clientManager.currentGuideSource(serverName: serverName)
        })
        self.guideStore = guideStore
        let factory: McpServerFactory = { [aggregator, router, guideStore] in
            let lldbController = LLDBSessionController(
                developerDirectoryOverride: lldbDeveloperDirectoryOverride,
                operationTimeoutMs: lldbOperationTimeoutMs,
                initializationTimeoutMs: lldbInitializationTimeoutMs,
                toolTimeouts: lldbToolTimeouts
            )
            let server = Server(
                name: "mcp-forward-bridge",
                version: serverVersion,
                instructions: serverInstructions,
                capabilities: .init(
                    prompts: .init(),
                    resources: .init(),
                    tools: .init()
                )
            )
            await BridgeServer.registerHandlers(
                on: server,
                aggregator: aggregator,
                router: router,
                lldbController: lldbController,
                guideStore: guideStore
            )
            return McpServerSession(
                server: server,
                onClose: {
                    await lldbController.shutdown()
                }
            )
        }
        await httpServer.setMcpServerFactory(factory)

        // 9. 启动 HTTP 服务器
        do {
            try await httpServer.start()
        } catch {
            await httpServer.stop()
            await clientManager.stopAll()
            self.httpServer = nil
            self.deviceLockMonitor = nil
            self.router = nil
            self.aggregator = nil
            self.clientManager = nil
            throw error
        }
        logger.info("HTTP server started", metadata: [
            "port": "\(config.bridge.port)",
            "host": config.bridge.host,
        ])

        // 10. 创建 ProcessLifecycleManager 并监控
        let policy = RestartPolicy()
        let lifecycleLogger = logger
        let eventHandler = self.onLifecycleEvent
        let callbacks = LifecycleCallbacks(
            onRestarting: { name, attempt in
                lifecycleLogger.info("Server restarting", metadata: [
                    "server": name,
                    "attempt": "\(attempt)",
                ])
                eventHandler?(.serverRestarting(name: name, attempt: attempt))
            },
            onRestarted: { [aggregator] name in
                lifecycleLogger.info("Server restarted, refreshing capabilities", metadata: [
                    "server": name,
                ])
                Task {
                    let summary = await aggregator.refresh()
                    if summary.hasSuccessfulFetch(for: name) {
                        eventHandler?(.serverRestarted(name: name))
                    } else {
                        let failure = summary.failures
                            .filter { $0.key.hasPrefix("\(name)/") }
                            .sorted(by: { $0.key < $1.key })
                            .map { "\($0.key): \($0.value)" }
                            .joined(separator: "; ")
                        eventHandler?(.serverRestartFailed(
                            name: name,
                            error: "Capability refresh failed\(failure.isEmpty ? "" : ": \(failure)")"
                        ))
                    }
                }
            },
            onRestartFailed: { name, error in
                lifecycleLogger.error("Server restart failed", metadata: [
                    "server": name,
                    "error": "\(error)",
                ])
                eventHandler?(.serverRestartFailed(name: name, error: "\(error)"))
            },
            onMaxRestartsReached: { [aggregator] name in
                lifecycleLogger.error("Max restarts reached, server permanently down", metadata: [
                    "server": name,
                ])
                Task { await aggregator.refresh() }
                eventHandler?(.serverPermanentlyDown(name: name))
            },
            onHangDetected: { name in
                lifecycleLogger.warning("Server hang detected", metadata: [
                    "server": name,
                ])
                eventHandler?(.serverHangDetected(name: name))
            },
            onHealthCheckFailed: { name, failures in
                lifecycleLogger.warning("Health check failed", metadata: [
                    "server": name,
                    "consecutiveFailures": "\(failures)",
                ])
            }
        )
        let lifecycleManager = ProcessLifecycleManager(
            clientManager: clientManager,
            policy: policy,
            callbacks: callbacks
        )
        await clientManager.setServerExitHandler { name in
            Task {
                await lifecycleManager.handleCrash(serverName: name)
            }
        }
        await router.setRuntimeHealthReporter(lifecycleManager)
        await lifecycleManager.monitorAll()
        self.lifecycleManager = lifecycleManager

        // 11. Xcode 启动/退出后重新核对各服务器绑定的 Xcode
        let xcodeSwitchCoordinator = XcodeRuntimeSwitchCoordinator(
            inspector: clientManager,
            restarter: lifecycleManager,
            activity: router
        )
        self.xcodeSwitchCoordinator = xcodeSwitchCoordinator
        xcodeObserverTask = XcodeApplicationObserver.observe {
            await xcodeSwitchCoordinator.xcodeApplicationsChanged()
        }

        // 12. 标记运行中
        running = true
        logger.info("BridgeServer started successfully")
    }

    /// 停止桥接服务器，按逆序清理所有资源
    public func stop() async {
        logger.info("BridgeServer stopping...")

        // 0. 先停止 Xcode 切换监听，避免关闭过程中触发重启
        xcodeObserverTask?.cancel()
        xcodeObserverTask = nil
        if let xcodeSwitchCoordinator {
            await xcodeSwitchCoordinator.shutdown()
        }
        self.xcodeSwitchCoordinator = nil

        if let guideStore { await guideStore.shutdown() }
        self.guideStore = nil

        // 1. 生命周期管理器
        if let lifecycleManager {
            await lifecycleManager.gracefulShutdownAll()
            await lifecycleManager.dispose()
        }

        // 2. HTTP 服务器
        if let httpServer {
            await httpServer.stop()
        }

        // 3. 子进程管理器
        if let clientManager {
            await clientManager.stopAll()
        }

        // 回收仍在显示的锁屏提醒
        if let deviceLockMonitor {
            await deviceLockMonitor.shutdown()
        }

        // 4. 清空所有引用
        self.lifecycleManager = nil
        self.deviceLockMonitor = nil
        self.httpServer = nil
        self.router = nil
        self.aggregator = nil
        self.clientManager = nil

        // 5. 标记停止
        running = false
        logger.info("BridgeServer stopped")
    }

    /// 手动重启单个服务器
    public func restartServer(name: String) async -> ServerRestartOutcome {
        guard let lifecycleManager else { return .notMonitored }
        return await lifecycleManager.restartServer(serverName: name)
    }

    // MARK: - Handler Registration

    /// 在 MCP Server 上注册所有 handler
    static func registerHandlers(
        on server: Server,
        aggregator: CapabilityAggregator,
        router: RequestRouter,
        lldbController: LLDBSessionController,
        guideStore: XcodeGuideStore? = nil
    ) async {
        // ListTools
        await server.withMethodHandler(ListTools.self) { _ in
            let lldbTools = LLDBSessionController.advertisedTools()
            let guideTools = guideStore == nil ? [] : XcodeGuideTools.advertisedTools()
            let reservedToolNames = Set((lldbTools + guideTools).map(\.name))
            let tools = await aggregator.getAggregatedTools()
                .filter { !reservedToolNames.contains($0.name) }
            return ListTools.Result(
                tools: tools.map(\.tool) + lldbTools + guideTools
            )
        }

        // CallTool
        await server.withMethodHandler(CallTool.self) { params in
            if let guideStore,
               let result = await XcodeGuideTools.call(name: params.name, arguments: params.arguments, store: guideStore) {
                return result
            }
            if let lldbResult = await lldbController.routeToolCall(
                toolName: params.name,
                args: params.arguments
            ) {
                guard lldbResult.success, let data = lldbResult.data else {
                    throw MCPError.internalError(lldbResult.error?.message ?? "LLDB tool call failed")
                }
                return data
            }

            let result = await router.routeToolCall(
                toolName: params.name,
                args: params.arguments
            )
            guard result.success, let data = result.data else {
                throw MCPError.internalError(result.error?.message ?? "Tool call failed")
            }
            return data
        }

        // ListResources
        await server.withMethodHandler(ListResources.self) { _ in
            async let lldbResources = lldbController.listResources()
            let resources = await aggregator.getAggregatedResources()
            let serviceResources = await lldbResources
            return ListResources.Result(
                resources: resources.map { resource in
                    Resource(
                        name: resource.name ?? resource.uri,
                        uri: resource.uri,
                        description: resource.description,
                        mimeType: resource.mimeType
                    )
                } + serviceResources
            )
        }

        // ReadResource
        await server.withMethodHandler(ReadResource.self) { params in
            if let lldbResult = await lldbController.routeResourceRead(prefixedURI: params.uri) {
                guard lldbResult.success, let data = lldbResult.data else {
                    throw MCPError.internalError(lldbResult.error?.message ?? "LLDB resource read failed")
                }
                return ReadResource.Result(contents: data.contents)
            }

            let result = await router.routeResourceRead(prefixedUri: params.uri)
            guard result.success, let data = result.data else {
                throw MCPError.internalError(result.error?.message ?? "Resource read failed")
            }
            return ReadResource.Result(contents: data.contents)
        }

        // ListPrompts
        await server.withMethodHandler(ListPrompts.self) { _ in
            let prompts = await aggregator.getAggregatedPrompts()
            return ListPrompts.Result(
                prompts: prompts.map { prompt in
                    Prompt(
                        name: prompt.name,
                        description: prompt.description,
                        arguments: prompt.arguments
                    )
                }
            )
        }

        // GetPrompt
        await server.withMethodHandler(GetPrompt.self) { params in
            let result = await router.routePromptGet(
                prefixedName: params.name,
                args: params.arguments
            )
            guard result.success, let data = result.data else {
                throw MCPError.internalError(result.error?.message ?? "Prompt get failed")
            }
            return GetPrompt.Result(description: data.description, messages: data.messages)
        }
    }
}
