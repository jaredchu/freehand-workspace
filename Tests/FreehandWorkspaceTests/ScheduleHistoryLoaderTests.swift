import XCTest
import FreehandCore
@testable import ScheduleBridge
@testable import FreehandWorkspace

final class ScheduleHistoryLoaderTests: XCTestCase {
    private var root: URL!
    private var home: FreehandHome!
    private let first = "20261231-100000-aaaaaa"
    private let second = "20261231-100001-bbbbbb"

    override func setUpWithError() throws {
        // Use the canonical test root; the draft store refuses symlink ancestors.
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let resolved = try XCTUnwrap(realpath(tmp, nil))
        defer { free(resolved) }
        root = URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent(UUID().uuidString)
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

    @MainActor private func displayed(_ model: PreviewModel) async throws -> UUID {
        for _ in 0..<500 {
            if let page = model.displayedPage { return page }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WorkspaceError.journalChanged
    }

    private func orchard() throws -> LocalSession {
        let session = try make(first)
        let dir = URL(fileURLWithPath: session.directory)
        let file = dir.appendingPathComponent("session.json")
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        fields["title"] = Conversation.releaseBuild.title
        fields["project"] = fields["cwd"]
        try JSONSerialization.data(withJSONObject: fields).write(to: file)
        return try SessionDiscovery.load(home: home, id: first)
    }

    @MainActor func testNativeDisplayToEncryptedDraftAndReopen() async throws {
        let events = Conversation.releaseBuild.sampleEvents(at: 1)
        let bytes = try events.reduce(into: Data()) { $0 += try JSONEncoder().encode($1) + Data([10]) }
        try await checkEncryptedReopen(bytes, excluded: "HIDDEN-CAPTION",
                                       expected: Conversation.releaseBuild.request(at: 1) + "\n\n```swift\nlet ready = true\n```")
    }

    @MainActor func testCLIStoppedAndQueuedMessagesThroughEncryptedReopen() async throws {
        let journal = """
        {"ts":8.1,"turn":0,"kind":"user","text":"<context>Internal</context>First","images":0}
        {"ts":8.2,"turn":1,"kind":"assistant","text":"Stopped fragment"}
        {"ts":8.3,"turn":1,"kind":"interrupt"}
        {"ts":8.4,"turn":1,"kind":"user","text":"Shared","context_only":true}
        {"ts":8.5,"turn":1,"kind":"user","text":"Question","images":0}
        {"ts":8.6,"turn":1,"kind":"user","text":"Ghi chú bổ sung","queued":true,"images":0}
        {"ts":8.7,"turn":2,"kind":"model_call","status":"completed","incomplete":null}
        {"ts":8.8,"turn":2,"kind":"assistant","text":"Reply"}

        """
        try await checkEncryptedReopen(Data(journal.utf8), excluded: "Stopped fragment", expected: "Question\n\nReply")
    }

    @MainActor private func checkEncryptedReopen(_ bytes: Data, excluded: String, expected: String) async throws {
        let session = try orchard()
        guard let path = ProcessInfo.processInfo.environment["WORKSPACE_TEST_PREVIEW"],
              let resources = Bundle(path: path)?.resourceURL else { throw XCTSkip("Requires staged Preview") }
        XCTAssertNil(PreviewModel(session: session, home: home).sampleLoader)
        let file = URL(fileURLWithPath: session.directory).appendingPathComponent("log/journal.jsonl")
        try bytes.write(to: file)
        let model = PreviewModel(session: session, home: home, sampleImport: true)
        model.load()
        let display = try await displayed(model)
        XCTAssertTrue(model.messages.contains { $0.text == excluded })
        var source = try await model.sampleConversation(for: display)
        XCTAssertFalse(source.messages.contains { $0.text == excluded })
        guard source.messages.count == 3 else { return XCTFail("Expected three selectable messages") }
        XCTAssertTrue(source.selected.isEmpty)
        XCTAssertTrue(source.reads.isEmpty)
        source.selected = [source.messages[2].id, source.messages[0].id]
        source.reads = ["context.md"]
        let imported = await source.checkedEditor()
        let editor = try XCTUnwrap(imported)
        let book = ScheduleDraftBook(folder: nil)
        let checked = await book.checkedReview(editor.initial, in: editor, now: ScheduleDraft.demoDate)
        let review = try XCTUnwrap(checked)
        XCTAssertTrue(review.proposed.prompt.utf8.elementsEqual(expected.utf8))
        let folder = root.appendingPathComponent("workspace-preview-drafts")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        func engine(_ input: Data) async throws -> Data { try ScheduleCapture.checkDraft(input, resources: resources) }
        let check = try await ScheduleDraftCheck.validate(review, engine: engine)
        XCTAssertTrue(check.toml.contains("enabled = false"))
        let password = "made up example only"
        let store = try ScheduleDraftStore.openLibrary(path: folder.path, password: password, create: true)
        _ = try await store.saving(review, checked: check, engine: engine)
        model.cancel()
        XCTAssertTrue(editor.revoked)
        try FileManager.default.removeItem(at: file)
        let restored = try ScheduleDraftStore.openLibrary(path: folder.path, password: password, create: false)
        XCTAssertEqual(restored.drafts, [review.proposed])
        XCTAssertEqual(restored.drafts.first?.reads, ["context.md"])
        XCTAssertEqual(restored.drafts.first?.prompt, expected)
    }

    @MainActor func testLockWhileRecheckingSaveDoesNotReopenLibrary() async throws {
        _ = try orchard()
        guard let path = ProcessInfo.processInfo.environment["WORKSPACE_TEST_PREVIEW"],
              let resources = Bundle(path: path)?.resourceURL else { throw XCTSkip("Requires staged Preview") }
        let folder = root.appendingPathComponent("workspace-preview-drafts")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let book = ScheduleDraftBook(folder: folder.path)
        let password = "fictional fixture only"
        try await book.unlock(password: password, create: true)
        let draft = ScheduleDraft(id: "example-only", name: "Sample", prompt: "Question")
        let review = try XCTUnwrap(book.review(draft, in: book.new(project: nil), now: ScheduleDraft.demoDate))
        let check = try await ScheduleDraftCheck.validate(review) { input in
            try ScheduleCapture.checkDraft(input, resources: resources)
        }
        do {
            try await book.persist(review, checked: check) { input in
                await MainActor.run { book.lock() }
                return try ScheduleCapture.checkDraft(input, resources: resources)
            }
            XCTFail("Consumed a late result after lock")
        } catch ScheduleDraftStore.Failure.uncertain {}
        XCTAssertTrue(book.locked)
        XCTAssertTrue(book.drafts.isEmpty)
        try await book.unlock(password: password, create: false)
        XCTAssertEqual(book.drafts, [review.proposed])
    }

    @MainActor func testIdenticalJournalReplacementBetweenDisplayAndClickBlocksPicker() async throws {
        let session = try orchard()
        let model = PreviewModel(session: session, home: home, sampleImport: true)
        model.load()
        let page = try await displayed(model)
        let file = URL(fileURLWithPath: session.directory).appendingPathComponent("log/journal.jsonl")
        try Data(contentsOf: file).write(to: file, options: .atomic)
        do { _ = try await model.sampleConversation(for: page); XCTFail("Imported from different snapshot") }
        catch WorkspaceError.journalChanged {}
        XCTAssertNil(model.sampleLoader?.page)
        model.load()
        let fresh = try await displayed(model)
        XCTAssertNotEqual(fresh, page)
        let source = try await model.sampleConversation(for: fresh)
        XCTAssertEqual(source.messages.count, 30)
        model.show(page: 1)
        XCTAssertNil(model.displayedPage)
        XCTAssertFalse(source.current)
        let older = try await displayed(model)
        let olderSource = try await model.sampleConversation(for: older)
        XCTAssertEqual(olderSource.messages.count, 10)
        try await model.jump(to: 20, whilePresented: { true })
        XCTAssertFalse(olderSource.current)
        do { _ = try await model.sampleConversation(for: fresh); XCTFail("Old page revived") }
        catch WorkspaceError.journalChanged {}
        let jumped = try await model.sampleConversation(for: XCTUnwrap(model.displayedPage))
        model.findQuery = "Q1"
        model.find()
        XCTAssertTrue(model.findBusy)
        do { _ = try await model.sampleConversation(for: XCTUnwrap(model.displayedPage)); XCTFail("Import during Find") }
        catch WorkspaceError.journalChanged {}
        for _ in 0..<500 where model.findBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(jumped.current)
        model.cancel()
        XCTAssertNil(model.sampleLoader?.cache)
    }

    @MainActor func testNavigationOrCloseDuringPickerReadRevokesRequest() async throws {
        let session = try orchard()
        for close in [false, true] {
            let model = PreviewModel(session: session, home: home, sampleImport: true)
            model.load()
            let page = try await displayed(model)
            let ready = expectation(description: "Read completed")
            let gate = AsyncStream<Void>.makeStream()
            let work = Task {
                try await model.sampleConversation(for: page) {
                    ready.fulfill()
                    await Task.detached { for await _ in gate.stream {} }.value
                }
            }
            await fulfillment(of: [ready], timeout: 5)
            if close { model.cancel() } else { model.show(page: 1) }
            gate.continuation.finish()
            do { _ = try await work.value; XCTFail("Opened obsolete picker") } catch is CancellationError {}
            XCTAssertNil(model.sampleLoader?.page)
            model.cancel()
        }
    }

    @MainActor func testSlowProbeCannotBlockRevocationOrReviveSelection() async throws {
        _ = try orchard()
        let started = expectation(description: "Probe started")
        let gate = DispatchSemaphore(value: 0)
        let origin = ScheduleConversation.Origin {
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            _ = gate.wait(timeout: .now() + 5)
            return true
        }
        var source = ScheduleConversation(.releaseBuild, records: [(1, .init(kind: "user", text: "Sample"))], origin: origin)
        source.selected = [try XCTUnwrap(source.messages.first).id]
        source.reads = ["context.md"]
        let work = Task { await source.checkedEditor() }
        await fulfillment(of: [started], timeout: 3)
        let start = ContinuousClock.now
        origin.invalidate()
        gate.signal()
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        let result = await work.value
        XCTAssertNil(result)
        XCTAssertTrue(origin.revoked)
    }
}

extension ScheduleHistoryLoaderTests {
    @MainActor func testCLIProjectIsAnExactSampleRootNotTitleOrInheritedPermissions() async throws {
        let directory = URL(fileURLWithPath: try make(first).directory)
        let file = directory.appendingPathComponent("session.json")
        let journal = """
        {"ts":1790000000.1,"turn":0,"kind":"user","text":"<context>Private</context>Question","images":0}
        {"ts":1790000000.2,"turn":1,"kind":"user","text":"Image caption","images":1}
        {"ts":1790000001.5,"turn":2,"kind":"user","text":"Chỉ văn bản","images":0}
        {"ts":1790000001.6,"turn":3,"kind":"model_call","status":"completed","incomplete":null}
        {"ts":1790000001.6,"turn":3,"kind":"assistant","text":"Answer"}

        """
        try Data(journal.utf8).write(to: directory.appendingPathComponent("log/journal.jsonl"))
        for project in ScheduleDraft.projects {
            let path = home.path + "/" + project
            var fields: [String: Any] = ["id": first, "project": path, "cwd": path, "interactive": true,
                                         "created": "2026-12-31T10:00:00+0700", "reads": ["README.md"], "model": "other"]
            if project == "Harbor" { fields["title"] = Conversation.releaseBuild.title }
            try JSONSerialization.data(withJSONObject: fields).write(to: file)
            let session = try SessionDiscovery.load(home: home, id: first)
            let model = PreviewModel(session: session, home: home, sampleImport: true)
            model.load()
            let display = try await displayed(model)
            var source = try await model.sampleConversation(for: display)
            XCTAssertEqual(source.messages.map(\.text), ["Chỉ văn bản", "Answer"])
            XCTAssertTrue(source.reads.isEmpty)
            XCTAssertTrue(source.selected.isEmpty)
            source.selected = [source.messages[0].id]
            XCTAssertNil(source.proposal)
            source.reads = ["context.md"]
            let result = await source.checkedEditor()
            let draft = try XCTUnwrap(result).initial
            XCTAssertEqual(draft.prompt, "Chỉ văn bản")
            XCTAssertEqual(draft.project, project)
            XCTAssertEqual(draft.model, "gpt-6-astra")
            XCTAssertEqual(draft.reads, ["context.md"])
            model.cancel()
        }
    }

    @MainActor func testUnknownMissingAndWorktreeMappingsDoNotOpenPicker() async throws {
        let file = URL(fileURLWithPath: try make(first).directory).appendingPathComponent("session.json")
        let path = home.path + "/Orchard", other = home.path + "/Other/Orchard"
        let pairs: [(String?, String)] = [(nil, path), ("Orchard", path), (path, other), (other, other),
                                          (other, path), (path + "/.", path + "/."), (path.lowercased(), path.lowercased())]
        for (project, cwd) in pairs {
            let fields: [String: Any] = ["id": first, "project": project as Any, "cwd": cwd,
                                         "interactive": true, "title": Conversation.releaseBuild.title]
            try JSONSerialization.data(withJSONObject: fields).write(to: file)
            let session = try SessionDiscovery.load(home: home, id: first)
            let model = PreviewModel(session: session, home: home, sampleImport: true)
            model.load()
            let page = try await displayed(model)
            do { _ = try await model.sampleConversation(for: page); XCTFail("Mapped unrelated folder") }
            catch WorkspaceError.journalChanged {}
            XCTAssertNil(model.sampleLoader?.page)
            model.cancel()
        }
    }
}
