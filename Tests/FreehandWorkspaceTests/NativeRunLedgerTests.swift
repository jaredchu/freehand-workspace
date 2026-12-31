import XCTest
import FreehandCore
@testable import FreehandWorkspace

final class NativeRunLedgerTests: XCTestCase {
    private typealias Ledger = NativeRunLedger
    private let id = UUID()
    private let password = "synthetic test only"
    private var folder: URL!
    private let slot = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 00:00 UTC
    private let day: TimeInterval = 86_400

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

    private func open() throws -> Ledger { try Ledger.open(path: folder.path, password: password) }
    private func fixture() throws -> Ledger {
        var book = try Ledger.open(path: folder.path, password: password, create: true)
        let earlier = slot.addingTimeInterval(-60)
        try book.register(id, rule: .init(weekdays: Set(NativeSchedule.days), time: "00:00", zone: "Etc/UTC"), at: earlier)
        XCTAssertNil(try book.tick(id, at: earlier))
        try book.setPaused(false, id: id, at: earlier)
        return book
    }

    func testConcurrentClaimOnlyOneOwnerAndDurableOutcome() async throws {
        let initial = try fixture(), another = try open(), target = id, now = slot
        let claims = await withTaskGroup(of: Ledger.Claim?.self) { group in
            for snapshot in [initial, another, initial, another] {
                group.addTask {
                    var book = snapshot
                    do {
                        let result = try book.tick(target, at: now)
                        XCTAssertNotNil(result)
                        return result
                    } catch EncryptedDraftFile.Failure.conflict { return nil }
                    catch { XCTFail("Unexpected contention error: \(error)"); return nil }
                }
            }
            var results = [Ledger.Claim]()
            for await claim in group { if let claim { results.append(claim) } }
            return results
        }
        XCTAssertEqual(claims.count, 1)
        let winner = try XCTUnwrap(claims.first)
        var book = try open()
        XCTAssertEqual(try book.history(id).map(\.claim), [winner])
        try book.finish(winner, outcome: .succeeded, at: now)
        var restarted = try open()
        XCTAssertNil(try restarted.tick(id, at: now.addingTimeInterval(59)))
        XCTAssertEqual(try restarted.history(id).first?.outcome, .succeeded)
        XCTAssertThrowsError(try restarted.finish(winner, outcome: .failed, at: now))
    }

    func testInterruptedBeforeRenameDoesNotPublishClaim() throws {
        var book = try fixture()
        XCTAssertThrowsError(try book.tick(id, at: slot, beforePublish: { throw CancellationError() })) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertTrue(try open().history(id).isEmpty)
    }

    func testUncertainPublicationNeverReturnsClaimOrReplays() throws {
        var book = try fixture()
        let data = folder.appendingPathComponent("drafts.v1")
        let hidden = folder.appendingPathComponent("fixture-unreadable")
        XCTAssertThrowsError(try book.tick(id, at: slot, afterRename: {
            // Simulate a readback failure after commit, then restore the same committed bytes.
            XCTAssertEqual(rename(data.path, hidden.path), 0)
        })) { error in
            guard case EncryptedDraftFile.Failure.uncertain = error else { return XCTFail("Expected uncertain publication") }
        }
        XCTAssertEqual(rename(hidden.path, data.path), 0)
        XCTAssertThrowsError(try book.tick(id, at: slot))
        var recovered = try open()
        XCTAssertEqual(try recovered.history(id).count, 1)
        XCTAssertThrowsError(try recovered.tick(id, at: slot.addingTimeInterval(day))) { error in
            guard case Ledger.Failure.unresolved = error else { return XCTFail("Expected unresolved claim") }
        }
    }

    func testCrashBlocksLaterSlotsUntilOwnerResolves() throws {
        var first = try fixture()
        let claim = try XCTUnwrap(first.tick(id, at: slot))
        var restart = try open()
        let later = slot.addingTimeInterval(day)
        XCTAssertThrowsError(try restart.tick(id, at: later))
        XCTAssertThrowsError(try restart.finish(.init(scheduleID: id, slotUTC: claim.slotUTC, owner: UUID()), outcome: .cancelled, at: later))
        try restart.setPaused(true, id: id, at: later)
        XCTAssertThrowsError(try restart.setPaused(false, id: id, at: later))
        try restart.finish(claim, outcome: .cancelled, at: later)
        try restart.setPaused(false, id: id, at: later)
        XCTAssertNil(try restart.tick(id, at: later))
        XCTAssertEqual(try open().history(id).first?.outcome, .cancelled)
    }

    func testPauseResumeSleepClockRollbackAndStaleWriter() throws {
        var book = try fixture(), stale = try open()
        try book.setPaused(true, id: id, at: slot)
        XCTAssertThrowsError(try stale.tick(id, at: slot))
        XCTAssertNil(try book.tick(id, at: slot))
        try book.setPaused(false, id: id, at: slot.addingTimeInterval(day + 1))
        XCTAssertNil(try book.tick(id, at: slot.addingTimeInterval(day + 2)))
        XCTAssertNil(try book.tick(id, at: slot.addingTimeInterval(3 * day + 60)))
        var restart = try open()
        XCTAssertNil(try restart.tick(id, at: slot.addingTimeInterval(3 * day)))
        XCTAssertThrowsError(try restart.tick(id, at: Date(timeIntervalSince1970: .infinity)))
        let now = slot.addingTimeInterval(4 * day)
        let claim = try XCTUnwrap(restart.tick(id, at: now.addingTimeInterval(3)))
        XCTAssertEqual(claim.slotUTC, Int64(now.timeIntervalSince1970))
        try restart.finish(claim, outcome: .failed, at: now.addingTimeInterval(6))
        XCTAssertEqual(try open().history(id).map(\.outcome), [.failed])
    }
}
