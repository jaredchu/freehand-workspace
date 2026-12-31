import Foundation
import XCTest
@testable import FreehandWorkspace

final class NativeServiceCoordinatorTests: XCTestCase {
    private typealias Host = NativeServiceCoordinator
    private struct Keys: ExecutionFixtureKeys {
        let slot = UUID()
        let key = ExecutionFixtureKey()
        func read(slot: UUID) throws -> ExecutionFixtureKey {
            guard slot == self.slot else { throw NativeRunLedger.Failure.missing }
            return key
        }
    }

    private let due = Date(timeIntervalSince1970: 1_735_689_600)
    private var before: Date { due.addingTimeInterval(-60) }
    private let draft = NativeDraft(id: UUID(), revision: 1, plan: NativePlan(name: "Fixture",
        project: "/fiction", time: "00:00", zone: "Etc/UTC", model: "fixture", prompt: "No dispatch"))

    private func fixture(expiry: TimeInterval = 172800) throws -> (NativeExecution, Host) {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let root = URL(fileURLWithPath: tmp).resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("workspace-execution-fixture")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let approval = try XCTUnwrap(RehearsalApproval(reviewed: draft, current: draft)), keys = Keys()
        let vault = NativeExecution(path: dir.path, slot: keys.slot, keys: keys) { $0 == approval.id ? approval : nil }
        try vault.initialize()
        try vault.prepare(draft, at: before)
        XCTAssertThrowsError(try Host(execution: vault, id: draft.id))
        _ = try vault.approve(reviewed: draft, at: before, expires: due.addingTimeInterval(expiry))
        return (vault, try Host(execution: vault, id: draft.id))
    }

