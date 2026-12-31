import XCTest
@testable import FreehandWorkspace

final class ScheduleControlTests: XCTestCase {
    private func prepared(_ demo: inout ScheduleDemo, _ job: String, fault: String? = nil) async throws -> OfflineTimerSession {
        guard FileManager.default.isExecutableFile(atPath: OfflineTimerSession.python) else {
            throw XCTSkip("The offline controls fixture needs Homebrew Python 3.14")
        }
        demo.selection = job
        demo.beginReview(for: job)
        return try await OfflineTimerSession(XCTUnwrap(demo.review), fault: fault).prepare()
    }

    private func apply(_ demo: inout ScheduleDemo, _ session: OfflineTimerSession,
                       _ scenario: ScheduleDemo.Scenario = .normal) async throws -> [String] {
        let request = try XCTUnwrap(demo.start(session))
        XCTAssertNil(demo.start(session))
        XCTAssertEqual(demo.selected?.timer, .pending)
        let reply = await session.apply(scenario)
        demo.finish(request, session: session, reply: reply)
        guard case .refused = await session.apply(scenario) else { XCTFail("Replayed"); return [] }
        return await session.commands
    }

    func testSwiftReviewToPythonToggleAndReadback() async throws {
        var demo = ScheduleDemo(project: nil)
        let pause = try await prepared(&demo, "catalog")
        let paused = try await apply(&demo, pause)
        XCTAssertEqual(paused, ["disable", "bootout"])
        XCTAssertEqual(demo.selected?.timer, .paused)
        XCTAssertEqual(demo.selected?.status, .succeeded)
        let resume = try await prepared(&demo, "snapshot")
        let resumed = try await apply(&demo, resume)
        XCTAssertEqual(resumed, ["enable", "bootstrap"])
        XCTAssertEqual(demo.selected?.timer, .active)
    }

    func testCancelAndNewlyBusyDoNotMutate() async throws {
        var demo = ScheduleDemo(project: nil)
        let cancelled = try await prepared(&demo, "catalog")
        demo.cancelReview()
        XCTAssertNil(demo.start(cancelled))
        let busy = try await prepared(&demo, "catalog", fault: "busy")
        XCTAssertNil(demo.start(cancelled))
        let commands = try await apply(&demo, busy)
        XCTAssertTrue(commands.isEmpty)
        XCTAssertEqual(demo.selected?.timer, .unknown)
        let check = try XCTUnwrap(demo.startCheck(for: "catalog"))
        let current = await check.session.read()
        demo.finishCheck(check, state: current)
        XCTAssertEqual(demo.selected?.timer, .unknown, "A busy service is not ready for another change")
    }

    func testMixedFlagsBlockFurtherChanges() async throws {
        var demo = ScheduleDemo(project: nil)
        for job in ["snapshot", "catalog"] {
            let session = try await prepared(&demo, job)
            let commands = try await apply(&demo, session, .partial)
            XCTAssertEqual(commands, job == "snapshot" ? ["enable", "bootstrap"] : ["disable"])
            XCTAssertEqual(demo.selected?.timer, job == "snapshot" ? .notLoaded : .stillLoaded)
            demo.beginReview(for: job)
            XCTAssertNil(demo.review)
        }
    }

    func testLostReplyNeedsIndependentReadNotAnotherChange() async throws {
        var demo = ScheduleDemo(project: nil)
        let session = try await prepared(&demo, "snapshot")
        let sent = try await apply(&demo, session, .lost)
        XCTAssertEqual(sent, ["enable", "bootstrap"])
        demo.choose(.attention)
        demo.selection = "snapshot"
        XCTAssertEqual(demo.selected?.timer, .unknown)
        XCTAssertEqual(demo.selected?.next, "Unknown")
        demo.beginReview(for: "snapshot")
        XCTAssertNil(demo.review)
        let check = try XCTUnwrap(demo.startCheck(for: "snapshot"))
        XCTAssertNil(demo.startCheck(for: "snapshot"))
        let current = await check.session.read()
        demo.finishCheck(check, state: current)
        XCTAssertEqual(demo.selected?.timer, .active)
        XCTAssertFalse(demo.matches.contains { $0.id == "snapshot" })
        XCTAssertTrue(demo.feedback?.contains("Previous outcome unknown") == true)
        let final = await session.commands
        XCTAssertEqual(final, sent)
    }

    func testChildExitAfterConfirmationLeavesChangeBlocked() async throws {
        var demo = ScheduleDemo(project: nil)
        let session = try await prepared(&demo, "catalog", fault: "disconnect")
        _ = try await apply(&demo, session)
        let check = try XCTUnwrap(demo.startCheck(for: "catalog"))
        let current = await check.session.read()
        demo.finishCheck(check, state: current)
        XCTAssertEqual(demo.selected?.timer, .unknown)
        demo.beginReview(for: "catalog")
        XCTAssertNil(demo.review)
    }
}
