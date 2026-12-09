import Foundation
import MCP
import Testing
@testable import MCPServiceCore

private actor GuideFixture {
    var source = XcodeGuideSource(serverName: "xcode", developerDirectory: URL(fileURLWithPath: "/fixture/Xcode/Contents/Developer"), xcodeVersion: "27.2", xcodeBuild: "27B52")
    var exports = 0
    var fail = false

    func current(_ name: String?) throws -> XcodeGuideSource {
        if let name, name != source.serverName { throw XcodeGuideError.unavailable("Unknown server") }
        return source
    }
    func changeBuild(_ build: String) {
        source = XcodeGuideSource(serverName: source.serverName, developerDirectory: source.developerDirectory, xcodeVersion: source.xcodeVersion, xcodeBuild: build)
    }
    func setFailure(_ value: Bool) { fail = value }
    func export(_ source: XcodeGuideSource, _ destination: URL) async throws {
        exports += 1
        try await Task.sleep(for: .milliseconds(30))
        let guide = destination.appendingPathComponent("xctrace/references")
        try FileManager.default.createDirectory(at: guide, withIntermediateDirectories: true)
        try Data("---\nname: xctrace\ndescription: |\n  Performance guidance\n  from Apple.\n---\n# Trace\n".utf8)
            .write(to: destination.appendingPathComponent("xctrace/SKILL.md"))
        try Data("甲乙🙂\(source.xcodeBuild)".utf8).write(to: guide.appendingPathComponent("overview.md"))
        if fail { throw XcodeGuideError.unavailable("Fixture export failure") }
    }
}

@Suite("Xcode Guide Store Tests")
struct XcodeGuideStoreTests {
    private func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("XcodeGuideTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func store(_ fixture: GuideFixture, root: URL) -> XcodeGuideStore {
        XcodeGuideStore(cacheRoot: root, sourceProvider: { try await fixture.current($0) }, exporter: { try await fixture.export($0, $1) })
    }

