import XCTest
import FreehandCore
@testable import ScheduleBridge
@testable import FreehandWorkspace

final class ScheduleInventoryTests: XCTestCase {
    func testOnlyExplicitBackgroundWatchContinues() {
        XCTAssertFalse(ScriptWatch.stopped.active)
        XCTAssertFalse(ScriptWatch.off.active)
        XCTAssertTrue(ScriptWatch.schedules.active)
        XCTAssertTrue(ScriptWatch.projects.active)
        XCTAssertEqual(ScriptWatch.off.leavingSchedules, .off)
        XCTAssertEqual(ScriptWatch.schedules.leavingSchedules, .off)
        XCTAssertEqual(ScriptWatch.projects.leavingSchedules, .projects)
    }

    func testReturningToProjectsNeverSelectsAReplacementRun() {
        let parked = ParkedProject(run: 11, shell: 30, unmatched: false)
        XCTAssertEqual(parked.destination(runs: [11], shells: [30]), .terminal(11))
        // Even the same CLI session gets a new serial when launched again.
        XCTAssertEqual(parked.destination(runs: [12], shells: []), .history)
        XCTAssertEqual(parked.destination(runs: [12], shells: [30]), .shell(30))
        let fresh = ParkedProject(run: 11, shell: nil, unmatched: true)
        XCTAssertEqual(fresh.destination(runs: [12], shells: []), .empty)
        let lone = ParkedProject(run: nil, shell: 30, unmatched: false)
        XCTAssertEqual(lone.destination(runs: [], shells: [30]), .shell(30))
        XCTAssertEqual(lone.destination(runs: [], shells: [31]), .history)
    }

    func testSampleDashboardPlaybackAndProjectScope() {
        var demo = ScheduleDemo(project: nil)
        demo.overview()
        XCTAssertNil(demo.selected)
        XCTAssertEqual(ScheduleOverview(demo: demo).running.count, 2)
        demo.playing = true
        demo.leaveSchedules()
        XCTAssertFalse(demo.playing)
        demo.playing = true
        demo.background = true
        demo.leaveSchedules()
        XCTAssertTrue(demo.playing)
        for _ in 0..<8 { demo.advance() }
        XCTAssertFalse(demo.playing)
        let summary = ScheduleOverview(demo: demo)
        XCTAssertTrue(summary.running.isEmpty)
        XCTAssertTrue(summary.attention.contains { $0.id == "mirror" })
        XCTAssertFalse(summary.attention.contains { $0.id == "brief" })
        XCTAssertEqual(ScheduleOverview(demo: ScheduleDemo(project: "Harbor")).running.map(\.id), ["mirror"])
    }

    func testDemoSidebarSearchWithinScope() {
        let all = ScheduleDemo(project: nil)
        XCTAssertEqual(all.rows(matching: "Morning").map(\.id), ["brief"])
        XCTAssertEqual(all.rows(matching: "harbor").count, 4)
        let orchard = ScheduleDemo(project: "Orchard")
        XCTAssertTrue(orchard.rows(matching: "Harbor").isEmpty)
        XCTAssertEqual(orchard.rows(matching: "").count, 4)
    }

    func testRunnerRejectsTimeoutOversizeAndNonzeroExit() throws {
        let home = NSTemporaryDirectory()
        let data = try ScheduleCapture.run(executable: "/usr/bin/printf", arguments: ["%s", "test"], home: home)
        XCTAssertEqual(data, Data("test".utf8))
        XCTAssertThrowsError(try ScheduleCapture.run(executable: "/bin/sleep", arguments: ["10"], home: home,
                                                      timeout: .milliseconds(80))) {
            XCTAssertEqual($0 as? ScheduleCapture.Failure, .timeout)
        }
        XCTAssertThrowsError(try ScheduleCapture.run(executable: "/usr/bin/yes", arguments: [], home: home)) {
            XCTAssertEqual($0 as? ScheduleCapture.Failure, .failed)
        }
        XCTAssertThrowsError(try ScheduleCapture.run(executable: "/usr/bin/false", arguments: [], home: home))
    }

    func testRunnerCancellation() async {
        let task = Task.detached {
            try ScheduleCapture.run(executable: "/bin/sleep", arguments: ["10"], home: NSTemporaryDirectory())
        }
        try? await Task.sleep(for: .milliseconds(60))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
    }
}
