import XCTest
import FreehandCore
@testable import FreehandWorkspace
@testable import ScheduleBridge

final class ScheduleConversationTests: XCTestCase {
    private let harbor = Conversation.examples[0]
    private let orchard = Conversation.examples[2]

    func testNothingSelectedAndNoReadAccessByDefault() throws {
        var source = ScheduleConversation(harbor, turns: 9981...10000)
        XCTAssertEqual(source.messages.count, 40)
        XCTAssertTrue(source.reads.isEmpty)
        XCTAssertNil(source.prompt)
        source.selected.insert(source.messages[0].id)
        XCTAssertNil(source.proposal)
        source.reads = ["../session"]
        XCTAssertNil(source.proposal)
        source.reads = ["context.md"]
        XCTAssertEqual(source.proposal?.reads, ["context.md"])
        source.selected.removeAll()
        XCTAssertNil(source.proposal)
    }

    func testOlderPageReverseSelectionAndExactContent() throws {
        let sourcePage = 9961...9980
        var source = ScheduleConversation(harbor, turns: sourcePage)
        let reply = try XCTUnwrap(source.messages.last)
        source.selected = [reply.id]
        XCTAssertEqual(source.prompt, harbor.reply(at: 9980))
        source.selected.insert(source.messages[38].id)
        source.selected.insert(source.messages[1].id)
        source.reads = ["README.md"]
        let expected = [harbor.reply(at: 9961), harbor.request(at: 9980), harbor.reply(at: 9980)].joined(separator: "\n\n")
        XCTAssertEqual(try XCTUnwrap(source.prompt), expected)
        let draft = try XCTUnwrap(source.proposal)
        XCTAssertEqual(draft.prompt, expected)
        XCTAssertFalse(draft.prompt.contains(harbor.title))
        XCTAssertFalse(draft.prompt.contains("Run preview check"))
        XCTAssertEqual(draft.project, harbor.project)
        XCTAssertEqual(draft.effort, harbor.effort)
        XCTAssertEqual(draft.model, harbor.model)
        XCTAssertEqual(draft.kind, .agent)
        XCTAssertEqual(draft.assistance, .requested)
    }

    func testNoForeignMessagesOrUnboundedPage() {
        for turns in [0...1, 1...21, 10000...10001] {
            XCTAssertTrue(ScheduleConversation(harbor, turns: turns).messages.isEmpty)
        }
        var source = ScheduleConversation(orchard, turns: 1...1)
        XCTAssertEqual(orchard.title, harbor.title)
        source.reads = ["context.md"]
        source.selected = [source.messages[0].id]
        XCTAssertEqual(source.proposal?.project, "Orchard")
        XCTAssertEqual(source.proposal?.effort, "medium")
        for foreign in [ScheduleConversation(harbor, turns: 1...13), ScheduleConversation(orchard, turns: 2...13)] {
            var other = source
            other.selected.insert(foreign.messages[0].id)
            XCTAssertNil(other.proposal)
        }
    }

    func testEditReviewSaveAndCollisionWithoutTranscript() throws {
        let single = Conversation.releaseBuild
        var source = ScheduleConversation(single, turns: 1...1)
        source.selected = [source.messages[0].id]
        source.reads = ["context.md"]
        var draft = try XCTUnwrap(source.proposal)
        XCTAssertEqual(draft.prompt, single.request(at: 1))
        let book = ScheduleDraftBook()
        let editor = ScheduleDraftBook.Editor(previous: nil, saved: false, initial: draft)
        draft.prompt += "\n**Tóm tắt** bằng tiếng Việt."
        draft.at = "06:15"
        let review = try XCTUnwrap(book.review(draft, in: editor, now: ScheduleDraft.demoDate))
        XCTAssertTrue(book.drafts.isEmpty)
        let input = try ScheduleDraftCheck(review).input
        let request = try JSONDecoder().decode(ScheduleDraftCheck.Request.self, from: input)
        XCTAssertEqual(request.content, draft.prompt)
        XCTAssertTrue(request.toml.contains("enabled = false"))
        XCTAssertTrue(request.toml.contains("read_files = [\"context.md\"]"))
        for reply in source.messages where !source.selected.contains(reply.id) {
            XCTAssertFalse(request.content.contains(reply.text))
        }
        for excluded in [single.title, "README.md", "allow_user_commands", "write_files"] {
            XCTAssertFalse(String(decoding: input, as: UTF8.self).contains(excluded))
        }
        XCTAssertTrue(book.save(review))
        XCTAssertNil(book.review(editor.initial, in: editor, now: ScheduleDraft.demoDate))
        XCTAssertEqual(book.drafts, [draft])
        XCTAssertFalse(ScheduleDraftBook(folder: "locked").save(review))
    }

