import Darwin
import Foundation

/// 仅执行固定的 Apple 导出命令，不提供任意命令执行入口。
enum XcodeGuideExporter {
    static func export(source: XcodeGuideSource, to directory: URL, timeoutMs: Int = 60_000) async throws {
        let logURL = directory.deletingLastPathComponent().appendingPathComponent(".export-log-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: logURL.path, contents: nil) else {
            throw XcodeGuideError.unavailable("Unable to create export diagnostic file.")
        }
        let log = try FileHandle(forWritingTo: logURL)
        defer {
            try? log.close()
            try? FileManager.default.removeItem(at: logURL)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["agent", "skills", "export", "--output-dir", directory.path]
        var environment = ProcessInfo.processInfo.environment
        environment["DEVELOPER_DIR"] = source.developerDirectory.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = log
        try process.run()
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        do {
            while process.isRunning {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else {
                    throw XcodeGuideError.unavailable("Apple guide export timed out after \(timeoutMs)ms.")
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        } catch {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw error
        }
        guard process.terminationStatus == 0 else {
            let reader = try FileHandle(forReadingFrom: logURL)
            defer { try? reader.close() }
            let diagnostic = String(decoding: try reader.read(upToCount: 4096) ?? Data(), as: UTF8.self)
            throw XcodeGuideError.unavailable("This Xcode could not export guides (exit \(process.terminationStatus)): \(diagnostic)")
        }
    }
}
