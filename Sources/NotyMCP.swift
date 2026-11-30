import Foundation

enum NotyMCP {
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    static func run() {
        while let line = readLine() {
            let reply: [String: Any]?
            if let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) {
                reply = respond(to: request)
            } else {
                reply = rpcError(-32700, "Invalid JSON.")
            }
            if let reply, var encoded = try? JSONSerialization.data(withJSONObject: reply) {
                encoded.append(0x0a)
                do { try FileHandle.standardOutput.write(contentsOf: encoded) }
                catch { return }
            }
        }
    }

    private static func respond(to message: Any) -> [String: Any]? {
        guard let request = message as? [String: Any], request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String else {
            return rpcError(-32600, "Invalid JSON-RPC request.")
        }
        // Lifecycle and cancellation notifications do not receive replies.
        guard let id = request["id"] else { return nil }
        let params = request["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            result = [
                "protocolVersion": versions.contains(requested) ? requested : versions[0],
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "noty", "version": "1.0.0"],
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": NoteTool.allCases.map(toolDefinition)]
        case "tools/call":
            guard let name = params["name"] as? String, let tool = NoteTool(rawValue: name),
                  params["arguments"] == nil || params["arguments"] is [String: Any] else {
                return rpcError(-32602, "Unknown tool or invalid arguments.", id: id)
            }
            do {
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                let encoded = try JSONSerialization.data(withJSONObject: arguments)
                let args = try JSONDecoder().decode(NoteToolArguments.self, from: encoded)
                let response = try LocalNoteChannel.call(NoteToolRequest(tool: tool, arguments: args))
                guard let object = try JSONSerialization.jsonObject(with: response) as? [String: Any] else {
                    throw NoteToolError("Noty returned an invalid response.")
                }
                if let message = object["error"] as? String {
                    result = toolResult(message, isError: true)
                } else {
                    result = toolResult(String(decoding: response, as: UTF8.self), isError: false)
                }
            } catch {
                result = toolResult(error.localizedDescription, isError: true)
            }
        default:
            return rpcError(-32601, "Method not found.", id: id)
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func rpcError(_ code: Int, _ message: String, id: Any = NSNull()) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private static func toolResult(_ text: String, isError: Bool) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }

    private static func toolDefinition(_ tool: NoteTool) -> [String: Any] {
        func string(_ description: String) -> [String: String] {
            ["type": "string", "description": description]
        }
        let id = string("The Noty note ID returned by search_notes.")
        let title = string("A single-line title. An empty title derives it from the body.")
        let body = string("Markdown text. Supports task list syntax.")
        let description: String
        let properties: [String: Any]
        let required: [String]

        switch tool {
        case .search:
            description = "Find Noty notes by title or text, including archived notes. Returns note IDs."
            properties = ["query": string("Search text. An empty query lists recent notes."),
                          "limit": ["type": "integer", "minimum": 1, "maximum": 50, "default": 20]]
            required = []
        case .get:
            description = "Read a Noty note by ID. Returns its Markdown and current revision."
            properties = ["id": id]
            required = ["id"]
        case .create:
            description = "Create a new Noty note."
            properties = ["title": title, "body": body]
            required = ["body"]
        case .update:
            description = "Replace a Noty note's title, Markdown body, or both. Read its current revision first."
            properties = ["id": id, "revision": string("The revision returned by get_note."),
                          "title": title, "body": body]
            required = ["id", "revision"]
        case .append:
            description = "Append Markdown on a new line to the latest body of a Noty note by ID."
            properties = ["id": id, "body": body]
            required = ["id", "body"]
        }
        return ["name": tool.rawValue, "description": description,
                "inputSchema": ["type": "object", "properties": properties,
                                "required": required, "additionalProperties": false],
                "annotations": ["readOnlyHint": tool.readOnly, "destructiveHint": tool == .update,
                                "openWorldHint": false]]
    }
}
