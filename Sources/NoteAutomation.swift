import CryptoKit
import Foundation

enum NoteTool: String, CaseIterable, Codable {
    case search = "search_notes"
    case get = "get_note"
    case create = "create_note"
    case update = "update_note"
    case append = "append_note"

    var readOnly: Bool { self == .search || self == .get }
}

struct NoteToolArguments: Codable {
    var query: String?
    var limit: Int?
    var id: String?
    var revision: String?
    var title: String?
    var body: String?
}

struct NoteToolRequest: Codable {
    let tool: NoteTool
    let arguments: NoteToolArguments
}

struct NoteSummary: Encodable {
    let id: String
    let title: String
    let archived: Bool

    init(_ note: Note) {
        id = note.id
        title = note.displayTitle
        archived = note.archived
    }
}

struct NoteToolResult: Encodable {
    var matches: [NoteSummary]?
    var hasMore: Bool?
    var note: NoteSummary?
    var body: String?
    var revision: String?
    var error: String?

    static func current(_ note: Note) -> Self {
        Self(note: NoteSummary(note), body: Tasks.toMarkdown(note.body), revision: token(for: note))
    }

    static func token(for note: Note) -> String {
        var hash = SHA256()
        hash.update(data: Data("\(note.title.utf8.count):\(note.title)".utf8))
        hash.update(data: Data(note.body.utf8))
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct NoteToolError: LocalizedError {
    let message: String

    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
