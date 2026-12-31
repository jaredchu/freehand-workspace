import XCTest
import FreehandCore
@testable import FreehandWorkspace
@testable import ScheduleBridge

/// A closed set of authored records, not a decoder for user journals. Match original
/// events by byte offset only after verifying the fixture bytes and History snapshot.
private final class FixturePage {
    let directory: URL
    var file: URL { directory.appendingPathComponent("log/journal.jsonl") }
    var title: URL { directory.appendingPathComponent("title") }
    private var bytes = Data()
    private var events: [UInt64: ScheduleSampleEvent] = [:]
    private var active: ScheduleConversation.Origin?

    init(_ root: URL) throws {
        directory = root.appendingPathComponent("sessions/fictional")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(Conversation.releaseBuild.title.utf8).write(to: title)
        try bytes.write(to: file)
        for event in Conversation.releaseBuild.sampleEvents(at: 1) { try append(event) }
    }

    func append(_ event: ScheduleSampleEvent) throws {
        events[UInt64(bytes.count)] = event
        try write(JSONEncoder().encode(event) + Data([10]))
    }

    func write(_ data: Data) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        bytes.append(data)
    }

    // History counts the sample's second, context-wrapped user line as a new
    // turn even though the picker offers no text for it. Keep original turn numbers.
    func open(turns: ClosedRange<Int> = 1...2) throws -> ScheduleConversation {
        active?.invalidate()
        let path = directory.path, name = title, journal = file, expected = bytes
        let label = try Data(contentsOf: name)
        let index = try JournalReader.index(sessionDirectory: path)
        guard !index.incompleteTail, index.skippedLines == 0,
              let start = index.promptPosition(turn: turns.lowerBound) else { throw WorkspaceError.journalChanged }
        let end = index.promptPosition(turn: turns.upperBound + 1) ?? index.entries.count
        let messages = try JournalReader.messages(index, range: start..<end, sessionDirectory: path)
        let records = try messages.map { row -> (Int, ScheduleSampleEvent) in
            guard var event = events[row.id], event.kind == row.role.rawValue else { throw WorkspaceError.journalChanged }
            event.truncated = event.truncated || row.truncated
            return (row.turn, event) // not flattened History text (may be a caption)
        }
        let origin = ScheduleConversation.Origin {
            JournalReader.isCurrent(index.snapshot, sessionDirectory: path) &&
                (try? Data(contentsOf: journal)) == expected && (try? Data(contentsOf: name)) == label
        }
        guard origin.current else { throw WorkspaceError.journalChanged }
        active = origin
        return ScheduleConversation(.releaseBuild, records: records, origin: origin)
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
        let title = try Data(contentsOf: page.title)
        try Data("Renamed".utf8).write(to: page.title)
        XCTAssertNil(book.review(editor.initial, in: editor, now: clock))
        try title.write(to: page.title)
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
        let handle = try FileHandle(forWritingTo: page.file)
        defer { try? handle.close() }
        let index = try XCTUnwrap(data.range(of: Data("Summarize".utf8)))
        try handle.seek(toOffset: UInt64(index.lowerBound))
        try handle.write(contentsOf: Data("REWRITTEN".utf8))
        XCTAssertFalse(book.save(second))
        XCTAssertThrowsError(try page.open())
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
