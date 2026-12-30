import XCTest
@testable import FreehandWorkspace

final class ScheduleDemoTests: XCTestCase {
    func testAllJobsIncludeUnassignedAndProjectScopesDoNotOverlap() {
        let all = ScheduleDemo(project: nil).jobs
        let harbor = ScheduleDemo(project: "Harbor").jobs
        let orchard = ScheduleDemo(project: "Orchard").jobs
        XCTAssertEqual(Set(all.map(\.id)).count, 9)
        XCTAssertEqual(harbor.map(\.id), ["mirror", "index", "ping", "sync"])
        XCTAssertEqual(orchard.map(\.id), ["brief", "archive", "scan", "catalog"])
        XCTAssertEqual(all.filter { $0.project == nil }.map(\.projectName), ["Unassigned"])
        XCTAssertTrue(ScheduleDemo(project: "Unknown").jobs.isEmpty)
    }

    func testPausedDriftAndUnknownActivityAreIndependentOfRunning() throws {
        var demo = ScheduleDemo(project: nil)
        demo.choose(.paused)
        XCTAssertEqual(demo.rows.map(\.id), ["archive", "snapshot"])
        let archive = try XCTUnwrap(demo.selected)
        XCTAssertTrue(archive.events.isEmpty)
        XCTAssertTrue(archive.summary.contains("Paused, configuration drift"))
        demo.choose(.attention)
        XCTAssertEqual(demo.matches.map(\.id), ["index", "ping", "archive", "scan", "sync"])
        XCTAssertEqual(demo.rows.last?.status, .interrupted)
        demo.choose(.running)
        XCTAssertEqual(demo.matches.map(\.id), ["mirror", "brief"])
    }

    func testFailureBeforeSessionIsAnAttemptButMissedSlotIsNot() throws {
        var demo = ScheduleDemo(project: nil)
        demo.selection = "index"
        let failure = try XCTUnwrap(demo.selected)
        XCTAssertTrue(failure.hasAttempt)
        XCTAssertEqual(failure.status, .failed)
        XCTAssertTrue(failure.events.last?.detail.contains("before session creation") == true)
        demo.selection = "ping"
        let missed = try XCTUnwrap(demo.selected)
        XCTAssertFalse(missed.hasAttempt)
        XCTAssertEqual(missed.status, .missed)
        XCTAssertTrue(missed.previous?.contains("Succeeded") == true)
    }

    func testInspectedJobIsRetainedOutsideRunningCountUntilAnotherSelection() {
        var demo = ScheduleDemo(project: nil)
        demo.choose(.running)
        XCTAssertEqual(demo.selected?.events.last?.detail, "4 of 12 copied.")
        for _ in 0..<3 { demo.advance() }
        XCTAssertEqual(demo.selected?.events.last?.detail, "8 of 12 copied.")
        for _ in 0..<3 { demo.advance() }
        XCTAssertEqual(demo.matches.map(\.id), ["brief"])
        XCTAssertEqual(demo.rows.map(\.id), ["mirror", "brief"])
        XCTAssertEqual(demo.selected?.status, .failed)
        XCTAssertEqual(demo.selected?.events.last?.title, "Exit 23")
        demo.selection = "brief"
        XCTAssertEqual(demo.rows.map(\.id), ["brief"])
        demo.playing = true
        for _ in 0..<5 { demo.advance() }
        XCTAssertFalse(demo.playing)
        XCTAssertEqual(demo.clock, "09:00:11")
        XCTAssertTrue(demo.matches.isEmpty)
        XCTAssertEqual(demo.selected?.status, .succeeded)
        XCTAssertTrue(demo.selected?.events.last?.detail.contains("Delivery unverified") == true)
        demo.reset()
        XCTAssertEqual(demo.selection, "brief")
        XCTAssertEqual(demo.selected?.status, .running)
        XCTAssertEqual(demo.matches.count, 2)
    }

    func testDegradedSourcesCannotAdvanceOrPresentAnOldRunAsLive() {
        var demo = ScheduleDemo(project: "Orchard")
        for source in [ScheduleDemo.Source.unavailable, .incompatible, .stale] {
            demo.playing = true
            demo.simulate(source)
            XCTAssertFalse(demo.playing)
            XCTAssertNil(demo.selected)
            XCTAssertTrue(demo.rows.isEmpty)
            demo.advance()
            XCTAssertEqual(demo.clock, "09:00:03")
            demo.simulate(.sample)
            XCTAssertEqual(demo.selected?.id, "brief")
        }
    }
}
