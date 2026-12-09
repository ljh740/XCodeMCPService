import Foundation
import MCP

enum XcodeGuideTools {
    static let listName = "xcode_guides_list"
    static let readName = "xcode_guides_read"

    static func advertisedTools() -> [Tool] {
        let server: Value = ["type": "string", "description": "Configured downstream server name; required if more than one Xcode server is active."]
        return [
            Tool(
                name: listName, title: "List Apple Xcode Guides",
                description: "Discover Apple-authored guidance for SwiftUI, App Intents, performance/xctrace, testing, device interaction, and other Xcode topics. Lists guide summaries and reference paths from the Xcode bound to this service. Read the matching SKILL.md and references using xcode_guides_read before applying the guidance. Does not install native client skills.",
                inputSchema: ["type": "object", "properties": ["serverName": server], "additionalProperties": false],
                annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
            Tool(
                name: readName, title: "Read Apple Xcode Guide",
                description: "Read an exported Apple guide or its relative reference file. Scripts are text only and are never executed. Use expectedBuild from xcode_guides_list to reject version changes. offset/limit count Unicode characters; follow nextOffset until absent for the complete file.",
                inputSchema: [
                    "type": "object", "properties": [
                        "name": ["type": "string", "description": "Guide name from xcode_guides_list."],
                        "path": ["type": "string", "description": "File path relative to this guide directory.", "default": "SKILL.md"],
                        "serverName": server,
                        "expectedBuild": ["type": "string", "description": "Xcode build returned by xcode_guides_list."],
                        "offset": ["type": "integer", "minimum": 0, "default": 0],
                        "limit": ["type": "integer", "minimum": 1, "maximum": 16000, "default": 8000],
                    ], "required": ["name"], "additionalProperties": false,
                ],
                annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
        ]
    }

    static func call(name: String, arguments: [String: Value]?, store: XcodeGuideStore) async -> CallTool.Result? {
        guard name == listName || name == readName else { return nil }
        do {
            let args = arguments ?? [:]
            let allowed: Set<String> = name == listName ? ["serverName"] : ["serverName", "name", "path", "expectedBuild", "offset", "limit"]
            guard Set(args.keys).isSubset(of: allowed) else { throw XcodeGuideError.unavailable("Unknown guide tool argument.") }
            let server = try string("serverName", in: args)
            if name == listName { return try result(await store.list(serverName: server)) }
            guard let guide = try string("name", in: args), !guide.isEmpty else { throw XcodeGuideError.unavailable("A guide name is required.") }
            return try result(await store.read(
                name: guide, path: string("path", in: args) ?? "SKILL.md", serverName: server,
                expectedBuild: string("expectedBuild", in: args),
                offset: integer("offset", in: args) ?? 0, limit: integer("limit", in: args) ?? 8000
            ))
        } catch {
            return CallTool.Result(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    private static func string(_ key: String, in args: [String: Value]) throws -> String? {
        guard let value = args[key] else { return nil }
        guard let string = value.stringValue else { throw XcodeGuideError.unavailable("\(key) must be a string.") }
        return string
    }

    private static func integer(_ key: String, in args: [String: Value]) throws -> Int? {
        guard let value = args[key] else { return nil }
        guard let integer = value.intValue else { throw XcodeGuideError.unavailable("\(key) must be an integer.") }
        return integer
    }

    private static func result<T: Encodable>(_ payload: T) throws -> CallTool.Result {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)
        return try CallTool.Result(
            content: [.text(text: String(decoding: data, as: UTF8.self), annotations: nil, _meta: nil)],
            structuredContent: try JSONDecoder().decode(Value.self, from: data), isError: false
        )
    }
}
