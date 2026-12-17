import Foundation
import SwiftUI
import XCTest
@testable import FreehandCore
@testable import FreehandWorkspace

final class HistoryFindTests: XCTestCase {
    private let id = "20261216-110000-aabbcc"
    private var root: URL!
    private var home: FreehandHome!
    private var journal: URL!
    private var session: LocalSession!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fw-find-\(UUID().uuidString)")
        home = FreehandHome(path: root.path)
        let folder = URL(fileURLWithPath: home.sessionDirectory(id))
        journal = folder.appendingPathComponent("log/journal.jsonl")
        try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["cwd": root.path, "id": id]).write(to: folder.appendingPathComponent("session.json"))
        var data = Data()
        for turn in 1...1000 {
            for role in ["user", "assistant"] {
                let text = role == "user" ? "Prompt \(turn)" : (turn == 420 ? "Clue and CLUE" : "Answer \(turn)")
                data += try JSONSerialization.data(withJSONObject: ["kind": role, "text": text])
                data.append(10)
            }
        }
        try data.write(to: journal)
        session = try SessionDiscovery.load(home: home, id: id)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    @MainActor private func wait(_ check: () -> Bool) async throws {
        for _ in 0..<500 {
            if check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for History")
    }

    func testPageMappingIncludesPartialOldestPage() {
        for count in [1, 29, 30, 31, 59, 60, 61, 2000] {
            for position in 0..<count {
                let page = HistoryPages.page(containing: position, count: count)
                XCTAssertTrue(HistoryPages.range(page: page, count: count).contains(position))
            }
        }
    }

    @MainActor func testQueuedFindAndWrappedNavigationAcrossPages() async throws {
        let model = PreviewModel(session: session, home: home)
        model.load()
        model.findQuery = "clue"
        model.find()
        try await wait { !model.findBusy }
        let first = try XCTUnwrap(model.findResult?.selection)
        XCTAssertEqual(model.page, 38)
        XCTAssertEqual(model.messages.first(where: { $0.id == first.messageID })?.turn, 420)
        XCTAssertEqual(first.range, NSRange(location: 0, length: 4))
        model.find(step: -1)
        try await wait { !model.findBusy }
        XCTAssertEqual(model.findResult?.selection?.range, NSRange(location: 9, length: 4))
        model.findQuery = "Prompt "
        model.find()
        try await wait { !model.findBusy }
        XCTAssertEqual(model.findResult?.search.count, 1000)
        XCTAssertEqual(model.page, 66)
        model.find(step: -1)
        try await wait { !model.findBusy }
        XCTAssertEqual(model.page, 0)
        XCTAssertEqual(model.findResult?.selection?.ordinal, 999)
        model.find()
        try await wait { !model.findBusy }
        XCTAssertEqual(model.page, 66)
        model.findQuery = "missing"
        model.find()
        try await wait { !model.findBusy }
        XCTAssertEqual(model.findResult?.search.count, 0)
        XCTAssertEqual(model.page, 66, "no match keeps the current page")
    }

    @MainActor func testEditsManualPagingAndDisappearanceInvalidateResults() async throws {
        let model = PreviewModel(session: session, home: home)
        model.load()
        try await wait { !model.messages.isEmpty }
        model.findQuery = "prompt"
        model.find()
        model.findQuery = "clue"
        XCTAssertFalse(model.findBusy)
        model.find()
        try await wait { !model.findBusy }
        XCTAssertEqual(model.findResult?.search.count, 2)
        model.find()
        model.show(page: 1)
        try await wait { model.messages.first?.turn == 971 }
        XCTAssertNil(model.findResult)
        model.find()
        model.cancel()
        await Task.yield()
        XCTAssertFalse(model.findBusy)
        XCTAssertNil(model.findResult)
        XCTAssertEqual(model.page, 1)
    }

    @MainActor func testReplacementBeforeNextHitRequiresReloadEvenOnTheSamePage() async throws {
        let model = PreviewModel(session: session, home: home)
        model.load()
        model.findQuery = "clue"
        model.find()
        try await wait { !model.findBusy }
        XCTAssertEqual(model.findResult?.search.count, 2)
        try Data("{\"kind\":\"user\",\"text\":\"new clue\"}\n".utf8).write(to: journal, options: .atomic)
        model.find()
        try await wait { !model.findBusy }
        XCTAssertNotNil(model.findError)
        XCTAssertNil(model.findResult)
        model.load(retryFind: true)
        try await wait { !model.findBusy }
        XCTAssertNil(model.findError)
        XCTAssertEqual(model.findResult?.search.count, 1)
        XCTAssertEqual(model.messages.first?.text, "new clue")
    }

    func testHighlightRetainsClickableURLAndOriginalText() throws {
        let text = "📂 See https://example.org/Clue."
        let links = ResultLinks.links(in: text)
        let range = (text as NSString).range(of: "Clue")
        let highlighted = HistoryHighlight.applied(to: ResultLinks.attributed(text, links: links), range: range)
        XCTAssertEqual(String(highlighted.characters), text)
        let hit = try XCTUnwrap(Range(range, in: highlighted))
        XCTAssertEqual(highlighted[hit].link, links.first?.url)
        XCTAssertEqual(highlighted[hit].backgroundColor, .yellow)
    }
}

