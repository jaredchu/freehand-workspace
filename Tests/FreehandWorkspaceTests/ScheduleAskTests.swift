import XCTest
import FreehandCore
@testable import ScheduleBridge
@testable import FreehandWorkspace

final class ScheduleAskTests: XCTestCase {
    private func snapshot(_ result: String = "failed", old: Int = 500) throws -> ScheduleSnapshot {
        let data = """
        {"schema":1,"observed":1000,"jobs":[{"id":"private-job","kind":"script","timezone":"Etc/UTC",
         "at":"09:00","graceMinutes":10,"weekdays":[2],"nominal":999,"history":"recorded","configuration":"matched",
         "loaded":false,"disabled":true,"latest":{"slot":700,"started":710,"finished":720,"status":"\(result)",
         "events":[{"stage":"scriptVerified","at":711}],"report":"private-payload"},
         "previous":[{"slot":\(old),"started":705,"finished":706,"status":"succeeded"}]}]}
        """
        return try ScheduleSnapshot.read(Data(data.utf8), now: Date(timeIntervalSince1970: 1000))
    }

    func testPinnedRunDoesNotFollowNewSampleOrLeakOtherEvidence() throws {
        var list = ScheduleList()
        list.replace(try snapshot())
        let pin = Investigation(job: try XCTUnwrap(list.selected), observed: 1000)
        list.replace(try snapshot("succeeded"))
        let run = try XCTUnwrap(pin.evidence(.run))
        XCTAssertTrue(run.contains("failed") && run.contains("scriptVerified"))
        XCTAssertFalse(run.contains("succeeded") || run.contains("private") || run.contains("Paused"))
        let schedule = try XCTUnwrap(pin.evidence(.schedule))
        XCTAssertTrue(schedule.contains("succeeded") && schedule.contains("failed") && schedule.contains("Not proof"))
        XCTAssertFalse(schedule.contains("private"))
        XCTAssertThrowsError(try snapshot(old: 700))
    }

    func testReceiptAloneCannotBeQuestionedAsRun() throws {
        let data = """
        {"schema":1,"observed":1000,"jobs":[{"id":"example","kind":"local-timer","timezone":"Etc/UTC",
         "at":"09:00","graceMinutes":10,"weekdays":[0],"nominal":999,"history":"published","configuration":"matched"}]}
        """
        let snapshot = try ScheduleSnapshot.read(Data(data.utf8), now: Date(timeIntervalSince1970: 1000))
        let pin = Investigation(job: try XCTUnwrap(snapshot.jobs.first), observed: snapshot.observed)
        XCTAssertEqual(pin.scopes, [.schedule])
        XCTAssertNil(pin.evidence(.run))
        let evidence = try XCTUnwrap(pin.evidence(.schedule))
        XCTAssertTrue(evidence.contains("Receipt present"))
        XCTAssertFalse(evidence.contains("Recent scheduled attempts"))
    }

    func testBoundedPreviewAndSeparateConversations() throws {
        var run = AskThread(), schedule = AskThread()
        XCTAssertNil(run.preview(evidence: "data"))
        run.draft = String(repeating: "界", count: 700)
        XCTAssertNil(run.preview(evidence: "data"))
        for index in 0...9 {
            run.draft = "Question \(index)"
            let packet = try XCTUnwrap(run.preview(evidence: "data"))
            run.draft = "Changed"
            run.append(packet, reply: "Answer \(index)")
        }
        XCTAssertEqual(run.turns.count, 8)
        XCTAssertEqual(run.turns.last?.question, "Question 9")
        run.draft = "Next"
        let followup = try XCTUnwrap(run.preview(evidence: "data"))
        XCTAssertTrue(followup.text.contains("Answer 9"))
        XCTAssertFalse(followup.text.contains("Answer 8"))
        schedule.draft = "Next"
        XCTAssertFalse(try XCTUnwrap(schedule.preview(evidence: "data")).text.contains("Answer 9"))
    }

    func testDetachedCancellationDeliversTermToAskChild() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: home) }
        let child = """
        import os, signal
        def stop(*_):
            open(os.path.expanduser('~/stopped'), 'w').close()
            raise SystemExit(1)
        signal.signal(signal.SIGTERM, stop)
        open(os.path.expanduser('~/ready'), 'w').close()
        signal.pause()
        """
        let task = Task.detached(priority: .userInitiated) {
            // Reproduce the macOS workqueue mask even on a thread without it.
            var blocked = sigset_t(), original = sigset_t()
            sigemptyset(&blocked)
            sigaddset(&blocked, SIGTERM)
            guard pthread_sigmask(SIG_BLOCK, &blocked, &original) == 0 else { throw ScheduleCapture.Failure.failed }
            defer { pthread_sigmask(SIG_SETMASK, &original, nil) }
            return try ScheduleCapture.run(executable: "/usr/bin/python3", arguments: ["-ISB", "-c", child],
                                           home: home.path, timeout: .seconds(8), input: Data([65]))
        }
        defer { task.cancel() }
        let ready = home.appendingPathComponent("ready").path
        let deadline = ContinuousClock.now + .seconds(5)
        while !fm.fileExists(atPath: ready) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled Ask returned an answer")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(fm.fileExists(atPath: ready))
        XCTAssertTrue(fm.fileExists(atPath: home.appendingPathComponent("stopped").path))
    }

    func testPrivateInputBoundAndEOF() throws {
        let text = Data(repeating: 65, count: 16384)
        XCTAssertEqual(try ScheduleCapture.run(executable: "/bin/cat", arguments: [], home: "/", input: text), text)
        XCTAssertThrowsError(try ScheduleCapture.run(executable: "/bin/cat", arguments: [], home: "/", input: text + Data([65])))
    }
}