    func testConcurrentWakesOnlyOneClaimAndRestartCannotAdopt() async throws {
        let (vault, host) = try fixture()
        let skipped = try await host.wake(at: before)
        XCTAssertNil(skipped)
        try await host.enable(at: before)
        let sample = due
        let runs = try await withThrowingTaskGroup(of: Host.Run?.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    do { return try await host.wake(at: sample) }
                    catch Host.Failure.busy { return nil }
                }
            }
            var runs = [Host.Run]()
            for try await value in group { if let value { runs.append(value) } }
            return runs
        }
        XCTAssertEqual(runs.count, 1)
        let run = try XCTUnwrap(runs.first)
        let status = try await host.observe(at: due)
        XCTAssertEqual(status.phase, .active)
        XCTAssertTrue(status.observedRunning)
        XCTAssertEqual(status.history.attempts.count, 1)
        let restarted = try Host(execution: vault, id: draft.id)
        let orphan = try await restarted.observe(at: due)
        XCTAssertFalse(orphan.observedRunning)
        XCTAssertEqual(orphan.phase, .blocked)
        do { _ = try await restarted.wake(at: due); XCTFail() } catch Host.Failure.blocked {}
        do { try await host.revoke(at: due); XCTFail() } catch Host.Failure.busy {}
        try await host.cancel(run)
        let terminal = try await run.wait()
        XCTAssertEqual(terminal.outcome, .cancelled)
        try await host.revoke(at: due)
        let final = try await host.observe(at: due)
        XCTAssertEqual(final.phase, .closed)
        XCTAssertFalse(final.observedRunning)
        XCTAssertTrue(final.history.paused)
        XCTAssertEqual(final.history.attempts, [terminal])
        XCTAssertNil(try vault.receipt(draft.id))
    }

    func testBusyExpiryTickDoesNotEraseTerminalEvidence() async throws {
        let (vault, host) = try fixture(expiry: 1)
        try await host.enable(at: before)
        let accepted = try await host.wake(at: due)
        let run = try XCTUnwrap(accepted)
        let observer = Task { try await run.wait() }
        observer.cancel()
        do { _ = try await host.wake(at: due.addingTimeInterval(2)); XCTFail() } catch Host.Failure.busy {}
        let terminal = try await run.wait()
        XCTAssertEqual(terminal.outcome, .succeeded)
        let final = try await host.observe(at: due.addingTimeInterval(4))
        XCTAssertEqual(final.phase, .closed)
        XCTAssertEqual(final.history.attempts, [terminal])
        XCTAssertTrue(final.history.paused)
        XCTAssertNil(try vault.receipt(draft.id))
        do { _ = try await host.wake(at: due); XCTFail() } catch Host.Failure.closed {}
    }

    func testEarlierHandleCannotStopLaterRunOrReplaySlot() async throws {
        let (_, host) = try fixture()
        try await host.enable(at: before)
        let first = try await host.wake(at: due)
        let old = try XCTUnwrap(first)
        try await host.cancel(old)
        _ = try await old.wait()
        let retry = try await host.wake(at: due)
        XCTAssertNil(retry)
        let second = try await host.wake(at: due.addingTimeInterval(86400))
        let current = try XCTUnwrap(second)
        do { try await host.cancel(old); XCTFail() } catch Host.Failure.staleRun {}
        try await host.cancel(current)
        let row = try await current.wait()
        XCTAssertEqual(row.outcome, .cancelled)
        XCTAssertEqual(row.id, Int64(due.timeIntervalSince1970) + 86400)
    }

    func testMissingRevisionBlocksButAllowsRevocation() async throws {
        let (vault, host) = try fixture()
        try await host.enable(at: before)
        let stale = NativeExecution(path: vault.path, slot: vault.slot, keys: vault.keys) { _ in nil }
        let restarted = try Host(execution: stale, id: draft.id)
        do { _ = try await restarted.wake(at: due); XCTFail() } catch NativeRunLedger.Failure.unauthorized {}
        let status = try await restarted.observe(at: due)
        XCTAssertEqual(status.phase, .blocked)
        XCTAssertTrue(status.history.attempts.isEmpty)
        try await restarted.revoke(at: due)
        XCTAssertNil(try vault.receipt(draft.id))
        do { _ = try await host.wake(at: due); XCTFail() } catch NativeRunLedger.Failure.unauthorized {}
    }

    func testExternalExpiryConflictIsNotRetriedOrReportedAsSuccess() async throws {
        let (vault, host) = try fixture(expiry: 1)
        try await host.enable(at: before)
        let accepted = try await host.wake(at: due)
        let run = try XCTUnwrap(accepted)
        // Bypass the coordinator like a second, stale process writing the vault.
        let receipt = try XCTUnwrap(vault.receipt(draft.id))
        do { _ = try await vault.wake(receipt, at: due.addingTimeInterval(2)); XCTFail() }
        catch NativeRunLedger.Failure.unresolved {}
        do { _ = try await run.wait(); XCTFail() } catch NativeRehearsalWorker.Failure.uncertain {}
        let status = try await host.observe(at: due.addingTimeInterval(4))
        XCTAssertEqual(status.phase, .blocked)
        XCTAssertFalse(status.observedRunning)
        XCTAssertTrue(try XCTUnwrap(status.history.attempts.first).open)
        do { _ = try await host.wake(at: due.addingTimeInterval(86400)); XCTFail() } catch Host.Failure.blocked {}
    }

    func testIdleExpiryClosesOnlyAfterConfirmedClear() async throws {
        let (vault, host) = try fixture(expiry: 1)
        try await host.enable(at: before)
        do { _ = try await host.wake(at: due.addingTimeInterval(1)); XCTFail() }
        catch NativeRunLedger.Failure.unauthorized {}
        let state = try await host.observe(at: due)
        XCTAssertEqual(state.phase, .closed)
        XCTAssertTrue(state.history.paused)
        XCTAssertTrue(state.history.attempts.isEmpty)
        XCTAssertNil(try vault.receipt(draft.id))
    }

    func testCancelledSubmissionAndRepeatedEnableCannotStartWork() async throws {
        let (_, host) = try fixture()
        try await host.enable(at: before)
        let sample = due
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await host.wake(at: sample)
        }
        do { _ = try await cancelled.value; XCTFail() } catch is CancellationError {}
        let idle = try await host.observe(at: due)
        XCTAssertEqual(idle.phase, .ready)
        do { try await host.enable(at: before); XCTFail() } catch NativeRunLedger.Failure.invalid {}
        let blocked = try await host.observe(at: due)
        XCTAssertEqual(blocked.phase, .blocked)
        XCTAssertTrue(blocked.history.attempts.isEmpty)
        try await host.revoke(at: due)
    }

    func testLapsedPollRetainsExactHandleForObservationAndCancellation() async throws {
        let (_, host) = try fixture()
        try await host.enable(at: before)
        let accepted = try await NativeServiceRehearsal.$pollingBudget.withValue(.zero) {
            try await host.wake(at: due)
        }
        let run = try XCTUnwrap(accepted)
        do { _ = try await run.wait(); XCTFail() } catch NativeServiceRehearsal.Failure.unresolved {}
        let interrupted = try await host.observe(at: due)
        XCTAssertEqual(interrupted.phase, .blocked)
        XCTAssertTrue(interrupted.observedRunning)
        do { _ = try await host.wake(at: due); XCTFail() } catch Host.Failure.blocked {}
        try await host.cancel(run)
        // Observe only. Never repeat the wake or cancellation on a read race.
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let sample = try? await host.observe(at: due),
               sample.history.attempts.first?.outcome == .cancelled {
                XCTAssertEqual(sample.phase, .blocked)
                XCTAssertFalse(sample.observedRunning)
                try await host.revoke(at: due)
                return
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("No recorded cancellation")
    }
}
