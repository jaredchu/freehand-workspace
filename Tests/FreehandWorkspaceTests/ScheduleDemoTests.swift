import XCTest
@testable import FreehandWorkspace

final class ScheduleDemoTests: XCTestCase {
    func testAllJobsIncludeUnassignedAndProjectScopesDoNotOverlap() {
        let all = ScheduleDemo(project: nil).jobs
        let harbor = ScheduleDemo(project: "Harbor").jobs
        let orchard = ScheduleDemo(project: "Orchard").jobs
        XCTAssertEqual(Set(all.map(\.id)).count, 10)
        XCTAssertEqual(harbor.map(\.id), ["mirror", "index", "ping", "sync"])
        XCTAssertEqual(orchard.map(\.id), ["brief", "archive", "scan", "catalog"])
        XCTAssertEqual(all.filter { $0.project == nil }.map(\.projectName), ["Unassigned", "Unassigned"])
        XCTAssertTrue(ScheduleDemo(project: "Unknown").jobs.isEmpty)
    }

    func testPausedDriftAndUnknownActivityAreIndependentOfRunning() throws {
        var demo = ScheduleDemo(project: nil)
        demo.choose(.paused)
        XCTAssertEqual(demo.rows.map(\.id), ["archive", "snapshot", "digest"])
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

    func testPauseKeepsFailedAttemptAndResumeRetainsSelectedRow() throws {
        var demo = ScheduleDemo(project: "Harbor")
        demo.selection = "index"
        demo.beginReview(for: "index")
        let pause = try XCTUnwrap(demo.review)
        XCTAssertEqual(pause.action, .pause)
        XCTAssertEqual(demo.selected?.timer, .active)
        demo.confirmSample(pause.id)
        XCTAssertEqual(demo.selected?.timer, .paused)
        XCTAssertEqual(demo.selected?.next, "Suppressed")
        XCTAssertTrue(demo.selected?.summary.contains("Failed, Paused") == true)
        XCTAssertEqual(demo.selected?.events.last?.title, "Input missing")
        XCTAssertTrue(ScheduleDemo.Filter.attention.includes(try XCTUnwrap(demo.selected)))
        demo.choose(.paused)
        XCTAssertEqual(demo.matches.map(\.id), ["index"])
        demo.beginReview(for: "index")
        let resume = try XCTUnwrap(demo.review)
        XCTAssertEqual(resume.action, .resume)
        demo.confirmSample(pause.id)
        XCTAssertEqual(demo.review?.id, resume.id)
        demo.confirmSample(resume.id)
        XCTAssertEqual(demo.selected?.timer, .active)
        XCTAssertEqual(demo.selected?.next, "13 May · 08:30 ICT")
        XCTAssertEqual(demo.selected?.status, .failed)
        XCTAssertTrue(demo.matches.isEmpty)
        XCTAssertEqual(demo.rows.map(\.id), ["index"])
    }

    func testCancelSelectionChangesSourceLossAndResetInvalidateReview() throws {
        var demo = ScheduleDemo(project: nil)
        demo.selection = "snapshot"
        let changes: [(inout ScheduleDemo) -> Void] = [
            { $0.cancelReview() }, { $0.selection = "catalog" }, { $0.choose(.paused) },
            { $0.simulate(.stale) }, { $0.simulate(.unavailable) }, { $0.reset() }
        ]
        for change in changes {
            demo.beginReview(for: "catalog")
            XCTAssertNil(demo.review)
            demo.beginReview(for: "snapshot")
            let review = try XCTUnwrap(demo.review)
            change(&demo)
            XCTAssertNil(demo.review)
            demo.confirmSample(review.id)
            demo.simulate(.sample)
            demo.selection = "snapshot"
            demo.confirmSample(review.id)
            XCTAssertEqual(demo.selected?.timer, .paused)
        }
    }

    func testDeadlineCheckedOnConfirmEvenIfExpiryTaskHasNotRun() throws {
        var demo = ScheduleDemo(project: nil)
        demo.selection = "snapshot"
        let now = ContinuousClock.now
        demo.beginReview(for: "snapshot", now: now)
        let first = try XCTUnwrap(demo.review)
        demo.confirmSample(first.id, now: now.advanced(by: .seconds(60)))
        XCTAssertEqual(demo.selected?.timer, .paused)
        XCTAssertNil(demo.review)
        XCTAssertTrue(demo.feedback?.contains("expired") == true)
        demo.beginReview(for: "snapshot", now: now)
        let second = try XCTUnwrap(demo.review)
        demo.expireReview(first.id, now: first.deadline)
        demo.confirmSample(second.id, now: now.advanced(by: .seconds(59)))
        XCTAssertEqual(demo.selected?.timer, .active)
        XCTAssertEqual(demo.selected?.hasAttempt, false)
        XCTAssertTrue(demo.feedback?.contains("Verified") == true)
        demo.reset()
        XCTAssertEqual(demo.selected?.timer, .paused)
        XCTAssertNil(demo.feedback)
    }

    func testDriftBusyUnclearAndCatchUpCannotStartReview() throws {
        var demo = ScheduleDemo(project: nil)
        for (id, reason) in [("archive", "drift"), ("mirror", "Busy"), ("brief", "Busy"),
                             ("scan", "idle"), ("digest", "immediately")] {
            demo.selection = id
            let job = try XCTUnwrap(demo.selected)
            XCTAssertTrue(demo.blocker(for: job)?.contains(reason) == true)
            demo.beginReview(for: id)
            XCTAssertNil(demo.review)
        }
        while !demo.finished { demo.advance() }
        demo.selection = "mirror"
        XCTAssertEqual(demo.selected?.status, .failed)
        demo.beginReview(for: "mirror")
        XCTAssertNil(demo.review, "Even after completion the slot is protected")
    }

    func testWindowIncludesBothBuffersAndWrapsMidnight() {
        for (now, expected) in [(86_279, false), (86_280, true), (0, true), (600, true), (720, true), (721, false)] {
            XCTAssertEqual(ScheduleDemo.protectedWindow(now: now, slot: 0, grace: 600), expected)
        }
        XCTAssertTrue(ScheduleDemo.protectedWindow(now: 60, slot: 86_100, grace: 600))
    }

    func testPartialChangeIsNeitherSuccessNorPausedAndDoesNotRetry() throws {
        for (id, state) in [("catalog", ScheduleDemo.TimerState.stillLoaded), ("snapshot", .notLoaded)] {
            var demo = ScheduleDemo(project: nil)
            demo.selection = id
            demo.beginReview(for: id)
            let review = try XCTUnwrap(demo.review)
            demo.confirmSample(review.id, simulatePartial: true)
            demo.confirmSample(review.id)
            demo.beginReview(for: id)
            XCTAssertNil(demo.review)
            XCTAssertTrue(demo.feedback?.contains("Partial") == true)
            let job = try XCTUnwrap(demo.selected)
            XCTAssertEqual(job.timer, state)
            XCTAssertEqual(job.next, "Unknown")
            XCTAssertFalse(ScheduleDemo.Filter.paused.includes(job))
            XCTAssertTrue(ScheduleDemo.Filter.attention.includes(job))
        }
    }
    func testAsyncReplyStaysWithOriginalJobAndCannotOverwriteNewerReview() throws {
        var demo = ScheduleDemo(project: nil)
        demo.selection = "index"
        demo.beginReview(for: "index")
        let session = ScheduleDemo.SampleSession(try XCTUnwrap(demo.review))
        let request = try XCTUnwrap(demo.start(session))
        demo.beginReview(for: "index")
        XCTAssertNil(demo.review)
        demo.selection = "snapshot"
        demo.beginReview(for: "snapshot")
        let other = try XCTUnwrap(demo.review)
        demo.finish(request, session: session, reply: .verified(.paused))
        XCTAssertEqual(demo.review?.id, other.id)
        XCTAssertNil(demo.feedback)
        demo.selection = "index"
        XCTAssertEqual(demo.selected?.status, .failed)
        XCTAssertEqual(demo.selected?.timer, .paused)
        demo.beginReview(for: "index")
        let newer = ScheduleDemo.SampleSession(try XCTUnwrap(demo.review))
        let next = try XCTUnwrap(demo.start(newer))
        demo.finish(request, session: session, reply: .unverified)
        XCTAssertEqual(demo.selected?.timer, .pending)
        demo.reset()
        demo.finish(next, session: newer, reply: .unverified)
        XCTAssertEqual(demo.selected?.timer, .active)
        XCTAssertNil(demo.feedback)
    }

    func testMismatchedSuccessAndStaleReadCannotUnlockTimer() throws {
        var demo = ScheduleDemo(project: nil)
        demo.selection = "snapshot"
        demo.beginReview(for: "snapshot")
        let session = ScheduleDemo.SampleSession(try XCTUnwrap(demo.review))
        let request = try XCTUnwrap(demo.start(session))
        demo.finish(request, session: session, reply: .verified(.paused))
        XCTAssertEqual(demo.selected?.timer, .unknown)
        let first = try XCTUnwrap(demo.startCheck(for: "snapshot"))
        demo.finishCheck(first, state: nil)
        let second = try XCTUnwrap(demo.startCheck(for: "snapshot"))
        demo.finishCheck(first, state: .active)
        XCTAssertEqual(demo.selected?.timer, .pending)
        demo.finishCheck(second, state: .notLoaded)
        XCTAssertEqual(demo.selected?.timer, .notLoaded)
        demo.beginReview(for: "snapshot")
        XCTAssertNil(demo.review)
    }

}

private extension ScheduleDemo {
    mutating func confirmSample(_ id: UUID, simulatePartial: Bool = false, now: ContinuousClock.Instant = .now) {
        guard let review, review.id == id else { return }
        let session = SampleSession(review)
        guard let request = start(session, now: now) else { return }
        let mixed: TimerState = request.action == .pause ? .stillLoaded : .notLoaded
        finish(request, session: session, reply: simulatePartial ? .partial(mixed) : .verified(request.action.target))
    }
}
