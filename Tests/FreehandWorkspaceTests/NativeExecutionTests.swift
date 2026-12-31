import XCTest
@testable import FreehandWorkspace

final class NativeExecutionTests: XCTestCase {
    private final class Keys: ExecutionFixtureKeys, @unchecked Sendable {
        private let lock = NSLock()
        private var key: ExecutionFixtureKey? = .init()
        private let slot: UUID
        init(slot: UUID) { self.slot = slot }
        func read(slot: UUID) throws -> ExecutionFixtureKey {
            try lock.withLock {
                guard self.slot == slot, let key else { throw NativeRunLedger.Failure.missing }
                return key
            }
        }
        func set(_ next: ExecutionFixtureKey?) { lock.withLock { key = next } }
    }

    private let due = Date(timeIntervalSince1970: 1_735_689_600)
    private var before: Date { due.addingTimeInterval(-60) }
    private var later: Date { due.addingTimeInterval(86_400) }
    private let draft = NativeDraft(id: UUID(), revision: 1, plan: NativePlan(name: "Synthetic",
        project: "/fiction/Harbor", time: "00:00", zone: "Etc/UTC", access: .read,
        model: "sample", prompt: "Never send this fixture"))
    private let slot = UUID()
    private lazy var keys = Keys(slot: slot)
    private var folder: URL!
    private var service: NativeExecution { bound(to: draft) }
    private func bound(to item: NativeDraft) -> NativeExecution {
        let fingerprint = RehearsalApproval(reviewed: item, current: item)
        return NativeExecution(path: folder.path, slot: slot, keys: keys) { _ in fingerprint }
    }
    private var file: URL { folder.appendingPathComponent("drafts.v1") }

