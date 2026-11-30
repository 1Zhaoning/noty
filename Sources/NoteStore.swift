import Foundation
import Combine
import AppKit

/// The shared text changes immediately; writes to storage are debounced.
/// Failed writes remain dirty and are retried before the app can quit.
final class NoteStore: ObservableObject {
    static let shared: NoteStore = {
        if let folder = Settings.markdownFolder {
            return NoteStore(store: MarkdownStore(directory: folder), seedWelcome: false)
        }
        let model = NoteStore()
        if model.writable { model.removeOrphanedImages() }
        return model
    }()

    @Published private(set) var notes: [Note] = []

    private var store: any NotePersistence
    @Published private(set) var unsavedIDs = Set<String>()
    @Published private(set) var lastError: String?
    private var saveWork: [String: DispatchWorkItem] = [:]
    private var writable = true
    private let onError: (Error) -> Void
    private var isConfirmingDeletion = false

    init(store: any NotePersistence = Store(), seedWelcome: Bool = true,
         onError: @escaping (Error) -> Void = NoteStore.showError) {
        self.store = store
        self.onError = onError
        do {
            notes = try store.load()
            if notes.isEmpty && seedWelcome { seedWelcomeNote() }
        } catch {
            writable = false
            report(error)
        }
    }

    static func showError(_ error: Error) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = L10n.text("storage.error_title")
            alert.informativeText = error.localizedDescription + "\n\n" + L10n.text("storage.error_help")
            alert.alertStyle = .warning
            NSApp.activate()
            alert.runModal()
        }
    }

    private func report(_ error: Error) {
        let message = error.localizedDescription
        guard lastError != message else { return }
        lastError = message
        onError(error)
    }

    @discardableResult
    private func persist(_ note: Note) -> Bool {
        saveWork.removeValue(forKey: note.id)?.cancel()
        do {
            try store.upsert(note)
            unsavedIDs.remove(note.id)
            if unsavedIDs.isEmpty { lastError = nil }
            return true
        } catch {
            unsavedIDs.insert(note.id)
            report(error)
            return false
        }
    }

    private func scheduleSave(id: String) {
        unsavedIDs.insert(id)
        saveWork[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush(id: id) }
        saveWork[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// Always saves the current shared value, never a window's older copy.
    @discardableResult
    func flush(id: String) -> Bool {
        guard unsavedIDs.contains(id), let note = note(id: id) else { return true }
        return persist(note)
    }

    @discardableResult
    func flushAll() -> Bool {
        for id in Array(unsavedIDs) { flush(id: id) }
        return unsavedIDs.isEmpty
    }

    /// Switch only after the destination has saved all in-memory notes.
    func useMarkdownFolder(_ folder: URL) throws -> URL {
        let destination = MarkdownStore(directory: folder)
        if writable, let current = store as? MarkdownStore, current.directory == destination.directory {
            return current.directory
        }
        let migrated = try destination.importNotes(notes)
        saveWork.values.forEach { $0.cancel() }
        saveWork.removeAll()
        store = destination
        writable = true
        notes = migrated
        unsavedIDs.removeAll()
        lastError = nil
        return destination.directory
    }

    // MARK: Derived collections

    var active: [Note] { notes.filter { !$0.archived }.sorted { $0.order < $1.order } }
    var archived: [Note] { notes.filter { $0.archived }.sorted { $0.modified > $1.modified } }

    func note(id: String) -> Note? { notes.first { $0.id == id } }

    // MARK: Mutations

    @discardableResult
    func create(body: String = "", title: String = "", color: Int? = nil) -> Note {
        let n = newNote(body: body, title: title, color: color)
        guard writable else { return n }
        notes.append(n)
        persist(n)
        return n
    }

    private func newNote(body: String, title: String, color: Int? = nil) -> Note {
        var n = Note()
        n.order = (active.map(\.order).min() ?? 0) - 1   // newest sits at the top of the deck
        n.color = color ?? (notes.count % NoteColor.all.count)
        n.body = body
        n.title = title
        return n
    }

    func runTool(_ request: NoteToolRequest) throws -> NoteToolResult {
        guard writable else { throw NoteToolError(lastError ?? "Noty could not open its note storage.") }
        let args = request.arguments
        if let title = args.title, title.contains(where: { $0.isNewline || $0 == "\0" }) {
            throw NoteToolError("The title must fit on one line.")
        }
        switch request.tool {
        case .search:
            let limit = args.limit ?? 20
            guard (1...50).contains(limit) else { throw NoteToolError("limit must be between 1 and 50.") }
            let query = args.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let matches = notes.filter { note in
                query.isEmpty || note.displayTitle.localizedStandardContains(query)
                    || note.body.localizedStandardContains(query)
            }.sorted { first, second in
                let firstExact = first.displayTitle.localizedCaseInsensitiveCompare(query) == .orderedSame
                let secondExact = second.displayTitle.localizedCaseInsensitiveCompare(query) == .orderedSame
                if firstExact != secondExact { return firstExact }
                if first.modified != second.modified { return first.modified > second.modified }
                return first.id < second.id
            }
            return NoteToolResult(matches: matches.prefix(limit).map(NoteSummary.init), hasMore: matches.count > limit)
        case .create:
            guard let body = args.body else { throw NoteToolError("body is required.") }
            let note = newNote(body: Tasks.fromMarkdown(body), title: args.title ?? "")
            try saveToolNote(note, index: nil)
            return .current(note)
        case .get, .update, .append:
            guard let id = args.id, let index = notes.firstIndex(where: { $0.id == id }) else {
                throw NoteToolError("No note found for this ID. Use search_notes to find the correct ID.")
            }
            var note = notes[index]
            switch request.tool {
            case .get:
                return .current(note)
            case .update:
                guard args.revision == NoteToolResult.token(for: note) else {
                    throw NoteToolError("The note changed. Read it again with get_note before updating.")
                }
                guard args.title != nil || args.body != nil else {
                    throw NoteToolError("Provide a title, a body, or both.")
                }
                if let title = args.title { note.title = title }
                if let body = args.body { note.body = Tasks.fromMarkdown(body) }
            case .append:
                guard let body = args.body, !body.isEmpty else {
                    throw NoteToolError("Provide non-empty Markdown to append.")
                }
                if !note.body.isEmpty && !note.body.hasSuffix("\n") && !body.hasPrefix("\n") {
                    note.body += "\n"
                }
                note.body += Tasks.fromMarkdown(body)
            default:
                preconditionFailure("Only operations on an existing note reach this branch")
            }
            if note.title != notes[index].title || note.body != notes[index].body { note.modified = Date() }
            try saveToolNote(note, index: index)
            return .current(note)
        }
    }

    private func saveToolNote(_ draft: Note, index: Int?) throws {
        // Commit first, so a rejected tool call leaves the live editor and its
        // pending saves alone. A successful write publishes the new note to UI.
        try store.upsert(draft)
        saveWork.removeValue(forKey: draft.id)?.cancel()
        unsavedIDs.remove(draft.id)
        if unsavedIDs.isEmpty { lastError = nil }
        if let index { notes[index] = draft }
        else { notes.append(draft) }
    }

    func updateTitle(id: String, title: String) {
        guard writable, let i = notes.firstIndex(where: { $0.id == id }) else { return }
        guard notes[i].title != title else { return }
        notes[i].title = title
        notes[i].modified = Date()
        scheduleSave(id: id)
    }

    func updateBody(id: String, body: String) {
        guard writable, let i = notes.firstIndex(where: { $0.id == id }) else { return }
        guard notes[i].body != body else { return }
        notes[i].body = body
        notes[i].modified = Date()
        scheduleSave(id: id)
    }

    func togglePin(id: String) {
        guard writable, let i = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[i].pinned.toggle()
        persist(notes[i])
    }

    func cycleColor(id: String) {
        guard writable, let i = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[i].color = (notes[i].color + 1) % NoteColor.all.count
        notes[i].modified = Date()
        persist(notes[i])
    }

    func setColor(id: String, color: Int) {
        guard writable, let i = notes.firstIndex(where: { $0.id == id }) else { return }
        guard NoteColor.all.indices.contains(color) else { return }
        notes[i].color = color
        notes[i].modified = Date()
        persist(notes[i])
    }

    func setTextDirection(id: String, direction: NoteTextDirection) {
        guard writable, let i = notes.firstIndex(where: { $0.id == id }),
              notes[i].textDirection != direction else { return }
        notes[i].textDirection = direction
        notes[i].modified = Date()
        persist(notes[i])
    }

    func setArchived(id: String, _ archived: Bool) {
        guard writable, let i = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[i].archived = archived
        notes[i].modified = Date()
        if !archived { notes[i].order = (active.map(\.order).min() ?? 0) - 1 }
        persist(notes[i])
    }

    @discardableResult
    func delete(id: String, confirm: (Note) -> Bool = NoteStore.confirmDeletion) -> Bool {
        guard writable, !isConfirmingDeletion, let note = note(id: id) else { return false }
        isConfirmingDeletion = true
        defer { isConfirmingDeletion = false }
        guard confirm(note), let i = notes.firstIndex(where: { $0.id == id }) else { return false }

        let doomed = notes[i]
        do { try store.delete(id: id) }
        catch { report(error); return false }
        saveWork.removeValue(forKey: id)?.cancel()
        unsavedIDs.remove(id)
        notes.remove(at: i)
        removeUnreferencedImages(from: doomed)
        return true
    }

    private static func confirmDeletion(_ note: Note) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.text("delete.confirm_title")
        alert.informativeText = L10n.format("delete.confirm_message", note.displayTitle)
        let delete = alert.addButton(withTitle: L10n.text("action.delete"))
        delete.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: L10n.text("action.cancel"))
        delete.keyEquivalent = ""
        cancel.keyEquivalent = "\u{1b}"
        cancel.keyEquivalentModifierMask = []
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func removeUnreferencedImages(from note: Note) {
        // Notes retained in previously selected folders may share these images.
        guard store is Store else { return }
        let doomed = Set(ImageStore.referencedIDs(in: note.body))
        guard !doomed.isEmpty else { return }
        let stillUsed = Set(notes.flatMap { ImageStore.referencedIDs(in: $0.body) })
        let unreferenced = doomed.subtracting(stillUsed)
        if !unreferenced.isEmpty { ImageStore.delete(ids: unreferenced.sorted()) }
    }

    /// Sweeping at launch also covers crashes between writing the note and its images.
    private func removeOrphanedImages() {
        let used = Set(notes.flatMap { ImageStore.referencedIDs(in: $0.body) })
        let orphans = ImageStore.allIDs().filter { !used.contains($0) }
        if !orphans.isEmpty { ImageStore.delete(ids: orphans) }
    }

    /// Move a note `slots` positions up or down the deck, rewriting the order
    /// column densely so repeated drags cannot drift the values apart.
    func reorder(id: String, by slots: Int) {
        guard writable else { return }
        var list = active
        guard slots != 0, let from = list.firstIndex(where: { $0.id == id }) else { return }
        let to = min(max(0, from + slots), list.count - 1)
        guard to != from else { return }
        let moved = list.remove(at: from)
        list.insert(moved, at: to)
        for (rank, n) in list.enumerated() {
            guard writable, let i = notes.firstIndex(where: { $0.id == n.id }),
                  notes[i].order != Double(rank) else { continue }
            notes[i].order = Double(rank)
            persist(notes[i])
        }
    }

    func move(id: String, before otherID: String?) {
        guard writable, let i = notes.firstIndex(where: { $0.id == id }) else { return }
        let list = active
        let newOrder: Double
        if let otherID, let target = list.firstIndex(where: { $0.id == otherID }) {
            let upper = list[target].order
            let lower = target > 0 ? list[target - 1].order : upper - 2
            newOrder = (upper + lower) / 2
        } else {
            newOrder = (list.map(\.order).max() ?? 0) + 1
        }
        notes[i].order = newOrder
        persist(notes[i])
    }

    /// Bulk insert used by import — returns how many notes landed.
    @discardableResult
    func ingest(_ incoming: [Note]) -> Int {
        guard writable else { return 0 }
        var added = 0
        var base = (notes.map(\.order).min() ?? 0) - Double(incoming.count)
        for var n in incoming.sorted(by: { $0.order < $1.order }) {
            if notes.contains(where: { $0.id == n.id }) { n.id = UUID().uuidString }
            n.order = base
            base += 1
            guard NoteColor.all.indices.contains(n.color) else {
                report(PersistenceError.invalidColor)
                continue
            }
            notes.append(n)
            if persist(n) { added += 1 }
        }
        return added
    }

    private func seedWelcomeNote() {
        create(body: L10n.text("welcome.note_body"), color: 0)
    }
}
