import Foundation

/// Saves one Markdown document per note in a user-selected directory.
final class MarkdownStore: NotePersistence {
    let directory: URL

    private struct SavedFile {
        let url: URL
        var contents: String
    }

    private var files: [String: SavedFile] = [:]

    init(directory: URL) {
        self.directory = directory.standardizedFileURL.resolvingSymlinksInPath()
    }

    func load() throws -> [Note] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: .skipsHiddenFiles
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        var loaded: [Note] = []
        var found: [String: SavedFile] = [:]
        for url in urls where url.pathExtension.lowercased() == "md" {
            guard try isRegularFile(url) else { continue }
            let data = try Data(contentsOf: url)
            guard let contents = String(data: data, encoding: .utf8) else { continue }
            let parsed = NoteDocument.parse(contents, fallbackTitle: "")
            guard parsed.hasIdentity else { continue }
            let note = parsed.note
            guard NoteColor.all.indices.contains(note.color) else { throw PersistenceError.invalidColor }
            guard found[note.id] == nil else { throw MarkdownStorageError.conflictingNote(url.lastPathComponent) }
            found[note.id] = SavedFile(url: url, contents: contents)
            loaded.append(note)
        }
        files = found
        return loaded
    }

    /// Copy notes into a new directory before the app switches its active store.
    /// Files already in the directory are left in place.
    func importNotes(_ notes: [Note]) throws -> [Note] {
        let existing = try load()
        guard FileManager.default.isWritableFile(atPath: directory.path) else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: directory.path])
        }
        let existingByID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        for note in notes {
            if let saved = existingByID[note.id], NoteDocument.render(saved) != NoteDocument.render(note),
               let file = files[note.id] {
                throw MarkdownStorageError.conflictingNote(file.url.lastPathComponent)
            }
        }
        for note in notes where existingByID[note.id] == nil {
            try upsert(note)
        }
        let imported = Set(notes.map(\.id))
        return notes + existing.filter { !imported.contains($0.id) }
    }

    func upsert(_ note: Note) throws {
        guard NoteColor.all.indices.contains(note.color) else { throw PersistenceError.invalidColor }
        let contents = NoteDocument.render(note)
        if var file = files[note.id] {
            try verifyUnchanged(file)
            if contents != file.contents {
                try contents.write(to: file.url, atomically: true, encoding: .utf8)
                file.contents = contents
                files[note.id] = file
            }
        } else {
            var used = Set<String>()
            let url = try Transfer.writeUniqueFile(
                contents, named: Self.baseName(for: note), ext: "md", directory: directory, used: &used
            )
            files[note.id] = SavedFile(url: url, contents: contents)
        }
    }

    func delete(id: String) throws {
        guard let file = files[id] else { return }
        try verifyUnchanged(file)
        try FileManager.default.removeItem(at: file.url)
        files.removeValue(forKey: id)
    }

    private func verifyUnchanged(_ file: SavedFile) throws {
        let url = URL(fileURLWithPath: file.url.path)
        guard try isRegularFile(url),
              try String(contentsOf: url, encoding: .utf8) == file.contents else {
            throw MarkdownStorageError.fileChanged(file.url.lastPathComponent)
        }
    }

    private func isRegularFile(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private static func baseName(for note: Note) -> String {
        let title = (note.hasCustomTitle ? note.title : Note.derivedTitle(from: note.body))
            .components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters))
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var capped = ""
        for character in title {
            let next = String(character)
            if capped.utf8.count + next.utf8.count > 180 { break }
            capped += next
        }
        return capped.isEmpty || capped.hasPrefix(".") ? "note-" + UUID().uuidString.prefix(8) : capped
    }
}

private enum MarkdownStorageError: LocalizedError {
    case conflictingNote(String)
    case fileChanged(String)

    var errorDescription: String? {
        switch self {
        case .conflictingNote(let name): L10n.format("settings.storage.conflict", name)
        case .fileChanged(let name): L10n.format("settings.storage.file_changed", name)
        }
    }
}
