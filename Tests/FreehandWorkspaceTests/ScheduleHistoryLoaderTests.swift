import XCTest
import FreehandCore
@testable import FreehandWorkspace

final class ScheduleHistoryLoaderTests: XCTestCase {
    private var root: URL!
    private var home: FreehandHome!
    private let first = "20261231-100000-aaaaaa"
    private let second = "20261231-100001-bbbbbb"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        home = FreehandHome(path: root.path)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func make(_ id: String, turns: Int = 20) throws -> LocalSession {
        let dir = URL(fileURLWithPath: home.sessionDirectory(id))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("log"), withIntermediateDirectories: true)
        let metadata: [String: Any] = ["id": id, "cwd": root.appendingPathComponent("Orchard").path,
                                       "project": "Orchard", "title": "Café", "interactive": true]
        try JSONSerialization.data(withJSONObject: metadata).write(to: dir.appendingPathComponent("session.json"))
        let lines = (1...turns).map { turn in
            "{\"kind\":\"user\",\"text\":\"\(id) Q\(turn)\"}\n{\"kind\":\"assistant\",\"text\":\"A\(turn)\"}\n"
        }.joined()
        try Data(lines.utf8).write(to: dir.appendingPathComponent("log/journal.jsonl"))
        return try SessionDiscovery.load(home: home, id: id)
    }

    @MainActor func testPageNavigationReusesOnlyCurrentIndex() async throws {
        let session = try make(first, turns: 10_000)
        let loader = ScheduleHistoryLoader(home: home)
        let clock = ContinuousClock()
        let start = clock.now
        let newest = try await loader.open(session, number: 0)
        let indexed = clock.now
        let cache = try XCTUnwrap(loader.cache)
        XCTAssertEqual(newest.content.messages.last?.turn, 10_000)
        for number in 1...20 {
            let older = try await loader.open(session, number: number)
            XCTAssertTrue(loader.cache === cache)
            XCTAssertEqual(older.content.messages.last?.turn, 10_000 - 15 * number)
        }
        print("Synthetic navigation: first page including strict index \(start.duration(to: indexed)); " +
              "20 cached page switches \(indexed.duration(to: clock.now))")
        XCTAssertFalse(newest.origin.current)
        let journal = URL(fileURLWithPath: session.directory).appendingPathComponent("log/journal.jsonl")
        try Data("{\"kind\":\"user\",\"text\":\"New\"}\n".utf8).write(to: journal, options: .atomic)
        let replacement = try await loader.open(session, number: 0)
        XCTAssertFalse(loader.cache === cache)
        XCTAssertEqual(replacement.content.messages.map(\.text), ["New"])
        let metadata = URL(fileURLWithPath: session.directory).appendingPathComponent("session.json")
        let secondCache = loader.cache
        try Data(contentsOf: metadata).write(to: metadata, options: .atomic)
        XCTAssertFalse(replacement.origin.current)
        _ = try await loader.open(session, number: 0)
        XCTAssertFalse(loader.cache === secondCache)
        loader.close()
        XCTAssertNil(loader.cache)
    }

    @MainActor func testCatalogMismatchAndAmbiguousMetadataRefuseNewAndOpenPages() async throws {
        let session = try make(first)
        let loader = ScheduleHistoryLoader(home: home)
        let file = URL(fileURLWithPath: session.directory).appendingPathComponent("session.json")
        let original = try Data(contentsOf: file)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var invalid = try [("id", second as Any), ("title", "Cafe\u{301}"), ("title", "New"),
                           ("project", "Other/Orchard"), ("cwd", "/other/Orchard"), ("interactive", false),
                           ("title", 3)].map { key, value in
            try JSONSerialization.data(withJSONObject: fields.merging([key: value]) { _, new in new })
        }
        invalid.append(Data("{\"tit\\u006ce\":\"Café\",".utf8) + original.dropFirst())
        for data in invalid {
            try original.write(to: file, options: .atomic)
            let prior = try await loader.open(session, number: 0)
            try data.write(to: file, options: .atomic)
            XCTAssertFalse(prior.origin.current)
            do { _ = try await loader.open(session, number: 1); XCTFail("Accepted changed metadata") }
            catch { XCTAssertNil(loader.page); XCTAssertNil(loader.cache) }
        }
        try original.write(to: file, options: .atomic)
        let wrongHome = FreehandHome(path: root.appendingPathComponent("other").path)
        XCTAssertThrowsError(try ScheduleSession.open(home: wrongHome, session: session, cached: nil))
        let copy = root.appendingPathComponent("copy")
        try FileManager.default.moveItem(at: file, to: copy)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: copy)
        XCTAssertThrowsError(try ScheduleSession.open(home: home, session: session, cached: nil))
    }

    @MainActor func testCloseAfterSuccessfulReadBeforeMainActorCommit() async throws {
        let session = try make(first)
        let loader = ScheduleHistoryLoader(home: home)
        var finished = false
        do {
            _ = try await loader.open(session, number: 0, beforePublish: {
                finished = true
                loader.close()
            })
            XCTFail("Closed page was published")
        } catch is CancellationError {}
        XCTAssertTrue(finished)
        XCTAssertNil(loader.page)
        XCTAssertNil(loader.cache)
    }

    @MainActor func testLateCompletionCannotPublishAfterSwitchCloseOrCallerCancellation() async throws {
        let a = try make(first), b = try make(second)
        let loader = ScheduleHistoryLoader(home: home)
        for change in ["page", "session", "close", "cancel"] {
            _ = try await loader.open(a, number: 1)
            let previous = try XCTUnwrap(loader.cache)
            let ready = expectation(description: "Reader paused")
            let gate = AsyncStream<Void>.makeStream()
            let pending = Task {
                try await loader.open(a, number: 0, afterRead: {
                    XCTAssertFalse(Thread.isMainThread)
                    ready.fulfill()
                    // A detached waiter ignores cancellation until explicitly released.
                    await Task.detached { for await _ in gate.stream {} }.value
                    XCTAssertTrue(Task.isCancelled)
                })
            }
            await fulfillment(of: [ready], timeout: 5)
            XCTAssertNil(loader.page)
            switch change {
            case "page": _ = try await loader.open(a, number: 1)
            case "session": _ = try await loader.open(b, number: 0)
            case "close": loader.close()
            default: pending.cancel()
            }
            gate.continuation.finish()
            do { _ = try await pending.value; XCTFail("Published cancelled request") }
            catch is CancellationError {}
            switch change {
            case "page":
                XCTAssertTrue(previous === loader.cache)
                XCTAssertEqual(loader.page?.content.messages.first?.text, "\(first) Q1")
            case "session": XCTAssertEqual(loader.page?.content.messages.first?.text, "\(second) Q6")
            default: XCTAssertNil(loader.page); XCTAssertNil(loader.cache)
            }
        }
    }

    @MainActor func testMetadataChangeBeforePublicationAndInvalidPageClearOldResult() async throws {
        let session = try make(first)
        let loader = ScheduleHistoryLoader(home: home)
        let previous = try await loader.open(session, number: 0)
        for invalid in [Int.max, -1, 2] {
            do { _ = try await loader.open(session, number: invalid); XCTFail("Accepted invalid page") }
            catch ScheduleJournalPage.Failure.invalidRange {}
            XCTAssertNil(loader.page)
        }
        XCTAssertFalse(previous.origin.current)
        let metadata = URL(fileURLWithPath: session.directory).appendingPathComponent("session.json")
        do {
            _ = try await loader.open(session, number: 1, afterRead: {
                do { try FileManager.default.removeItem(at: metadata) } catch { XCTFail("Fixture deletion failed") }
            })
            XCTFail("Published stale page")
        } catch WorkspaceError.journalChanged {}
        XCTAssertNil(loader.page)
        XCTAssertNil(loader.cache)
    }
}