    override func setUpWithError() throws {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        folder = URL(fileURLWithPath: tmp).resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("workspace-execution-fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        if let folder { try FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    }

    private func prepared() throws {
        try service.initialize()
        try service.prepare(draft, at: before)
    }

    private func approve() throws -> NativeExecution.Receipt {
        try service.approve(reviewed: draft, at: before, expires: later)
    }

    func testCLISaveEditAndDeleteAreNotGrantOperations() async throws {
        let home = folder.deletingLastPathComponent().path
        @Sendable func library(_ create: Bool = false) throws -> NativeDraftStore {
            try NativeDraftStore.openLibrary(home: home, password: "synthetic library", create: create)
        }
        let service = NativeExecution(path: folder.path, slot: slot, keys: keys) { id in
            guard let item = try library().drafts.first(where: { $0.id == id }) else { return nil }
            return RehearsalApproval(reviewed: item, current: item)
        }
        let blank = try library(true)
        let job = NativePlan(name: "Script", project: "/fiction/Harbor", kind: .script,
                             time: "00:00", zone: "Etc/UTC", executable: "/fiction/example")
        _ = try NativeScheduleCLI.prepare(.create(job), in: blank, projects: [job.project], now: before).approve(in: blank)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let saved = try library(), original = try XCTUnwrap(saved.drafts.first)
        try service.initialize()
        try service.prepare(original, at: before)
        XCTAssertNil(try service.receipt(original.id))
        let receipt = try service.approve(reviewed: original, at: before, expires: later)
        try service.enable(receipt, at: before)
        let bytes = try Data(contentsOf: file)
        var edit = job
        edit.arguments = "other"
        _ = try NativeScheduleCLI.prepare(.update(original.id, 1, edit), in: saved,
                                           projects: [job.project], now: before).approve(in: saved)
        let updated = try library(), current = try XCTUnwrap(updated.drafts.first)
        XCTAssertEqual(current.revision, 2)
        do { _ = try await service.wake(receipt, at: due); XCTFail("Reused after edit") }
        catch NativeRunLedger.Failure.unauthorized {}
        _ = try updated.deleting(current)
        do { _ = try await service.wake(receipt, at: due); XCTFail("Reused after deletion") }
        catch NativeRunLedger.Failure.unauthorized {}
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        try service.revoke(receipt, at: due)
        XCTAssertNil(try service.receipt(original.id))
    }

    func testObsoletePreparationCannotOccupyTheVault() throws {
        try service.initialize()
        let revised = NativeDraft(id: draft.id, revision: 2, plan: draft.plan)
        let updated = bound(to: revised)
        XCTAssertThrowsError(try updated.prepare(draft, at: before)) {
            guard case NativeRunLedger.Failure.unauthorized = $0 else { return XCTFail() }
        }
        try updated.prepare(revised, at: before)
        XCTAssertEqual(try updated.monitor(draft.id, at: before).revision, 2)
    }

    func testSeparatePreparationApprovalEnableAndRestart() async throws {
        try prepared()
        XCTAssertNil(try service.receipt(draft.id))
        XCTAssertTrue(try service.monitor(draft.id, at: before).paused)
        let receipt = try approve()
        XCTAssertThrowsError(try approve())
        XCTAssertTrue(try service.monitor(draft.id, at: before).paused)
        let skipped = try await service.wake(receipt, at: before)
        XCTAssertNil(skipped)
        try service.enable(receipt, at: before)
        XCTAssertThrowsError(try service.enable(receipt, at: before))
        let restored = try XCTUnwrap(service.receipt(draft.id))
        let wake = try await service.wake(restored, at: due)
        let other = NativeDraft(id: UUID(), revision: 1, plan: draft.plan)
        XCTAssertThrowsError(try bound(to: other).prepare(other, at: due)) {
            guard case NativeRunLedger.Failure.invalid = $0 else { return XCTFail() }
        }
        let result = try await XCTUnwrap(wake).wait()
        XCTAssertEqual(result.outcome, .succeeded)
        let replay = try await service.wake(restored, at: due)
        XCTAssertNil(replay)
        let snapshot = try service.monitor(draft.id, at: due)
        XCTAssertEqual(snapshot.attempts.map(\.title), ["Succeeded"])
        XCTAssertNil(try Data(contentsOf: file).range(of: Data(draft.plan.prompt.utf8)))
    }

    func testChangedRevisionOrEffectiveInputCannotReuseDecision() async throws {
        try prepared()
        var changed = draft.plan
        changed.access = .none
        let edited = NativeDraft(id: draft.id, revision: draft.revision, plan: changed)
        let revised = NativeDraft(id: draft.id, revision: 2, plan: draft.plan)
        XCTAssertThrowsError(try bound(to: edited).approve(reviewed: draft, at: before, expires: later))
        XCTAssertThrowsError(try service.approve(reviewed: revised, at: before, expires: later))
        let stamp = try approve()
        XCTAssertThrowsError(try bound(to: edited).enable(stamp, at: before))
        XCTAssertThrowsError(try bound(to: revised).enable(stamp, at: before))
        try service.enable(stamp, at: before)
        for item in [edited, revised] {
            do { _ = try await bound(to: item).wake(stamp, at: due); XCTFail("Stale grant") }
            catch NativeRunLedger.Failure.unauthorized {}
        }
        try service.revoke(stamp, at: due)
        XCTAssertTrue(try service.monitor(draft.id, at: due).attempts.isEmpty)
        XCTAssertNil(try service.receipt(draft.id))
    }

    func testStaleDecisionAfterRevocationAndExpiry() async throws {
        try prepared()
        let first = try approve()
        try service.revoke(first, at: before)
        let second = try approve()
        XCTAssertThrowsError(try service.enable(first, at: before))
        XCTAssertThrowsError(try service.revoke(first, at: before))
        try service.enable(second, at: before)
        do { _ = try await service.wake(first, at: due); XCTFail() }
        catch NativeRunLedger.Failure.unauthorized {}
        do { _ = try await service.wake(second, at: later); XCTFail() }
        catch NativeRunLedger.Failure.unauthorized {}
        XCTAssertNil(try service.receipt(draft.id))
        XCTAssertThrowsError(try service.enable(second, at: before))
        XCTAssertTrue(try service.monitor(draft.id, at: later).paused)
    }

    func testMissingKeyWrongKeyAndNoPasswordFallback() throws {
        let original = try keys.read(slot: slot)
        keys.set(nil)
        XCTAssertThrowsError(try service.initialize())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        keys.set(original)
        XCTAssertThrowsError(try EncryptedDraftFile.unlock(.execution, path: folder.path,
                                                            password: "not an execution key", create: true))
        try prepared()
        let stored = try Data(contentsOf: file)
        for replacement in [nil, ExecutionFixtureKey()] {
            keys.set(replacement)
            XCTAssertThrowsError(try service.initialize())
            XCTAssertThrowsError(try approve())
            XCTAssertThrowsError(try service.monitor(draft.id, at: before))
            XCTAssertEqual(try Data(contentsOf: file), stored)
        }
        keys.set(original)
        let other = NativeExecution(path: folder.path, slot: UUID(), keys: keys, current: service.current)
        XCTAssertThrowsError(try other.monitor(draft.id, at: before))
        XCTAssertNil(try service.receipt(draft.id))
    }

    func testRevisionDisappearsDuringAdmission() async throws {
        try prepared()
        let stamp = try approve()
        try service.enable(stamp, at: before)
        // The first read (request) succeeds. The second (claim publication) fails.
        final class Once: @unchecked Sendable {
            let lock = NSLock()
            var used = false
            func take() -> Bool { lock.withLock { defer { used = true }; return !used } }
        }
        let once = Once(), source = service.current
        let race = NativeExecution(path: folder.path, slot: slot, keys: keys) { id in
            try once.take() ? source(id) : nil
        }
        do { _ = try await race.wake(stamp, at: due); XCTFail("Stale publication") }
        catch NativeRunLedger.Failure.unauthorized {}
        XCTAssertTrue(try service.monitor(draft.id, at: due).attempts.isEmpty)
    }

    func testCalendarOnlyRegistrationIsNotAllowedInExecutionVault() throws {
        try service.initialize()
        var ledger = try NativeRunLedger.execution(path: folder.path, slot: slot, keys: keys,
                                                   create: false, current: service.current)
        let rule = try XCTUnwrap(service.current(draft.id)).rule
        XCTAssertThrowsError(try ledger.register(draft.id, rule: rule, at: before)) {
            guard case NativeRunLedger.Failure.unauthorized = $0 else { return XCTFail() }
        }
        try service.prepare(draft, at: before)
        XCTAssertTrue(try service.monitor(draft.id, at: before).paused)
    }

    func testKeyLossBeforeClaimPublicationCannotAdmitWork() throws {
        try prepared()
        let receipt = try approve()
        try service.enable(receipt, at: before)
        let original = try keys.read(slot: slot)
        var ledger = try NativeRunLedger.execution(path: folder.path, slot: slot, keys: keys, create: false, current: service.current)
        let (approval, permit) = try XCTUnwrap(ledger.admission(draft.id))
        XCTAssertThrowsError(try ledger.tick(draft.id, at: due, approval: approval, permit: permit,
                                             beforePublish: { self.keys.set(nil) }))
        keys.set(original)
        XCTAssertTrue(try service.monitor(draft.id, at: due).attempts.isEmpty)
    }
}
