import XCTest
import FreehandCore
@testable import FreehandWorkspace
@testable import ScheduleBridge

/// Disposable journal only. The picker gets no access to the generator or original events.
// Render synthetic events as CLI records. Do not give disk fixtures a demo bypass.
func journalRows(_ event: ScheduleSampleEvent) throws -> Data {
    var rows = Data()
    if event.kind == "assistant" {
        rows += Data(#"{"kind":"model_call","ts":8,"turn":1,"status":"completed","incomplete":null}"#.utf8) + Data([10])
    }
    var fields: [String: Any] = ["kind": event.kind, "text": event.text as Any, "ts": 9, "turn": 1]
    if event.kind == "user" { fields["images"] = event.attachments?.count ?? 0 }
    else if let attachments = event.attachments { fields["attachments"] = attachments }
    if event.queued { fields["queued"] = true }
    if event.context_only { fields["context_only"] = true }
    if event.truncated { fields["truncated"] = true }
    return try rows + JSONSerialization.data(withJSONObject: fields) + Data([10])
}

private final class FixturePage {
    let directory: URL
    var file: URL { directory.appendingPathComponent("log/journal.jsonl") }
    let home: FreehandHome
    let session: LocalSession
    var metadata: URL { directory.appendingPathComponent("session.json") }
    var cache: ScheduleSession?
    private var active: ScheduleConversation.Origin?

    init(_ root: URL) throws {
        home = FreehandHome(path: root.path)
        let id = "20261231-101010-abc123"
        directory = URL(fileURLWithPath: home.sessionDirectory(id))
        session = LocalSession(id: id, cwd: root.path, project: Conversation.releaseBuild.project,
                               title: Conversation.releaseBuild.title, interactive: true,
                               lastActivity: nil, directory: directory.path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try rename(Conversation.releaseBuild.title)
        try Data().write(to: file)
        for event in Conversation.releaseBuild.sampleEvents(at: 1) { try append(event) }
    }

    func rename(_ title: String) throws {
        let fields: [String: Any] = ["id": session.id, "cwd": session.cwd, "project": Conversation.releaseBuild.project,
                                     "title": title, "interactive": true]
        try JSONSerialization.data(withJSONObject: fields).write(to: metadata, options: .atomic)
    }

    func append(_ event: ScheduleSampleEvent) throws {
        try write(journalRows(event))
    }

    func write(_ data: Data) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    // History counts the sample's second, context-wrapped user line as a new
    // turn even though the picker offers no text for it. Keep original turn numbers.
    func open(turns: ClosedRange<Int> = 1...2) throws -> ScheduleConversation {
        active?.invalidate()
        let source = try ScheduleSession.open(home: home, session: session, cached: cache)
        cache = source
        let index = source.index
        guard let start = index.promptPosition(turn: turns.lowerBound) else { throw WorkspaceError.journalChanged }
        let end = index.promptPosition(turn: turns.upperBound + 1) ?? index.entries.count
        let result = try source.read(start..<end)
        let records = result.messages.map { row in
            (row.turn, ScheduleSampleEvent(kind: row.role.rawValue, text: row.text, queued: row.queued))
        }
        let stamp = source.stamp
        let origin = ScheduleConversation.Origin { stamp.current }
        guard origin.current else { throw WorkspaceError.journalChanged }
        active = origin
        return ScheduleConversation(.releaseBuild, records: records, origin: origin, alreadyExcluded: result.excluded)
    }
}

final class ScheduleJournalDraftTests: XCTestCase {
    private var root: URL!
    private var page: FixturePage!
    private let book = ScheduleDraftBook(folder: nil)
    private let clock = ScheduleDraft.demoDate

    override func setUpWithError() throws {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let resolved = try XCTUnwrap(realpath(tmp, nil))
        defer { free(resolved) }
        root = URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent(UUID().uuidString)
        page = try FixturePage(root)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func selected() throws -> ScheduleConversation {
        var source = try page.open()
        source.selected = Set(source.messages.map(\.id))
        source.reads = ["context.md"]
        return source
    }

    private func reviewed() throws -> ScheduleDraftBook.Review {
        let editor = try XCTUnwrap(selected().editor)
        return try XCTUnwrap(book.review(editor.initial, in: editor, now: clock))
    }

    private func engine(_ input: Data) throws -> Data {
        guard let path = ProcessInfo.processInfo.environment["WORKSPACE_TEST_PREVIEW"] else {
            throw XCTSkip("Use a trusted staged Preview")
        }
        let resources = try XCTUnwrap(Bundle(path: path)?.resourceURL)
        return try ScheduleCapture.checkDraft(input, resources: resources)
    }

    func testSnapshotPreservesEligibilityEvenWhenTextMatchesAndDropsReaderTruncation() throws {
        let reply = "**Release notes**\n- Tóm tắt thay đổi."
        try page.append(.init(kind: "assistant", text: reply, attachments: ["ignored"]))
        try page.append(.init(kind: "assistant", text: String(repeating: "a", count: 20_001)))
        let source = try selected()
        XCTAssertEqual(source.excluded, 4)
        XCTAssertEqual(source.messages.map(\.id.turn), [1, 2, 2])
        XCTAssertEqual(source.messages.map(\.text), [Conversation.releaseBuild.request(at: 1), reply,
                                                    "```swift\nlet ready = true\n```"])
        let editor = try XCTUnwrap(source.editor)
        XCTAssertTrue(editor.requiresDiscardConfirmation(editor.initial))
        XCTAssertFalse(book.new(project: nil).requiresDiscardConfirmation(ScheduleDraft()))
        let review = try XCTUnwrap(book.review(editor.initial, in: editor, now: clock))
        XCTAssertTrue(book.save(review))
        try FileManager.default.removeItem(at: page.directory)
        XCTAssertEqual(Data(try XCTUnwrap(book.drafts.first).prompt.utf8), Data(try XCTUnwrap(source.prompt).utf8))
        XCTAssertTrue(book.edit(review.proposed).current, "Saved drafts don't follow the conversation")
    }

    func testAppendingAReplyRequiresExplicitReselectionEvenBeforeHandoff() throws {
        let old = try selected()
        let original = try XCTUnwrap(old.prompt)
        try page.append(.init(kind: "assistant", text: "More text"))
        XCTAssertNil(old.editor)
        XCTAssertEqual(old.prompt, original)
        var fresh = try page.open()
        XCTAssertTrue(fresh.selected.isEmpty)
        fresh.reads = old.reads
        fresh.selected = old.selected
        XCTAssertNil(fresh.editor)
        fresh.selected = [try XCTUnwrap(fresh.messages.last).id]
        XCTAssertEqual(fresh.editor?.initial.prompt, "More text")
    }

    func testRewindAndReplacementAtSameTurnNeverRebind() throws {
        let review = try reviewed()
        try page.write(Data("{\"kind\":\"rewind\",\"users\":0}\n".utf8))
        try page.append(.init(kind: "user", text: "Replacement"))
        XCTAssertFalse(book.save(review))
        XCTAssertThrowsError(try ScheduleDraftCheck(review))
        XCTAssertTrue(book.drafts.isEmpty)
        XCTAssertEqual(try selected().editor?.initial.prompt, "Replacement")
    }

    func testRenameThenRestoreCannotReviveInvalidatedEditor() throws {
        let editor = try XCTUnwrap(selected().editor)
        try page.rename("Renamed")
        XCTAssertNil(book.review(editor.initial, in: editor, now: clock))
        try page.rename(Conversation.releaseBuild.title)
        XCTAssertFalse(editor.current)
        XCTAssertNotNil(try selected().editor)
    }

    func testSwitchPageAndBackWithUnchangedFile() throws {
        try page.append(.init(kind: "user", text: "Second page"))
        let first = try reviewed()
        XCTAssertEqual(try page.open(turns: 3...3).messages.first?.text, "Second page")
        let reopened = try reviewed()
        XCTAssertFalse(book.save(first))
        XCTAssertTrue(book.save(reopened))
    }

    func testIdenticalFileReplacementAndSameLengthRewrite() throws {
        let review = try reviewed()
        let data = try Data(contentsOf: page.file)
        try data.write(to: page.file, options: .atomic)
        XCTAssertFalse(book.save(review))
        let second = try reviewed()
        let snapshot = try JournalReader.index(sessionDirectory: page.directory.path).snapshot
        let handle = try FileHandle(forWritingTo: page.file)
        defer { try? handle.close() }
        let index = try XCTUnwrap(data.range(of: Data("Summarize".utf8)))
        try handle.seek(toOffset: UInt64(index.lowerBound))
        try handle.write(contentsOf: Data("REWRITTEN".utf8))
        XCTAssertFalse(JournalReader.isCurrent(snapshot, sessionDirectory: page.directory.path))
        XCTAssertFalse(book.save(second))
        // No side table: a newly opened page can now offer the rewritten text.
        let reopened = try page.open()
        XCTAssertTrue(try XCTUnwrap(reopened.messages.first).text.hasPrefix("REWRITTEN"))
        XCTAssertTrue(reopened.selected.isEmpty)
        XCTAssertTrue(book.drafts.isEmpty)
    }

    func testPartialAndMalformedTailBlockNewAndExistingReviews() throws {
        let review = try reviewed()
        try page.write(Data("{\"kind\":\"assistant\"".utf8))
        XCTAssertFalse(book.save(review))
        XCTAssertThrowsError(try page.open())
        try page.write(Data([10]))
        XCTAssertThrowsError(try page.open())
    }

    func testDeleteDuringEngineCheckRejectsEvenAMatchingReply() async throws {
        let review = try reviewed()
        do {
            _ = try await ScheduleDraftCheck.validate(review) { input in
                let output = try self.engine(input)
                try FileManager.default.removeItem(at: self.page.directory)
                return output
            }
            XCTFail("Accepted stale validation")
        } catch ScheduleDraftCheck.Failure.invalid {}
        XCTAssertFalse(book.save(review))
    }

    func testChangeDuringRecheckOrAtPublishKeepsEncryptedLibraryIntact() async throws {
        let folder = root.appendingPathComponent("workspace-preview-drafts")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("drafts.v1")
        let password = "made up example only"
        let empty = try ScheduleDraftStore.openLibrary(path: folder.path, password: password, create: true)
        let first = try reviewed()
        let check = try await ScheduleDraftCheck.validate(first, engine: engine)
        let store = try await empty.saving(first, checked: check, engine: engine)
        let bytes = try Data(contentsOf: file)
        for late in [false, true] {
            let editor = try XCTUnwrap(selected().editor)
            var draft = editor.initial
            draft.id = "another-job"
            let review = try XCTUnwrap(book.review(draft, in: editor, now: clock))
            let match = try await ScheduleDraftCheck.validate(review, engine: engine)
            var staged = false
            do {
                _ = try await store.saving(review, checked: match, engine: { input in
                    let result = try self.engine(input)
                    if !late { try self.page.append(.init(kind: "assistant", text: "New response")) }
                    return result
                }, beforePublish: {
                    staged = true
                    try FileManager.default.removeItem(at: self.page.file)
                })
                XCTFail("Published changed source")
            } catch ScheduleDraftStore.Failure.validation {}
            XCTAssertEqual(staged, late)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["drafts.v1"])
        }
        let reopened = try ScheduleDraftStore.openLibrary(path: folder.path, password: password, create: false)
        XCTAssertEqual(reopened.drafts, [first.proposed])
    }
}
