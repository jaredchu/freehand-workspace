import XCTest
@testable import ScheduleBridge
@testable import FreehandWorkspace

final class ScheduleDraftStoreTests: XCTestCase {
    private let password = "fictional fixture only"
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("drafts.v1") }
    private let clock = ScheduleDraft.demoDate
    private let agent = ScheduleDraft(id: "never-register", name: "Confidential sample", prompt: "Nội dung riêng tư")

    override func setUpWithError() throws {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let resolved = try XCTUnwrap(realpath(tmp, nil))
        defer { free(resolved) }
        let root = URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent(UUID().uuidString)
        folder = root.appendingPathComponent("workspace-preview-drafts")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        if let folder { try FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    }

    private func library(create: Bool = false) throws -> ScheduleDraftStore {
        try ScheduleDraftStore.openLibrary(path: folder.path, password: password, create: create)
    }

    private func engine(_ input: Data) throws -> Data {
        guard let path = ProcessInfo.processInfo.environment["WORKSPACE_TEST_PREVIEW"] else {
            throw XCTSkip("Use a trusted staged Preview")
        }
        let resources = try XCTUnwrap(Bundle(path: path)?.resourceURL)
        return try ScheduleCapture.checkDraft(input, resources: resources)
    }

    private func makeReview(_ value: ScheduleDraft) throws -> ScheduleDraftBook.Review {
        let book = ScheduleDraftBook()
        return try XCTUnwrap(book.review(value, in: book.new(project: nil), now: clock))
    }

    private func firstSave() async throws -> ScheduleDraftStore {
        let review = try makeReview(agent)
        let check = try await ScheduleDraftCheck.validate(review, engine: engine)
        return try await library(create: true).saving(review, checked: check, engine: engine)
    }

    @MainActor func testReopenCompareAndRestoreWithAnotherDraft() async throws {
        _ = try await firstSave()
        let bytes = try Data(contentsOf: file)
        for value in [agent.name, agent.id, agent.prompt, agent.project, agent.model, password] {
            XCTAssertNil(bytes.range(of: Data(value.utf8)))
        }
        XCTAssertThrowsError(try ScheduleDraftStore.openLibrary(path: folder.path, password: "incorrect password", create: false))
        XCTAssertThrowsError(try library(create: true))
        let book = ScheduleDraftBook(folder: folder.path)
        XCTAssertTrue(book.locked)
        try await book.unlock(password: password, create: false)
        XCTAssertEqual(book.drafts, [agent])
        var changed = agent
        changed.prompt = "\u{1c}\u{1d}Edited\r\nMarkdown\u{1e}\u{1f}"
        let edit = try XCTUnwrap(book.review(changed, in: book.edit(agent), now: clock))
        XCTAssertEqual(edit.proposed.prompt, "Edited\nMarkdown")
        XCTAssertFalse(book.save(edit))
        let match = try await ScheduleDraftCheck.validate(edit, engine: engine)
        let second = try await library().saving(edit, checked: match, engine: engine)
        let script = try makeReview(ScheduleDraft(id: "sample", name: "Script", kind: .script, prompt: "not stored"))
        let check = try await ScheduleDraftCheck.validate(script, engine: engine)
        _ = try await second.saving(script, checked: check, engine: engine)
        book.lock()
        XCTAssertTrue(book.drafts.isEmpty)
        try await book.unlock(password: password, create: false)
        XCTAssertEqual(book.drafts, [edit.proposed, script.proposed])
        let prior = try XCTUnwrap(book.restore(book.drafts[0]))
        let restore = try XCTUnwrap(book.review(prior.initial, in: prior, now: clock))
        XCTAssertEqual(restore.editor.previous, edit.proposed)
        let verified = try await ScheduleDraftCheck.validate(restore, engine: engine)
        _ = try await library().saving(restore, checked: verified, engine: engine)
        XCTAssertEqual(try library().drafts, [agent, script.proposed])
        XCTAssertEqual(try library().previous(agent.id), edit.proposed)
    }

    func testMissingUnmatchedAndStaleChecksAndEngineMismatchNeverPublish() async throws {
        let store = try library(create: true)
        let review = try makeReview(agent)
        let stale = try await ScheduleDraftCheck.validate(makeReview(agent), engine: engine)
        for bad in [nil, try ScheduleDraftCheck(review), stale] {
            do {
                _ = try await store.saving(review, checked: bad, engine: { _ in XCTFail(); return Data() })
                XCTFail()
            } catch ScheduleDraftStore.Failure.validation {}
        }
        let valid = try await ScheduleDraftCheck.validate(review, engine: engine)
        do {
            _ = try await store.saving(review, checked: valid, engine: { _ in Data("{}".utf8) })
            XCTFail()
        } catch ScheduleDraftCheck.Failure.mismatch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testTwoCreatorsAndTwoEditorsDoNotClobber() async throws {
        let empty = try library(create: true)
        let first = try await firstSave()
        let other = try makeReview(ScheduleDraft(id: "sample", name: "Test", kind: .script))
        let valid = try await ScheduleDraftCheck.validate(other, engine: engine)
        do {
            _ = try await empty.saving(other, checked: valid, engine: engine)
            XCTFail()
        } catch ScheduleDraftStore.Failure.conflict {}
        let stale = try library()
        _ = try await first.saving(other, checked: valid, engine: engine)
        let before = try Data(contentsOf: file)
        do {
            _ = try await stale.saving(other, checked: valid, engine: engine)
            XCTFail()
        } catch ScheduleDraftStore.Failure.conflict {}
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testInterruptedPublishPreservesOldBytesAndTamperingFailsClosed() async throws {
        let store = try await firstSave()
        let bytes = try Data(contentsOf: file)
        let other = try makeReview(ScheduleDraft(id: "sample", name: "Test", kind: .script))
        let valid = try await ScheduleDraftCheck.validate(other, engine: engine)
        do {
            _ = try await store.saving(other, checked: valid, engine: engine, beforePublish: { throw CancellationError() })
            XCTFail()
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try library().drafts, [agent])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [file.lastPathComponent])
        var damaged = bytes
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: file)
        XCTAssertThrowsError(try library())
        XCTAssertThrowsError(try library(create: true))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }

    func testBusyLockAndDirectoryReplacementAbortWithoutPublishing() async throws {
        let store = try await firstSave()
        let bytes = try Data(contentsOf: file)
        let other = try makeReview(ScheduleDraft(id: "other", name: "Test", kind: .script))
        let valid = try await ScheduleDraftCheck.validate(other, engine: engine)
        let fd = open(folder.path, O_DIRECTORY | O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        do {
            _ = try await store.saving(other, checked: valid, engine: engine)
            XCTFail()
        } catch ScheduleDraftStore.Failure.conflict {}
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        let moved = folder.deletingLastPathComponent().appendingPathComponent("moved")
        do {
            _ = try await store.saving(other, checked: valid, engine: engine, beforePublish: {
                try FileManager.default.moveItem(at: self.folder, to: moved)
                try FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            })
            XCTFail()
        } catch ScheduleDraftStore.Failure.conflict {}
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(file.lastPathComponent)), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testForbidSharedDirectoriesAndLinks() throws {
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertThrowsError(try library(create: true))
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try manager.createSymbolicLink(atPath: file.path, withDestinationPath: "missing")
        XCTAssertThrowsError(try library(create: true))
        let alias = folder.deletingLastPathComponent().appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: folder.deletingLastPathComponent())
        XCTAssertThrowsError(try ScheduleDraftStore.openLibrary(path: alias.path + "/workspace-preview-drafts", password: password, create: true))
    }
}
