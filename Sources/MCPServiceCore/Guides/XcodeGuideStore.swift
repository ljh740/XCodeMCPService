import CryptoKit
import Foundation

struct XcodeGuideSource: Sendable, Equatable {
    let serverName: String
    let developerDirectory: URL
    let xcodeVersion: String
    let xcodeBuild: String

    static func selectLaunch(_ launches: [String: ResolvedServerLaunch], serverName: String?) throws -> (String, ResolvedServerLaunch) {
        let candidates = launches.filter { $0.value.metadata["xcodePath"] != nil && $0.value.metadata["xcodeConnection"] != "lldb-mcp" }
        if let serverName {
            guard let launch = candidates[serverName] else { throw XcodeGuideError.unavailable("No active Xcode bridge named \(serverName).") }
            return (serverName, launch)
        }
        guard candidates.count == 1, let candidate = candidates.first else {
            throw XcodeGuideError.unavailable("Expected one active Xcode bridge. Specify serverName when multiple are active. Available: \(candidates.keys.sorted().joined(separator: ", ")).")
        }
        return (candidate.key, candidate.value)
    }

    static func verified(serverName: String, launch: ResolvedServerLaunch, runtime: XcodeRuntime) throws -> XcodeGuideSource {
        guard launch.metadata["xcodeConnection"] != "running-xcode-explicit" else {
            throw XcodeGuideError.unavailable("Cannot verify the Xcode build behind an explicit MCP_XCODE_PID; guide export is unavailable for this binding.")
        }
        guard runtime.buildVersion != "unknown", launch.metadata["xcodeBuild"] == runtime.buildVersion else {
            throw XcodeGuideError.unavailable("Xcode build changed or is unknown. Reconnect the downstream Xcode server before reading guides.")
        }
        return XcodeGuideSource(
            serverName: serverName, developerDirectory: runtime.developerDirectoryURL,
            xcodeVersion: runtime.version, xcodeBuild: runtime.buildVersion
        )
    }