    @Test("Concurrent sessions share one export and reuse the completed disk cache")
    func coalescesExports() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = GuideFixture()
        let store = store(fixture, root: root)
        try await withThrowingTaskGroup(of: XcodeGuideList.self) { group in
            for _ in 0..<10 { group.addTask { try await store.list() } }
            for try await result in group {
                #expect(result.guides.count == 1)
                #expect(result.guides[0].description == "Performance guidance from Apple.")
                #expect(result.guides[0].files == ["SKILL.md", "references/overview.md"])
            }
        }
        #expect(await fixture.exports == 1)
        _ = try await self.store(fixture, root: root).list()
        #expect(await fixture.exports == 1)
    }

    @Test("Reads Unicode ranges without splitting characters and rejects a changed expected build")
    func paginatesAndPinsBuild() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = GuideFixture()
        let store = store(fixture, root: root)
        let first = try await store.read(name: "xctrace", path: "references/overview.md", expectedBuild: "27B52", limit: 3)
        #expect(first.content == "甲乙🙂")
        #expect(first.nextOffset == 3)
        let rest = try await store.read(name: "xctrace", path: "references/overview.md", offset: 3)
        #expect(rest.content == "27B52")
        #expect(rest.nextOffset == nil)
        await fixture.changeBuild("27C1")
        await #expect(throws: (any Error).self) {
            try await store.read(name: "xctrace", expectedBuild: "27B52")
        }
        #expect(await fixture.exports == 1)
        #expect(try await store.list().xcodeBuild == "27C1")
        #expect(await fixture.exports == 2)
    }

    @Test("Failed export never falls back to the previous build and leaves no staging directory")
    func failedExportIsNotPublished() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = GuideFixture()
        let store = store(fixture, root: root)
        _ = try await store.list()
        await fixture.changeBuild("27C1")
        await fixture.setFailure(true)
        await #expect(throws: (any Error).self) { try await store.list() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 1)
        await fixture.setFailure(false)
        #expect(try await store.list().xcodeBuild == "27C1")
    }

    @Test("Xcode change during export discards the generated content")
    func changeDuringExport() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = GuideFixture()
        let store = XcodeGuideStore(cacheRoot: root, sourceProvider: { try await fixture.current($0) }, exporter: { source, destination in
            try await fixture.export(source, destination)
            await fixture.changeBuild("27C1")
        })
        await #expect(throws: (any Error).self) { try await store.list() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test("Service shutdown cancels an in-flight export and rejects new reads")
    func shutdownCancelsExport() async throws {
        actor Started {
            var value = false
            func mark() { value = true }
        }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = GuideFixture()
        let started = Started()
        let store = XcodeGuideStore(cacheRoot: root, sourceProvider: { try await fixture.current($0) }, exporter: { _, _ in
            await started.mark()
            try await Task.sleep(for: .seconds(60))
        })
        let listing = Task { try await store.list() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await started.value) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        await store.shutdown()
        await #expect(throws: (any Error).self) { try await listing.value }
        await #expect(throws: (any Error).self) { try await store.list() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test("Rejects traversal and absolute paths before exporting", arguments: ["../secret", "/etc/passwd", "references/../../secret", "references\\secret", "references//file"])
    func rejectsPaths(path: String) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = GuideFixture()
        let store = store(fixture, root: root)
        await #expect(throws: (any Error).self) { try await store.read(name: "xctrace", path: path) }
        #expect(await fixture.exports == 0)
    }

    @Test("Rejects symbolic links in an export")
    func rejectsSymlink() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = GuideFixture()
        let store = XcodeGuideStore(cacheRoot: root, sourceProvider: { try await fixture.current($0) }, exporter: { source, destination in
            try await fixture.export(source, destination)
            try FileManager.default.createSymbolicLink(at: destination.appendingPathComponent("xctrace/references/link.md"), withDestinationURL: URL(fileURLWithPath: "/etc/passwd"))
        })
        await #expect(throws: (any Error).self) { try await store.list() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test("Tool errors remain explicit and unrelated names are not intercepted")
    func toolRouting() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(GuideFixture(), root: root)
        #expect(await XcodeGuideTools.call(name: "BuildProject", arguments: nil, store: store) == nil)
        for args: [String: Value] in [["name": "xctrace", "limit": "oops"], ["name": "xctrace", "limit": 16001], ["name": "xctrace", "unknown": true], [:]] {
            let result = await XcodeGuideTools.call(name: XcodeGuideTools.readName, arguments: args, store: store)
            #expect(result?.isError == true)
        }
        let result = await XcodeGuideTools.call(name: XcodeGuideTools.listName, arguments: nil, store: store)
        #expect(result?.isError == false)
        #expect(result?.structuredContent != nil)
    }

    @Test("Parses Apple's current quoted and block summary formats")
    func frontmatter() {
        #expect(XcodeGuideStore.summary("---\ndescription: \"Use \\\"SwiftUI\\\"\"\n---\n") == "Use \"SwiftUI\"")
        #expect(XcodeGuideStore.summary("---\nwhen_to_use: |\n  Work with C\n  bounds safety\nname: c\n---\n") == "Work with C bounds safety")
    }

    @Test("Binding selection never silently picks among multiple Xcodes or an explicit PID")
    func verifiesBinding() throws {
        let launch = ResolvedServerLaunch(command: "xcrun", args: ["mcpbridge"], environment: [:], metadata: ["xcodePath": "/Xcode.app", "xcodeBuild": "27B52", "xcodeConnection": "headless-mcp-server"])
        #expect(throws: (any Error).self) { try XcodeGuideSource.selectLaunch(["one": launch, "two": launch], serverName: nil) }
        #expect(try XcodeGuideSource.selectLaunch(["one": launch, "two": launch], serverName: "two").0 == "two")
        let runtime = XcodeRuntime(applicationURL: URL(fileURLWithPath: "/Xcode.app"), developerDirectoryURL: URL(fileURLWithPath: "/Xcode.app/Contents/Developer"), version: "27.2", buildVersion: "27B52", mode: .headlessCapable, selectionSource: .explicitEnvironment)
        #expect(try XcodeGuideSource.verified(serverName: "one", launch: launch, runtime: runtime).xcodeBuild == "27B52")
        for connection in ["running-xcode-explicit", "headless-mcp-server"] {
            let invalid = ResolvedServerLaunch(command: "xcrun", args: ["mcpbridge"], environment: [:], metadata: ["xcodePath": "/Xcode.app", "xcodeBuild": connection == "running-xcode-explicit" ? "27B52" : "27B48", "xcodeConnection": connection])
            #expect(throws: (any Error).self) { try XcodeGuideSource.verified(serverName: "one", launch: invalid, runtime: runtime) }
        }
    }
}
