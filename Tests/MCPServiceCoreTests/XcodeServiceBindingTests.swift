import Foundation
import Testing
@testable import MCPServiceCore

@Suite("Xcode Service Binding")
struct XcodeServiceBindingTests {
    private let directory = URL(fileURLWithPath: "/fixture/Xcode.app/Contents/Developer")

    private struct Runtime: XcodeRuntimeResolving {
        let directory: URL
        func resolve(developerDirectoryOverride: String?) async throws -> XcodeRuntime {
            XcodeRuntime(applicationURL: directory.deletingLastPathComponent().deletingLastPathComponent(),
                developerDirectoryURL: directory, processIdentifier: 100, version: "27.2", buildVersion: "27B52",
                mode: .headlessCapable, selectionSource: .singleRunning)
        }
    }

    private struct Status: XcodeMCPServerStatusProviding {
        func status(developerDirectoryURL: URL) async throws -> XcodeMCPServerStatus {
            XcodeMCPServerStatus(enabled: true, running: true)
        }
    }

    private actor Processes: XcodeServiceProcessProviding {
        var pid: Int32? = 200
        var queriedDirectories: [URL] = []
        func setPID(_ pid: Int32?) { self.pid = pid }
        func processIdentifier(developerDirectoryURL: URL) async -> Int32? {
            queriedDirectories.append(developerDirectoryURL)
            return pid
        }
    }

    @Test("Service matching excludes GUI, other installations and ambiguous matches")
    func selectProcess() {
        let service = directory.appendingPathComponent("Library/Xcode/Agents/Xcode Service.app/Contents/MacOS/Xcode Service")
        let other = URL(fileURLWithPath: "/fixture/Other.app/Contents/Developer/Library/Xcode/Agents/Xcode Service.app/Contents/MacOS/Xcode Service")
        let gui = URL(fileURLWithPath: "/fixture/Xcode.app/Contents/MacOS/Xcode")
        #expect(WorkspaceXcodeServiceProcessProvider.selectProcessIdentifier(developerDirectoryURL: directory,
            processes: [(100, gui), (200, service), (300, other)]) == 200)
        #expect(WorkspaceXcodeServiceProcessProvider.selectProcessIdentifier(developerDirectoryURL: directory,
            processes: [(100, gui), (300, other)]) == nil)
        #expect(WorkspaceXcodeServiceProcessProvider.selectProcessIdentifier(developerDirectoryURL: directory,
            processes: [(200, service), (201, service)]) == nil)
        #expect(WorkspaceXcodeServiceProcessProvider.selectProcessIdentifier(developerDirectoryURL: directory,
            processes: [(0, service)]) == nil)
    }

    @Test("Each launch resolves the current Service PID and failure does not reuse an old PID")
    func freshPIDAndFallback() async throws {
        let processes = Processes()
        let resolver = DefaultServerLaunchResolver(xcodeRuntimeResolver: Runtime(directory: directory),
            xcodeMCPServerStatusProvider: Status(), xcodeServiceProcessProvider: processes)
        let config = ServerConfig(name: "xcode-tools", command: "xcrun", args: ["mcpbridge"])
        let first = try await resolver.resolve(config: config, environment: [:])
        #expect(first.environment["MCP_XCODE_PID"] == "200")
        #expect(first.metadata["xcodePID"] == "200")
        #expect(first.automaticXcodeBinding?.processIdentifier == "200")
        await processes.setPID(201)
        let second = try await resolver.resolve(config: config, environment: [:])
        #expect(second.environment["MCP_XCODE_PID"] == "201")
        #expect(second.automaticXcodeBinding != first.automaticXcodeBinding)
        await processes.setPID(nil)
        let fallback = try await resolver.resolve(config: config, environment: [:])
        #expect(fallback.environment["MCP_XCODE_PID"] == nil)
        #expect(fallback.metadata["xcodePID"] == nil)
        #expect(fallback.metadata["xcodeConnection"] == "headless-mcp-server")
        #expect(fallback.metadata["xcodeHeadlessFallback"] == "service-pid-unavailable")
        #expect(await processes.queriedDirectories == [directory, directory, directory])
    }

    @Test("Explicit PID wins without consulting Service discovery")
    func explicitPIDWins() async throws {
        let processes = Processes()
        let resolver = DefaultServerLaunchResolver(xcodeRuntimeResolver: Runtime(directory: directory),
            xcodeMCPServerStatusProvider: Status(), xcodeServiceProcessProvider: processes)
        let config = ServerConfig(name: "xcode-tools", command: "xcrun", args: ["mcpbridge"])
        let launch = try await resolver.resolve(config: config, environment: ["MCP_XCODE_PID": " 9001 "])
        #expect(launch.environment["MCP_XCODE_PID"] == "9001")
        #expect(launch.automaticXcodeBinding == nil)
        #expect(await processes.queriedDirectories.isEmpty)
    }
}