    var cacheKey: String {
        let identity = developerDirectory.standardizedFileURL.resolvingSymlinksInPath().path + "\n" + xcodeBuild
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

enum XcodeGuideError: Error, LocalizedError {
    case unavailable(String)
    var errorDescription: String? {
        switch self { case .unavailable(let message): return message }
    }
}

struct XcodeGuideDescription: Codable, Sendable {
    let name: String
    let description: String
    let files: [String]
}

struct XcodeGuideList: Codable, Sendable {
    let serverName: String
    let xcodeVersion: String
    let xcodeBuild: String
    let developerDirectory: String
    let guides: [XcodeGuideDescription]
}

struct XcodeGuideRead: Codable, Sendable {
    let serverName: String
    let xcodeBuild: String
    let developerDirectory: String
    let name: String
    let path: String
    let content: String
    let offset: Int
    let nextOffset: Int?
    let totalCharacters: Int
    let notice: String
}

/// 所有 HTTP 会话共享一份缓存。导出成功且版本复核通过后才发布，读取始终限定在缓存内。
actor XcodeGuideStore {
    typealias SourceProvider = @Sendable (String?) async throws -> XcodeGuideSource
    typealias Exporter = @Sendable (XcodeGuideSource, URL) async throws -> Void

    private struct Snapshot: Sendable {
        let key: String
        let directory: URL
        let guides: [XcodeGuideDescription]
    }

    private let sourceProvider: SourceProvider
    private let exporter: Exporter
    private let cacheRoot: URL
    private var cached: Snapshot?
    private var stopped = false
    private var pending: (id: UUID, task: Task<Snapshot, any Error>)?
    private static let maxFileBytes = 2 * 1024 * 1024

    init(
        cacheRoot: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XCodeMCPService/Guides", isDirectory: true),
        sourceProvider: @escaping SourceProvider,
        exporter: @escaping Exporter = { source, directory in
            try await XcodeGuideExporter.export(source: source, to: directory)
        }
    ) {
        self.cacheRoot = cacheRoot
        self.sourceProvider = sourceProvider
        self.exporter = exporter
    }

    func shutdown() async {
        stopped = true
        if let pending {
            pending.task.cancel()
            _ = await pending.task.result
        }
        pending = nil
        cached = nil
    }

    func list(serverName: String? = nil) async throws -> XcodeGuideList {
        let source = try await sourceProvider(serverName)
        let snapshot = try await snapshot(for: source)
        try await validateCurrent(source)
        return XcodeGuideList(
            serverName: source.serverName, xcodeVersion: source.xcodeVersion,
            xcodeBuild: source.xcodeBuild, developerDirectory: source.developerDirectory.path,
            guides: snapshot.guides
        )
    }

    func read(
        name: String, path: String = "SKILL.md", serverName: String? = nil,
        expectedBuild: String? = nil, offset: Int = 0, limit: Int = 8000
    ) async throws -> XcodeGuideRead {
        guard Self.validComponent(name), Self.validRelativePath(path), offset >= 0, (1...16000).contains(limit) else {
            throw XcodeGuideError.unavailable("Invalid guide/path or range. Use a relative path, offset >= 0 and limit 1...16000.")
        }
        let source = try await sourceProvider(serverName)
        if let expectedBuild, expectedBuild != source.xcodeBuild {
            throw XcodeGuideError.unavailable("Xcode build changed to \(source.xcodeBuild). Call xcode_guides_list again.")
        }
        let snapshot = try await snapshot(for: source)
        try await validateCurrent(source)
        guard let guide = snapshot.guides.first(where: { $0.name == name }), guide.files.contains(path) else {
            throw XcodeGuideError.unavailable("Guide file not found. Call xcode_guides_list to discover available files.")
        }
        let root = snapshot.directory.resolvingSymlinksInPath()
        let file = root.appendingPathComponent(name).appendingPathComponent(path).resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/") else {
            throw XcodeGuideError.unavailable("Guide path escapes the exported directory.")
        }
        let text = try Self.readText(file)
        let characters = Array(text)
        guard offset <= characters.count else { throw XcodeGuideError.unavailable("Offset exceeds the file length.") }
        let end = min(characters.count, offset + limit)
        return XcodeGuideRead(
            serverName: source.serverName, xcodeBuild: source.xcodeBuild,
            developerDirectory: source.developerDirectory.path, name: name, path: path,
            content: String(characters[offset..<end]), offset: offset,
            nextOffset: end < characters.count ? end : nil, totalCharacters: characters.count,
            notice: "Apple guide content. Relative references use this guide name and path. Scripts are readable text only; this service does not execute them."
        )
    }

    private func validateCurrent(_ source: XcodeGuideSource) async throws {
        try Task.checkCancellation()
        guard !stopped else { throw XcodeGuideError.unavailable("Guide service is stopped.") }
        let current = try await sourceProvider(source.serverName)
        guard !stopped, current == source else {
            throw XcodeGuideError.unavailable("Xcode changed while loading guides. Call xcode_guides_list again.")
        }
    }

    private func snapshot(for source: XcodeGuideSource) async throws -> Snapshot {
        // 不同版本的导出也串行处理，避免并发任务覆盖最新缓存或重复启动子进程。
        while let pending {
            do {
                let result = try await pending.task.value
                if self.pending?.id == pending.id { cached = result }
            } catch {
                if self.pending?.id == pending.id { self.pending = nil }
                throw error
            }
            if self.pending?.id == pending.id { self.pending = nil }
        }
        try Task.checkCancellation()
        guard !stopped else { throw XcodeGuideError.unavailable("Guide service is stopped.") }
        if let cached, cached.key == source.cacheKey { return cached }
        let root = cacheRoot
        let exporter = self.exporter
        let provider = sourceProvider
        let id = UUID()
        let task = Task<Snapshot, any Error> {
            let manager = FileManager.default
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let directory = root.appendingPathComponent(source.cacheKey, isDirectory: true)
            let marker = directory.appendingPathComponent(".complete")
            if (try? String(contentsOf: marker, encoding: .utf8)) == source.cacheKey {
                return Snapshot(key: source.cacheKey, directory: directory, guides: try Self.catalog(directory))
            }
            let staging = root.appendingPathComponent(".export-\(UUID().uuidString)", isDirectory: true)
            defer { try? manager.removeItem(at: staging) }
            try await exporter(source, staging)
            try Task.checkCancellation()
            let guides = try Self.catalog(staging)
            guard try await provider(source.serverName) == source else {
                throw XcodeGuideError.unavailable("Xcode changed during export; the incomplete cache was discarded.")
            }
            try Task.checkCancellation()
            try Data(source.cacheKey.utf8).write(to: staging.appendingPathComponent(".complete"), options: .atomic)
            do {
                try manager.moveItem(at: staging, to: directory)
            } catch {
                // 另一服务进程可能已经发布相同版本，不覆盖正在被读取的完整目录。
                guard (try? String(contentsOf: marker, encoding: .utf8)) == source.cacheKey else { throw error }
                return Snapshot(key: source.cacheKey, directory: directory, guides: try Self.catalog(directory))
            }
            return Snapshot(key: source.cacheKey, directory: directory, guides: guides)
        }
        pending = (id, task)
        do {
            let result = try await task.value
            if pending?.id == id {
                cached = result
                pending = nil
            }
            return result
        } catch {
            if pending?.id == id { pending = nil }
            throw error
        }
    }

    private static func catalog(_ directory: URL) throws -> [XcodeGuideDescription] {
        let manager = FileManager.default
        let directories = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
        guard directories.count <= 128 else { throw XcodeGuideError.unavailable("Too many exported guide directories.") }
        var guides: [XcodeGuideDescription] = []
        for guide in directories.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let attributes = try guide.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard attributes.isSymbolicLink != true else { throw XcodeGuideError.unavailable("Symbolic links are not supported in exported guides.") }
            guard attributes.isDirectory == true, validComponent(guide.lastPathComponent) else { continue }
            let skill = guide.appendingPathComponent("SKILL.md")
            guard manager.fileExists(atPath: skill.path) else { continue }
            var files: [String] = []
            guard let walker = manager.enumerator(at: guide, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: .skipsHiddenFiles) else {
                throw XcodeGuideError.unavailable("Unable to enumerate guide files.")
            }
            for case let file as URL in walker {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isSymbolicLink != true else { throw XcodeGuideError.unavailable("Symbolic links are not supported in exported guides.") }
                if values.isRegularFile == true { files.append(String(file.path.dropFirst(guide.path.count + 1))) }
                guard files.count <= 2048 else { throw XcodeGuideError.unavailable("Too many files in guide.") }
            }
            guides.append(XcodeGuideDescription(name: guide.lastPathComponent, description: summary(try readText(skill)), files: files.sorted()))
        }
        guard !guides.isEmpty else { throw XcodeGuideError.unavailable("This Xcode exported no readable guides.") }
        return guides
    }

