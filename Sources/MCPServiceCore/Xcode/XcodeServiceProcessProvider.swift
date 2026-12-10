import AppKit
import Foundation

public protocol XcodeServiceProcessProviding: Sendable {
    func processIdentifier(developerDirectoryURL: URL) async -> Int32?
}

/// 每次查询当前进程，不缓存 PID；仅匹配选中 Xcode 安装里的 Service 可执行文件。
public struct WorkspaceXcodeServiceProcessProvider: XcodeServiceProcessProviding, Sendable {
    public init() {}

    public func processIdentifier(developerDirectoryURL: URL) async -> Int32? {
        await MainActor.run {
            let processes = NSWorkspace.shared.runningApplications.compactMap { application -> (Int32, URL)? in
                guard !application.isTerminated, let executableURL = application.executableURL else { return nil }
                return (application.processIdentifier, executableURL)
            }
            return Self.selectProcessIdentifier(developerDirectoryURL: developerDirectoryURL, processes: processes)
        }
    }

    static func selectProcessIdentifier(
        developerDirectoryURL: URL,
        processes: [(pid: Int32, executableURL: URL)]
    ) -> Int32? {
        let expected = developerDirectoryURL
            .appendingPathComponent("Library/Xcode/Agents/Xcode Service.app/Contents/MacOS/Xcode Service")
            .standardizedFileURL.resolvingSymlinksInPath()
        let matches = processes.filter {
            $0.pid > 0 && $0.executableURL.standardizedFileURL.resolvingSymlinksInPath() == expected
        }
        // 同安装出现多个候选时不猜测，交给现有自动发现路径处理。
        return matches.count == 1 ? matches[0].pid : nil
    }
}
