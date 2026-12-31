import Foundation
import FreehandCore
import XCTest
@testable import FreehandWorkspace

final class NativeRehearsalWorkerTests: XCTestCase {
    private typealias Ledger = NativeRunLedger
    private typealias Worker = NativeRehearsalWorker
    private let slot = Date(timeIntervalSince1970: 1_735_689_600)
    private let key = "fictional fixture only"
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

    private func draft(timeout: String = "10") -> NativeDraft {
        NativeDraft(id: UUID(), revision: 3, plan: NativePlan(name: "Synthetic", project: "/nonexistent/Harbor",
            time: "00:00", zone: "Etc/UTC", timeout: timeout, model: "fictional", prompt: "Café"))
    }

    private func open() throws -> Ledger { try Ledger.open(path: folder.path, password: key) }

    private func fixture(timeout: String = "10") throws -> (Ledger, RehearsalApproval, Ledger.Permit) {
        let sample = draft(timeout: timeout)
        let approval = try XCTUnwrap(RehearsalApproval(reviewed: sample, current: sample))
        var book = try Ledger.open(path: folder.path, password: key, create: true)
        let earlier = slot.addingTimeInterval(-60)
        try book.register(approval, at: earlier)
        let permit = try book.issue(approval, at: earlier, expires: slot.addingTimeInterval(172800))
        try book.setPaused(false, id: approval.id, at: earlier)
        return (book, approval, permit)
    }

    private func final(_ worker: Worker, _ claim: Ledger.Claim) async throws -> Ledger.Attempt {
        for _ in 0..<160 {
            if let result = try await worker.history(claim.scheduleID).last, result.outcome != nil {
                XCTAssertEqual(result.claim, claim)
                XCTAssertNotNil(result.started)
                XCTAssertNotNil(result.finished)
                XCTAssertEqual(try open().history(claim.scheduleID).last, result)
                return result
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Worker.Failure.uncertain
    }

    func testApprovalBindsExactRevisionWithoutRawPayload() throws {
        let original = draft()
        let approval = try XCTUnwrap(RehearsalApproval(reviewed: original, current: original))
        let bytes = try JSONEncoder().encode(approval)
        for text in ["Café", "Harbor", "fictional", "Synthetic"] { XCTAssertNil(bytes.range(of: Data(text.utf8))) }
        let newer = NativeDraft(id: original.id, revision: 4, plan: original.plan)
        XCTAssertNil(RehearsalApproval(reviewed: original, current: newer))
        var plan = original.plan
        plan.prompt = "Cafe\u{301}"
        let normalized = NativeDraft(id: original.id, revision: 3, plan: plan)
        XCTAssertEqual(normalized, original)
        XCTAssertNil(RehearsalApproval(reviewed: original, current: normalized))
        plan = original.plan
        plan.kind = .script
        plan.executable = "/does-not-exist/program"
        plan.arguments = "--sample"
        let script = NativeDraft(id: original.id, revision: 3, plan: plan.effective)
        XCTAssertNil(RehearsalApproval(reviewed: original, current: script))
        let scriptApproval = try XCTUnwrap(RehearsalApproval(reviewed: script, current: script))
        XCTAssertNotEqual(scriptApproval, approval)
        let encoded = try JSONEncoder().encode(scriptApproval)
        XCTAssertNil(encoded.range(of: Data("program".utf8)))
        XCTAssertNil(encoded.range(of: Data("--sample".utf8)))
    }

    func testStaleWorkerMustReloadWithoutDispatch() async throws {
        let (stale, approval, permit) = try fixture()
        var other = try open()
        try other.setPaused(true, id: approval.id, at: slot)
        let worker = Worker(ledger: stale)
        do { _ = try await worker.start(approval, permit: permit, at: slot); XCTFail() }
        catch Worker.Failure.uncertain {}
        do { _ = try await worker.history(approval.id); XCTFail() }
        catch Worker.Failure.uncertain {}
        XCTAssertTrue(try open().history(approval.id).isEmpty)
    }

    func testExplicitCancelAndWrongOwner() async throws {
        let (book, approval, permit) = try fixture()
        let worker = Worker(ledger: book)
        let result = try await worker.start(approval, permit: permit, at: slot)
        let claim = try XCTUnwrap(result)
        let attempt = try XCTUnwrap(open().history(approval.id).last)
        XCTAssertNotNil(attempt.started)
        XCTAssertNil(attempt.outcome)
        do { try await worker.cancel(.init(scheduleID: claim.scheduleID, slotUTC: claim.slotUTC, owner: UUID())); XCTFail() }
        catch Worker.Failure.notRunning {}
        try await worker.cancel(claim)
        let ended = try await final(worker, claim)
        XCTAssertEqual(ended.stopRequested, .cancel)
        XCTAssertEqual(ended.outcome, .cancelled)
    }

    func testTimeoutAndLateStopRace() async throws {
        let (book, approval, permit) = try fixture(timeout: "1")
        let worker = Worker(ledger: book)
        let result = try await worker.start(approval, permit: permit, at: slot)
        let ended = try await final(worker, XCTUnwrap(result))
        XCTAssertEqual(ended.stopRequested, .timeout)
        XCTAssertEqual(ended.outcome, .timedOut)
        XCTAssertEqual(Worker.result(reason: .exit, status: 0, requested: .cancel), .succeeded)
        XCTAssertEqual(Worker.result(reason: .exit, status: 1, requested: .timeout), .failed)
        XCTAssertEqual(Worker.result(reason: .uncaughtSignal, status: SIGTERM, requested: nil), .failed)
    }

    func testWindowIndependentCompletionAndClockRollback() async throws {
        let (book, approval, permit) = try fixture()
        var worker: Worker? = Worker(ledger: book)
        let result = try await worker?.start(approval, permit: permit, at: slot)
        XCTAssertNotNil(result)
        worker = nil
        for _ in 0..<30 {
            if try open().history(approval.id).last?.outcome != nil { break }
            try await Task.sleep(for: .milliseconds(150))
        }
        let reopened = try open()
        XCTAssertEqual(try reopened.history(approval.id).last?.outcome, .succeeded)
        let next = Worker(ledger: reopened)
        do { _ = try await next.start(approval, permit: permit, at: slot.addingTimeInterval(-60)); XCTFail() }
        catch Worker.Failure.clockBehind {}
    }

    func testStopSurvivesInterruptionWithoutImplyingOutcome() throws {
        let (initial, approval, permit) = try fixture()
        var ledger = initial
        XCTAssertThrowsError(try ledger.tick(approval.id, at: slot))
        let claim = try XCTUnwrap(ledger.tick(approval.id, at: slot, approval: approval, permit: permit))
        XCTAssertThrowsError(try ledger.requestStop(claim, approval: approval, reason: .cancel, at: slot))
        try ledger.started(claim, approval: approval, at: slot)
        XCTAssertThrowsError(try ledger.started(claim, approval: approval, at: slot))
        XCTAssertThrowsError(try ledger.finish(claim, outcome: .timedOut, at: slot, approval: approval))
        try ledger.requestStop(claim, approval: approval, reason: .cancel, at: slot)
        var restored = try open()
        let last = try XCTUnwrap(restored.history(approval.id).last)
        XCTAssertEqual(last.stopRequested, .cancel)
        XCTAssertNil(last.outcome)
        XCTAssertThrowsError(try restored.tick(approval.id, at: slot.addingTimeInterval(86400), approval: approval, permit: permit))
        XCTAssertThrowsError(try restored.finish(claim, outcome: .cancelled, at: slot))
    }
}
