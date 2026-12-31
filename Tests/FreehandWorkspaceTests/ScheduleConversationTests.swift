import XCTest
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
        let single = Conversation.examples[3]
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
        for excluded in [single.title, single.reply(at: 1), "README.md", "allow_user_commands", "write_files"] {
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
        var source = ScheduleConversation(harbor, turns: 9961...9980)
        source.selected = [source.messages[38].id, source.messages[39].id]
        source.reads = ["context.md"]
        let draft = try XCTUnwrap(source.proposal)
        let book = ScheduleDraftBook()
        let review = try XCTUnwrap(book.review(draft, in: book.new(project: nil), now: ScheduleDraft.demoDate))
        let matched = try await ScheduleDraftCheck.validate(review) { try ScheduleCapture.checkDraft($0, resources: resources) }
        XCTAssertTrue(matched.matched)
        XCTAssertEqual(matched.reviewID, review.id)
        XCTAssertTrue(book.drafts.isEmpty)
    }
}