    func testSwitchingToScriptDropsConversationTextAndReadAccess() throws {
        var source = ScheduleConversation(harbor, turns: 9961...9980)
        source.selected = [source.messages[39].id]
        source.reads = ["README.md"]
        let original = try XCTUnwrap(source.proposal)
        var script = original
        script.kind = .script
        let editor = ScheduleDraftBook.Editor(previous: nil, saved: false, initial: original)
        let review = try XCTUnwrap(ScheduleDraftBook().review(script, in: editor, now: ScheduleDraft.demoDate))
        XCTAssertTrue(review.proposed.prompt.isEmpty)
        XCTAssertTrue(review.proposed.reads.isEmpty)
        let check = try ScheduleDraftCheck(review)
        XCTAssertFalse(String(decoding: check.input, as: UTF8.self).contains(original.prompt))
        XCTAssertTrue(check.toml.contains("allow_script = false"))
    }

    func testStagedParserAcceptsOnlySelectedAgentInputs() async throws {
        guard let path = ProcessInfo.processInfo.environment["WORKSPACE_TEST_PREVIEW"] else {
            throw XCTSkip("Set WORKSPACE_TEST_PREVIEW to a trusted staged Preview app")
        }
        let resources = try XCTUnwrap(Bundle(path: path)?.resourceURL)
        let pages = [ScheduleConversation(harbor, turns: 9961...9980), ScheduleConversation(.releaseBuild, turns: 1...1)]
        for var source in pages {
            source.selected = Set(source.messages.suffix(2).map(\.id))
            source.reads = ["context.md"]
            let draft = try XCTUnwrap(source.proposal)
            let book = ScheduleDraftBook(folder: nil)
            let review = try XCTUnwrap(book.review(draft, in: book.new(project: nil), now: ScheduleDraft.demoDate))
            let matched = try await ScheduleDraftCheck.validate(review) { try ScheduleCapture.checkDraft($0, resources: resources) }
            XCTAssertTrue(matched.matched)
            XCTAssertEqual(matched.reviewID, review.id)
            XCTAssertTrue(book.drafts.isEmpty)
        }
    }
}

extension ScheduleConversationTests {
    func testMixedPageOnlyOffersExplicitTextWithIndependentIdentities() throws {
        let sample = Conversation.releaseBuild
        var source = ScheduleConversation(sample, turns: 1...1)
        XCTAssertEqual(source.excluded, 10)
        XCTAssertEqual(source.messages.map(\.text), [sample.request(at: 1), "**Release notes**\n- Tóm tắt thay đổi.",
                                                    "```swift\nlet ready = true\n```"])
        XCTAssertEqual(source.messages.map(\.role), [.request, .reply, .reply])
        XCTAssertEqual(Set(source.messages.map(\.id)).count, 3)
        XCTAssertTrue(source.selected.isEmpty)
        XCTAssertTrue(source.reads.isEmpty)
        source.reads = ["README.md"]
        for message in source.messages {
            source.selected = [message.id]
            XCTAssertEqual(source.proposal?.prompt, message.text)
        }
        let old = source.selected
        var reopened = ScheduleConversation(sample, turns: 1...1)
        reopened.selected = old
        reopened.reads = source.reads
        XCTAssertNil(reopened.prompt)
        XCTAssertNil(reopened.proposal)
        source.selected.insert(.init(page: source.messages[0].id.page, turn: 1, position: 3))
        XCTAssertNil(source.proposal, "A tool position cannot be smuggled into a valid selection")
    }

