import Foundation

enum NoteDocumentTests {
    typealias Check = (Bool, String) -> Void

    static func run(check: Check) {
        testRenderWritesEveryField(check)
        testRenderOmitsDerivedTitle(check)
        testParseRoundTrip(check)
        testParsePlainMarkdown(check)
        testParseIgnoresUnknownKeysAndKeepsColonsInTitle(check)
        testParseSurvivesABodyThatStartsWithAFence(check)
        testParseFallsBackToTheFileName(check)
        testAHorizontalRuleIsNotFrontMatter(check)
        testAKeyValueBlockWithNoNotyKeysIsNotFrontMatter(check)
    }

    // MARK: Rendering

    /// A fixed, whole-second date so ISO 8601's lack of sub-second precision
    /// cannot make a round-trip test flap.
    private static let t0 = Date(timeIntervalSince1970: 1_757_000_000)
    private static let t1 = Date(timeIntervalSince1970: 1_757_003_600)

    private static func testRenderWritesEveryField(_ check: Check) {
        var note = Note()
        note.id = "FIXED-ID"
        note.title = "Shopping"
        note.body = "\(Tasks.openPrefix)milk\n\(Tasks.donePrefix)eggs"
        note.color = 3
        note.created = t0
        note.modified = t1
        note.archived = true
        note.pinned = true
        note.order = -2.5
        note.textDirection = .rightToLeft

        let expected = """
        ---
        noty-id: FIXED-ID
        color: 3
        created: \(NoteDocument.stamp.string(from: t0))
        modified: \(NoteDocument.stamp.string(from: t1))
        archived: true
        pinned: true
        order: -2.5
        direction: rightToLeft
        title: Shopping
        ---

        - [ ] milk
        - [x] eggs
        """
        check(NoteDocument.render(note) == expected,
              "render must write the full header and markdown-form tasks")
    }

    private static func testRenderOmitsDerivedTitle(_ check: Check) {
        var note = Note()
        note.title = ""
        note.body = "just a body"
        check(!NoteDocument.render(note).contains("\n\(NoteDocument.Key.title):"),
              "a derived title is not a choice anyone made and must not be written out")
    }

    // MARK: Parsing

    private static func testParseRoundTrip(_ check: Check) {
        var note = Note()
        note.id = "ROUND-TRIP"
        note.title = "Custom: with a colon"
        note.body = "\(Tasks.openPrefix)one\nplain\n\(Tasks.donePrefix)two"
        note.color = 5
        note.created = t0
        note.modified = t1
        note.archived = true
        note.pinned = true
        note.order = -4
        note.textDirection = .leftToRight

        let parsed = NoteDocument.parse(NoteDocument.render(note), fallbackTitle: "")
        check(parsed.hasIdentity, "a rendered document must carry its identity")
        check(parsed.note == note, "render then parse must return the identical note")
    }

    private static func testParsePlainMarkdown(_ check: Check) {
        let parsed = NoteDocument.parse("# Groceries\n\n- [ ] milk",
                                        fallbackTitle: "Groceries")
        check(!parsed.hasIdentity, "a plain markdown file has no identity yet")
        check(parsed.note.body == "# Groceries\n\n\(Tasks.openPrefix)milk",
              "a headerless file is all body, with its tasks converted")
        check(!parsed.note.hasCustomTitle,
              "a title derivable from the body must stay derived")
    }

    private static func testParseIgnoresUnknownKeysAndKeepsColonsInTitle(_ check: Check) {
        let text = """
        ---
        noty-id: KEEP
        title: Ratio: 3:1
        something-else: ignored
        color: 2
        ---

        body
        """
        let parsed = NoteDocument.parse(text, fallbackTitle: "")
        check(parsed.note.title == "Ratio: 3:1",
              "a value must be split on the first colon only")
        check(parsed.note.color == 2, "known keys after an unknown one must still parse")
        check(parsed.note.body == "body", "unknown keys must not leak into the body")
    }

    private static func testParseSurvivesABodyThatStartsWithAFence(_ check: Check) {
        var note = Note()
        note.id = "FENCED"
        note.body = "---\nan em dash rule opens this note\n---"
        note.created = t0
        note.modified = t0
        let parsed = NoteDocument.parse(NoteDocument.render(note), fallbackTitle: "")
        check(parsed.note.body == note.body,
              "only the first closing fence ends the header")
    }

    private static func testParseFallsBackToTheFileName(_ check: Check) {
        let parsed = NoteDocument.parse("", fallbackTitle: "Untitled document")
        check(parsed.note.title == "Untitled document",
              "an empty file takes its title from its filename")
    }

    private static func testAHorizontalRuleIsNotFrontMatter(_ check: Check) {
        let text = """
        ---
        Intro line
        ---
        Body line
        """
        let parsed = NoteDocument.parse(text, fallbackTitle: "Markdown file")
        check(!parsed.hasIdentity, "there is no identity in a note that opens with a rule")
        check(parsed.note.body == text,
              "a note that opens with a horizontal rule must survive intact")
    }

    private static func testAKeyValueBlockWithNoNotyKeysIsNotFrontMatter(_ check: Check) {
        let text = """
        ---
        Author: someone
        Mood: bright
        ---
        Body line
        """
        let parsed = NoteDocument.parse(text, fallbackTitle: "Markdown file")
        check(parsed.note.body == text,
              "somebody else's front matter is content, not something to swallow")
    }

}
