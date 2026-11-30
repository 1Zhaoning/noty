import Foundation

enum MarkdownStoreTests {
    typealias Check = (Bool, String) -> Void

    static func run(check: Check) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("noty-markdown-tests-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            try testMoveAndReopen(root, check)
            try testExternalChanges(root, check)
        } catch {
            check(false, "Markdown storage test failed: \(error)")
        }
    }

    private static func testMoveAndReopen(_ root: URL, _ check: Check) throws {
        let folder = root.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let foreignFile = folder.appendingPathComponent("Shopping.md")
        try "Existing file".write(to: foreignFile, atomically: true, encoding: .utf8)

        let database = Store(dbURL: root.appendingPathComponent("notes.db"),
                             keyURL: root.appendingPathComponent("note.key"))
        let model = NoteStore(store: database, seedWelcome: false, onError: { _ in })
        let note = model.create(body: "Old text", title: "Shopping", color: 3)
        model.updateBody(id: note.id, body: Tasks.openPrefix + "milk")
        _ = try model.useMarkdownFolder(folder)
        let file = folder.appendingPathComponent("Shopping-2.md")
        let contents = try String(contentsOf: file, encoding: .utf8)
        check(contents.contains("- [ ] milk"), "switching stores must include pending edits as Markdown")
        let foreign = try String(contentsOf: foreignFile, encoding: .utf8)
        check(foreign == "Existing file", "an unrelated document with the same title must survive")

        model.setArchived(id: note.id, true)
        model.togglePin(id: note.id)
        model.updateTitle(id: note.id, title: "Next week")
        check(model.flushAll(), "edits should save to the chosen directory")
        let reopened = NoteStore(store: MarkdownStore(directory: folder), seedWelcome: false, onError: { _ in })
        check(reopened.notes.count == 1, "only Noty Markdown files should be opened as notes")
        check(reopened.notes.first?.id == note.id && reopened.notes.first?.title == "Next week"
              && reopened.notes.first?.archived == true && reopened.notes.first?.pinned == true
              && reopened.notes.first?.color == 3, "stored Markdown must preserve note identity and settings")

        let cancelled = model.delete(id: note.id) { candidate in
            check(candidate.id == note.id, "confirmation must identify the selected note")
            return false
        }
        check(!cancelled && model.note(id: note.id) != nil, "cancel must leave the note open and available")
        check(FileManager.default.fileExists(atPath: file.path), "cancel must keep the Markdown file")
        let deleted = model.delete(id: note.id) { _ in true }
        check(deleted && model.note(id: note.id) == nil, "confirm must remove the note from the model")
        check(!FileManager.default.fileExists(atPath: file.path), "deleting a note should remove its Markdown file")
        let remaining = try MarkdownStore(directory: folder).load()
        check(remaining.isEmpty, "the deleted note must stay gone after reopening the folder")
        let legacy = try database.load()
        check(legacy.first?.body == "Old text", "copying notes must preserve the original database")
    }

    private static func testExternalChanges(_ root: URL, _ check: Check) throws {
        let folder = root.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let markdown = MarkdownStore(directory: folder)
        var note = Note()
        note.title = "Original"
        note.body = "Saved"
        try markdown.upsert(note)
        let file = folder.appendingPathComponent("Original.md")
        note.body = "Edited outside Noty"
        try NoteDocument.render(note).write(to: file, atomically: true, encoding: .utf8)
        do {
            try markdown.delete(id: note.id)
            check(false, "an externally modified note must not be silently deleted")
        } catch {
            let reopened = try MarkdownStore(directory: folder).load()
            check(reopened.first?.body == "Edited outside Noty", "disk edits must be retained and read on reopen")
        }

        note.body = "Different copy"
        do {
            _ = try MarkdownStore(directory: folder).importNotes([note])
            check(false, "choosing a folder must report a different version of the same note")
        } catch {
            let reopened = try MarkdownStore(directory: folder).load()
            check(reopened.first?.body == "Edited outside Noty", "folder selection must preserve the existing version")
        }
    }
}