    private static func readText(_ file: URL) throws -> String {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= maxFileBytes else {
            throw XcodeGuideError.unavailable("Only regular text files up to 2 MiB can be read.")
        }
        return try String(contentsOf: file, encoding: .utf8)
    }

    /// 只提取 Apple 当前导出格式的摘要字段，正文保持原样，不解释其它 YAML 元数据。
    static func summary(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return "Read SKILL.md for usage guidance." }
        for key in ["description:", "when_to_use:"] {
            guard let index = lines[1..<end].firstIndex(where: { $0.hasPrefix(key) }) else { continue }
            var value = String(lines[index].dropFirst(key.count)).trimmingCharacters(in: .whitespaces)
            if ["|", ">", "|-", ">-", ""].contains(value) {
                value = lines[(index + 1)..<end].prefix(while: { $0.isEmpty || $0.first?.isWhitespace == true })
                    .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            } else if let decoded = try? JSONDecoder().decode(String.self, from: Data(value.utf8)) {
                value = decoded
            } else if value.hasPrefix("'"), value.hasSuffix("'") {
                value = String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
            }
            if !value.isEmpty { return String(value.prefix(1200)) }
        }
        return "Read SKILL.md for usage guidance."
    }

    private static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    private static func validRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { validComponent(String($0)) }
    }
}