    func testIneligibleRecordsHaveNoTextFallback() throws {
        let rejected: [ScheduleSampleEvent] = [
            .init(kind: "system", text: "hidden"), .init(kind: "developer", text: "hidden"),
            .init(kind: "assistant", context_only: true), .init(kind: "user", text: "hidden", context_only: true),
            .init(kind: "assistant", text: "partial", truncated: true),
            .init(kind: "assistant", text: "caption", attachments: ["file"]),
            .init(kind: "user", metadata: "not a message"), .init(kind: "assistant", text: " \t\r\n"),
            .init(kind: "user", text: "\u{001B}[31m"), .init(kind: "assistant", text: "a\u{202E}b"),
            .init(kind: "assistant", text: "a\0b"), .init(kind: "user", text: "<context>unclosed"),
            .init(kind: "user", text: "  <CONTEXT>hidden</CONTEXT>visible"),
            .init(kind: "assistant", text: "visible\n<context>extra</context>"),
            .init(kind: "user", text: String(repeating: "a", count: 65537))
        ]
        for event in rejected { XCTAssertNil(event.message(page: UUID(), turn: 1, position: 0)) }
        for hidden in ["\u{200B}", "\u{200C}", "\u{200D}", "\u{E0061}", "\u{FE0F}", "\u{00AD}", "\u{FEFF}"] {
            let event = ScheduleSampleEvent(kind: "assistant", text: "a\(hidden)b")
            XCTAssertNil(event.message(page: UUID(), turn: 1, position: 0))
        }
        let queued = ScheduleSampleEvent(kind: "user", text: "  first\r\n\tsecond \n", queued: true)
        XCTAssertEqual(queued.message(page: UUID(), turn: 1, position: 1)?.text, "first\n\tsecond")
    }

    func testEveryNonemptyMixedSelectionMatchesReviewAndPayloadByteForByte() throws {
        let book = ScheduleDraftBook(folder: nil)
        var source = ScheduleConversation(Conversation.releaseBuild, turns: 1...1)
        source.reads = ["context.md"]
        for mask in 1...7 {
            let picked = source.messages.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element)
            source.selected = Set(picked.reversed().map(\.id))
            let expected = Data(picked.map(\.text).joined(separator: "\n\n").utf8)
            let draft = try XCTUnwrap(source.proposal)
            let review = try XCTUnwrap(book.review(draft, in: book.new(project: nil), now: ScheduleDraft.demoDate))
            let input = try ScheduleDraftCheck(review).input
            let payload = try JSONDecoder().decode(ScheduleDraftCheck.Request.self, from: input)
            XCTAssertEqual(Data(try XCTUnwrap(source.prompt).utf8), expected)
            XCTAssertEqual(Data(review.proposed.prompt.utf8), expected)
            XCTAssertEqual(Data(payload.content.utf8), expected)
            XCTAssertFalse(String(decoding: input, as: UTF8.self).contains("HIDDEN-"))
            XCTAssertTrue(payload.toml.contains("enabled = false"))
        }
        XCTAssertTrue(book.drafts.isEmpty)
    }

    func testSyntheticJournalReaderVisibilityIsNotImportPermission() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("sessions/fixture")
        let log = directory.appendingPathComponent("log")
        try FileManager.default.createDirectory(at: log, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = Conversation.releaseBuild
        var journal = Data()
        for event in sample.sampleEvents(at: 1) {
            journal.append(try JSONEncoder().encode(event))
            journal.append(10)
        }
        try journal.write(to: log.appendingPathComponent("journal.jsonl"))
        let index = try JournalReader.index(sessionDirectory: directory.path)
        let visible = try JournalReader.messages(index, range: 0..<index.entries.count, sessionDirectory: directory.path)
        XCTAssertTrue(visible.contains { $0.text == "HIDDEN-CAPTION" })
        XCTAssertFalse(visible.contains { $0.text == "HIDDEN-OUTPUT" })
        let offered = ScheduleConversation(sample, turns: 1...1).messages.map(\.text)
        XCTAssertFalse(offered.contains("HIDDEN-CAPTION"))
        XCTAssertEqual(visible.map(\.text).filter { !$0.isEmpty && $0 != "HIDDEN-CAPTION" }, offered)
    }
}
