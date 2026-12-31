import XCTest
@testable import FreehandWorkspace

final class NativeServiceRehearsalTests: XCTestCase {
    private typealias Ledger = NativeRunLedger
    private let slot = Date(timeIntervalSince1970: 1_735_689_600)
    private var earlier: Date { slot.addingTimeInterval(-60) }
    private var tomorrow: Date { slot.addingTimeInterval(86_400) }
    private let id = UUID()
    private var folder: URL!

    override func setUpWithError() throws {
        let tmp = try XCTUnwrap(realpath(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(), nil))
        defer { free(tmp) }
        folder = URL(fileURLWithPath: String(cString: tmp)).appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("workspace-run-rehearsal")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        if let folder { try FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    }

    private func open(_ create: Bool = false) throws -> Ledger {
        try Ledger.open(path: folder.path, password: "offline synthetic only", create: create)
    }

    private func approval(_ revision: Int = 1) throws -> RehearsalApproval {
        let draft = NativeDraft(id: id, revision: revision, plan: NativePlan(name: "Sample", project: "/Harbor",
            time: "00:00", zone: "Etc/UTC", model: "sample", prompt: "Not executed"))
        return try XCTUnwrap(RehearsalApproval(reviewed: draft, current: draft))
    }

    private func fixture() throws -> (Ledger, RehearsalApproval, Ledger.Permit) {
        var book = try open(true)
        let approval = try approval()
        try book.register(approval, at: earlier)
        let permit = try book.issue(approval, at: earlier, expires: tomorrow)
        try book.setPaused(false, id: id, at: earlier)
        return (book, approval, permit)
    }

    func testRegistrationAndResumeAreNotAuthority() throws {
        let plan = try approval()
        var book = try open(true)
        try book.register(plan, at: earlier)
        XCTAssertThrowsError(try book.setPaused(false, id: id, at: earlier))
        XCTAssertThrowsError(try book.issue(approval(2), at: earlier, expires: tomorrow))
        XCTAssertThrowsError(try book.issue(plan, at: earlier, expires: earlier))
        XCTAssertThrowsError(try book.issue(plan, at: earlier, expires: earlier.addingTimeInterval(604801)))
        let permit = try book.issue(plan, at: earlier, expires: tomorrow)
        XCTAssertNil(try book.tick(id, at: slot, approval: plan, permit: permit))
        try book.setPaused(false, id: id, at: earlier)
        XCTAssertThrowsError(try book.tick(id, at: slot, approval: plan))
        XCTAssertThrowsError(try book.tick(id, at: slot, approval: approval(2), permit: permit))
        var stale = try open()
        try book.revoke(permit, id: id, at: earlier)
        XCTAssertThrowsError(try stale.tick(id, at: slot, approval: plan, permit: permit))
        let replacement = try book.issue(plan, at: earlier, expires: tomorrow)
        XCTAssertNotEqual(permit.id, replacement.id)
        try book.setPaused(false, id: id, at: earlier)
        XCTAssertThrowsError(try book.tick(id, at: slot, approval: plan, permit: permit))
        XCTAssertThrowsError(try book.revoke(permit, id: id, at: slot))
        XCTAssertTrue(try open().history(id).isEmpty)
    }

    func testExpiredWakeCannotBeRevivedByClockRollback() throws {
        let (start, plan, permit) = try fixture()
        var book = start
        XCTAssertThrowsError(try book.tick(id, at: tomorrow, approval: plan, permit: permit))
        var restored = try open()
        XCTAssertNil(try restored.monitor(id, at: slot).expires)
        XCTAssertThrowsError(try restored.setPaused(false, id: id, at: earlier))
        XCTAssertThrowsError(try restored.issue(plan, at: earlier, expires: tomorrow))
        XCTAssertNil(try restored.tick(id, at: slot, approval: plan, permit: permit))
    }

    func testExpiredResumeAndStaleRecoveryAreRejected() throws {
        let (start, _, _) = try fixture()
        var book = start
        try book.setPaused(true, id: id, at: slot)
        XCTAssertThrowsError(try book.setPaused(false, id: id, at: tomorrow))
        var reopened = try open()
        XCTAssertThrowsError(try reopened.setPaused(false, id: id, at: slot))
        let snapshot = try reopened.monitor(id, at: slot)
        XCTAssertTrue(snapshot.paused)
        XCTAssertNil(snapshot.expires)
        XCTAssertTrue(snapshot.clockBehind)
    }

    func testWorkerWakeRejectsExpiryAndOldPermitAfterReplacement() async throws {
        let (start, plan, permit) = try fixture()
        do {
            _ = try await NativeServiceRehearsal.wake(ledger: start, approval: plan, permit: permit, at: tomorrow)
            XCTFail("Expired permit accepted")
        } catch Ledger.Failure.unauthorized {}
        var restored = try open()
        let snapshot = try restored.monitor(id, at: tomorrow)
        XCTAssertNil(snapshot.expires)
        XCTAssertTrue(snapshot.paused)
        XCTAssertTrue(snapshot.attempts.isEmpty)
        _ = try restored.issue(plan, at: tomorrow, expires: tomorrow.addingTimeInterval(172800))
        try restored.setPaused(false, id: id, at: tomorrow)
        do {
            _ = try await NativeServiceRehearsal.wake(ledger: restored, approval: plan, permit: permit,
                                                     at: tomorrow.addingTimeInterval(86400))
            XCTFail("Replaced permit accepted")
        } catch Ledger.Failure.unauthorized {}
        XCTAssertTrue(try open().history(id).isEmpty)
    }

    func testExpiryWhileUnresolvedCannotBeUndoneByLateCompletion() throws {
        let (start, plan, permit) = try fixture()
        var book = start
        let claim = try XCTUnwrap(book.tick(id, at: slot, approval: plan, permit: permit))
        try book.started(claim, approval: plan, at: slot)
        var stale = try open()
        do {
            _ = try book.tick(id, at: tomorrow, approval: plan, permit: permit)
            XCTFail("Open attempt must stay blocked")
        } catch Ledger.Failure.unresolved {}
        XCTAssertThrowsError(try stale.finish(claim, outcome: .succeeded, at: slot, approval: plan))
        var latest = try open()
        let pending = try latest.monitor(id, at: tomorrow)
        XCTAssertTrue(pending.paused)
        XCTAssertNil(pending.expires)
        XCTAssertTrue(try XCTUnwrap(pending.attempts.first).open)
        try latest.finish(claim, outcome: .succeeded, at: slot.addingTimeInterval(3), approval: plan)
        var restored = try open()
        XCTAssertNil(try restored.tick(id, at: slot, approval: plan, permit: permit))
        XCTAssertThrowsError(try restored.setPaused(false, id: id, at: earlier))
        XCTAssertEqual(try restored.history(id).last?.outcome, .succeeded)
        XCTAssertEqual(try restored.history(id).last?.permit, permit)
    }

    func testMonitorChecksPermitDownToTheSecond() throws {
        let (start, plan, permit) = try fixture()
        var book = start
        XCTAssertTrue(try book.monitor(id, at: earlier).currentPermit)
        try book.setPaused(true, id: id, at: earlier)
        let now = earlier.addingTimeInterval(10)
        let expiry = now.addingTimeInterval(60)
        let snapshot = try book.monitor(id, at: earlier)
        XCTAssertNotNil(snapshot.expires)
        var next = try open()
        try next.revoke(permit, id: id, at: now)
        _ = try next.issue(plan, at: now, expires: expiry)
        try next.setPaused(false, id: id, at: now)
        XCTAssertFalse(try next.monitor(id, at: earlier).currentPermit)
        XCTAssertEqual(try next.monitor(id, at: earlier).status, "Blocked · no current permit")
    }

    func testOwnerReviewPreservesUnknownAndRequiresNewDecisionWithoutReplay() throws {
        let (start, plan, permit) = try fixture()
        var book = start
        let claim = try XCTUnwrap(book.tick(id, at: slot, approval: plan, permit: permit))
        let early = try XCTUnwrap(book.history(id).last)
        try book.started(claim, approval: plan, at: slot)
        try book.requestStop(claim, approval: plan, reason: .cancel, at: slot)
        var recovered = try open()
        let reviewed = try XCTUnwrap(recovered.history(id).last)
        let blocked = try recovered.monitor(id, at: tomorrow)
        XCTAssertEqual(blocked.status, "Blocked · unresolved attempt")
        XCTAssertEqual(blocked.attempts.first?.stop, .cancel)
        XCTAssertFalse(String(reflecting: blocked).contains(claim.owner.uuidString))
        XCTAssertFalse(String(reflecting: blocked).contains(permit.id.uuidString))
        XCTAssertThrowsError(try recovered.revoke(permit, id: id, at: tomorrow))
        XCTAssertThrowsError(try recovered.acknowledgeUnknown(early, confirmedStopped: true, at: tomorrow))
        XCTAssertThrowsError(try recovered.acknowledgeUnknown(reviewed, confirmedStopped: false, at: tomorrow))
        XCTAssertThrowsError(try recovered.acknowledgeUnknown(reviewed, confirmedStopped: true, at: earlier))
        try recovered.acknowledgeUnknown(reviewed, confirmedStopped: true, at: tomorrow)
        var next = try open()
        let monitor = try next.monitor(id, at: tomorrow)
        XCTAssertTrue(monitor.paused)
        XCTAssertNil(monitor.expires)
        let row = try XCTUnwrap(monitor.attempts.first)
        XCTAssertEqual(row.title, "Unknown · reviewed")
        XCTAssertNil(row.outcome)
        XCTAssertNil(row.finished)
        XCTAssertEqual(row.acknowledged, tomorrow)
        XCTAssertThrowsError(try next.finish(claim, outcome: .succeeded, at: tomorrow, approval: plan))
        XCTAssertThrowsError(try next.acknowledgeUnknown(reviewed, confirmedStopped: true, at: tomorrow))
        XCTAssertThrowsError(try next.setPaused(false, id: id, at: tomorrow))
        let fresh = try next.issue(plan, at: tomorrow, expires: tomorrow.addingTimeInterval(172800))
        try next.setPaused(false, id: id, at: tomorrow)
        XCTAssertNil(try next.tick(id, at: tomorrow, approval: plan, permit: fresh))
        XCTAssertThrowsError(try next.tick(id, at: slot, approval: plan, permit: fresh))
        XCTAssertNotNil(try next.tick(id, at: tomorrow.addingTimeInterval(86400), approval: plan, permit: fresh))
        XCTAssertEqual(try open().monitor(id, at: tomorrow).attempts.map(\.title), ["Unknown · unresolved", "Unknown · reviewed"])
    }

    func testOwnerCannotOverwriteLateTerminalResult() throws {
        let (start, plan, permit) = try fixture()
        var book = start
        let claim = try XCTUnwrap(book.tick(id, at: slot, approval: plan, permit: permit))
        var stale = try open()
        let review = try XCTUnwrap(stale.history(id).last)
        try book.finish(claim, outcome: .failed, at: slot, approval: plan)
        XCTAssertThrowsError(try stale.acknowledgeUnknown(review, confirmedStopped: true, at: tomorrow))
        XCTAssertEqual(try open().history(id).last?.outcome, .failed)
    }

    func testCancelledCallerDoesNotInterruptAcceptedCancellation() async throws {
        let (book, plan, permit) = try fixture()
        let now = slot
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await NativeServiceRehearsal.wake(ledger: book, approval: plan, permit: permit, at: now)
        }
        do { _ = try await cancelled.value; XCTFail() } catch is CancellationError {}
        XCTAssertTrue(try open().history(id).isEmpty)
        let receipt = try await NativeServiceRehearsal.wake(ledger: book, approval: plan, permit: permit, at: slot)
        let accepted = try XCTUnwrap(receipt)
        let control = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await accepted.cancel()
            return try await accepted.wait()
        }
        let result = try await control.value
        XCTAssertEqual(result.outcome, .cancelled)
        XCTAssertEqual(result.stopRequested, .cancel)
        XCTAssertEqual(try open().history(id).last, result)
    }

    func testRejectOutOfOrderEventsWithinOneMinute() throws {
        let (initial, plan, permit) = try fixture()
        var book = initial
        let claim = try XCTUnwrap(book.tick(id, at: slot.addingTimeInterval(1), approval: plan, permit: permit))
        XCTAssertThrowsError(try book.started(claim, approval: plan, at: slot))
        let start = slot.addingTimeInterval(2), stop = slot.addingTimeInterval(3)
        try book.started(claim, approval: plan, at: start)
        XCTAssertThrowsError(try book.finish(claim, outcome: .succeeded, at: slot, approval: plan))
        XCTAssertThrowsError(try book.requestStop(claim, approval: plan, reason: .cancel, at: slot))
        try book.requestStop(claim, approval: plan, reason: .cancel, at: stop)
        var restored = try open()
        let pending = try XCTUnwrap(restored.history(id).last)
        XCTAssertEqual(pending.stopTime, stop)
        XCTAssertThrowsError(try restored.acknowledgeUnknown(pending, confirmedStopped: true, at: start))
        XCTAssertThrowsError(try restored.finish(claim, outcome: .cancelled, at: start, approval: plan))
        XCTAssertTrue(try XCTUnwrap(open().history(id).last).open)
        try restored.finish(claim, outcome: .cancelled, at: stop, approval: plan)
        XCTAssertEqual(try open().history(id).last?.outcome, .cancelled)
    }

    func testMissingAdmissionStampFailsOnReopen() throws {
        let (initial, plan, permit) = try fixture()
        var book = initial
        _ = try XCTUnwrap(book.tick(id, at: slot, approval: plan, permit: permit))
        let (file, bytes) = try EncryptedDraftFile.unlock(.rehearsal, path: folder.path,
                                                          password: "offline synthetic only", create: false)
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(bytes)) as? [[String: Any]])
        var history = try XCTUnwrap(records[0]["history"] as? [[String: Any]])
        XCTAssertNotNil(history[0].removeValue(forKey: "permit"))
        records[0]["history"] = history
        _ = try file.saving(JSONSerialization.data(withJSONObject: records))
        XCTAssertThrowsError(try open()) { guard case Ledger.Failure.invalid = $0 else { return XCTFail() } }
    }

    func testLiveFixtureCannotReportSuccessOverExpiredLedger() async throws {
        let (book, plan, permit) = try fixture()
        let receipt = try await NativeServiceRehearsal.wake(ledger: book, approval: plan, permit: permit, at: slot)
        let accepted = try XCTUnwrap(receipt)
        var other = try open()
        XCTAssertThrowsError(try other.tick(id, at: tomorrow, approval: plan, permit: permit)) {
            guard case Ledger.Failure.unresolved = $0 else { return XCTFail() }
        }
        do { _ = try await accepted.wait(); XCTFail("Late completion accepted") }
        catch NativeRehearsalWorker.Failure.uncertain {}
        let snapshot = try open().monitor(id, at: tomorrow)
        XCTAssertTrue(snapshot.paused)
        XCTAssertNil(snapshot.expires)
        XCTAssertTrue(try XCTUnwrap(snapshot.attempts.first).open)
    }
}