extension HistoryFindTests {
    func testOutlineParsesOnlyValidOneBasedTurnNumbers() {
        XCTAssertEqual(PromptOutline.parse(" 120 ", count: 500), 120)
        XCTAssertEqual(PromptOutline.parse("500", count: 500), 500)
        for invalid in ["", "0", "-3", "+1", "120.5", "2a", "501", String(repeating: "9", count: 100)] {
            XCTAssertNil(PromptOutline.parse(invalid, count: 500))
        }
    }

    @MainActor func testOutlineAfterRewindsJumpsToVisiblePromptAndKeepsSession() async throws {
        var lines = ["{\"kind\":\"user\",\"text\":\"discarded\"}", "{\"kind\":\"rewind\",\"users\":0}"]
        for turn in 1...500 {
            lines.append(#"{"kind":"user","text":"<context>private</context>Prompt \#(turn)\nSecond line"}"#)
            lines.append(#"{"kind":"assistant","text":"reply"}"#)
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: journal)
        let model = PreviewModel(session: session, home: home)
        model.load()
        try await wait { !model.messages.isEmpty }
        XCTAssertEqual(model.visibleTurns, 486...500)
        let reader = PromptReader()
        let text = try await reader.preview(turn: 120, index: model.index, directory: session.directory)
        XCTAssertEqual(text, "Prompt 120")
        let parsed = try XCTUnwrap(PromptOutline.parse("120", count: model.index.turnCount))
        for turn in [120, parsed] {
            try await model.jump(to: turn, whilePresented: { true })
            XCTAssertEqual(model.page, 25)
            XCTAssertEqual(model.visibleTurns, 111...125)
            XCTAssertEqual(model.session.ref, session.ref)
            let target = try XCTUnwrap(model.messages.first { $0.id == model.promptTarget?.messageID })
            XCTAssertEqual(target.role, .user)
            XCTAssertEqual(target.text, "Prompt 120\nSecond line")
            model.show(page: 0)
            XCTAssertNil(model.promptTarget)
        }
    }

    @MainActor func testDismissedAndStaleOutlineNeverJumpOrReplaceFindResults() async throws {
        let model = PreviewModel(session: session, home: home)
        model.load()
        model.findQuery = "clue"
        model.find()
        try await wait { model.findResult != nil }
        let previous = model.messages
        let request = model.findResult?.requestID
        do {
            try await model.jump(to: 120, whilePresented: { false })
            XCTFail("Dismissal must cancel the jump")
        } catch is CancellationError {}
        XCTAssertEqual(previous, model.messages)
        XCTAssertEqual(model.findResult?.requestID, request)
        try Data("{\"kind\":\"user\",\"text\":\"replacement\"}\n".utf8).write(to: journal, options: .atomic)
        do {
            _ = try await PromptReader().preview(turn: 120, index: model.index, directory: session.directory)
            XCTFail("A changed journal must not supply a preview")
        } catch WorkspaceError.journalChanged {}
        do {
            try await model.jump(to: 120, whilePresented: { true })
            XCTFail("A changed journal must not supply a page")
        } catch WorkspaceError.journalChanged {}
        XCTAssertNil(model.promptTarget)
        XCTAssertEqual(previous, model.messages)
        XCTAssertEqual(model.findResult?.requestID, request)
    }
}

extension HistoryFindTests {
    @MainActor private func olderHistory() async throws -> PreviewModel {
        let model = PreviewModel(session: session, home: home)
        XCTAssertNil(PinnedHistory(model: model, position: nil))
        model.load()
        try await wait { model.canPin }
        try await model.jump(to: 420, whilePresented: { true })
        return model
    }

    @MainActor func testPinKeepsOneOlderPageAcrossNavigationAndRefusesPendingReads() async throws {
        let model = try await olderHistory()
        let answer = try XCTUnwrap(model.messages.first { $0.turn == 420 && $0.role == .assistant })
        let position = ReadingPosition(messageID: answer.id, fraction: 0.33)
        let pin = try XCTUnwrap(PinnedHistory(model: model, position: position))
        let range = model.range
        model.show(page: 0)
        XCTAssertNil(PinnedHistory(model: model, position: position), "do not pair an old page with a new range")
        try await wait { model.canPin }
        let replacement = try XCTUnwrap(PinnedHistory(model: model, position: position))
        XCTAssertNotEqual(replacement.id, pin.id)
        XCTAssertEqual(replacement.position.messageID, model.messages.first?.id)
        XCTAssertEqual(pin.position, position)
        XCTAssertEqual(pin.range, range)
        XCTAssertEqual(pin.messages.count, 30)
        XCTAssertEqual(pin.messages.first { $0.id == answer.id }?.text, "Clue and CLUE")
        XCTAssertTrue(pin.unchanged())
    }

    @MainActor func testPinRejectsChangedOrMissingJournalAndDoesNotLoadReplacementText() async throws {
        let model = try await olderHistory()
        let pin = try XCTUnwrap(PinnedHistory(model: model, position: nil))
        let original = try Data(contentsOf: journal)
        try original.write(to: journal, options: .atomic)
        XCTAssertFalse(pin.unchanged(), "even an identical replacement has another file identity")
        try Data("{\"kind\":\"user\",\"text\":\"substitute\"}\n".utf8).write(to: journal)
        XCTAssertFalse(pin.unchanged())
        XCTAssertFalse(pin.messages.contains { $0.text == "substitute" })
        try FileManager.default.removeItem(at: journal)
        XCTAssertFalse(pin.unchanged())
    }

    @MainActor func testPinFollowsRenameButRejectsHiddenMissingOrAmbiguousCatalogMatch() async throws {
        let model = try await olderHistory()
        let pin = try XCTUnwrap(PinnedHistory(model: model, position: nil))
        let store = SessionStore(environment: ["FREEHAND_HOME": home.path], storage: MemoryPinStorage())
        func reload() async throws {
            store.refresh()
            try await wait { store.phase == .ready }
        }
        XCTAssertNil(pin.current(in: store))
        try await reload()
        XCTAssertEqual(pin.current(in: store)?.ref, session.ref)
        let renamed = session.withTitle("Updated")
        store.discoverSessions = { _ in var result = DiscoveryResult(); result.sessions = [renamed]; return result }
        try await reload()
        XCTAssertEqual(pin.current(in: store)?.title, "Updated")
        let config = root.appendingPathComponent("config.json")
        try JSONSerialization.data(withJSONObject: ["web_projects": ["hidden": [session.cwd]]]).write(to: config)
        try await reload()
        XCTAssertNil(pin.current(in: store))
        try FileManager.default.removeItem(at: config)
        store.discoverSessions = { _ in var result = DiscoveryResult(); result.sessions = [renamed, renamed]; return result }
        try await reload()
        XCTAssertNil(pin.current(in: store))
        store.discoverSessions = { _ in DiscoveryResult() }
        try await reload()
        XCTAssertNil(pin.current(in: store))
    }

    func testPinLayoutAndFractionalReadingPosition() throws {
        XCTAssertNil(PinnedHistory.width(available: 480))
        XCTAssertNil(PinnedHistory.width(available: 699))
        XCTAssertEqual(PinnedHistory.width(available: 700), 280)
        XCTAssertEqual(PinnedHistory.width(available: 900), 360)
        XCTAssertEqual(PinnedHistory.width(available: 2000), 560)
        let position = ReadingPosition.first(in: [
            1: CGRect(x: 0, y: -120, width: 200, height: 120),
            2: CGRect(x: 0, y: -40, width: 200, height: 160),
            3: CGRect(x: 0, y: 140, width: 200, height: 100)
        ])
        XCTAssertEqual(position, ReadingPosition(messageID: 2, fraction: 0.25))
        XCTAssertNil(ReadingPosition.first(in: [:]))
    }
}
