import XCTest
import FreehandCore
@testable import ScheduleBridge
@testable import FreehandWorkspace

final class ScheduleAskTests: XCTestCase {
    func testPinnedRunAndScheduleExcludeFreeTextAndInvalidTimes() throws {
        let data = #"""
        {"enabled":true,"held":false,"clockBehind":false,"nextSlot":"private path",
         "latestRun":{"slot":"2027-01-02T09:00:00Z","result":"failed","exitCode":2,"detail":"private command"},
         "previousRuns":[{"slot":"private folder","result":"private result","finishedAt":"private raw error"},
                         {"slot":"2026-12-31T09:00:00Z","result":"succeeded"}]}
        """#
        let job = try JSONDecoder().decode(NativeScriptPilot.Job.self, from: Data(data.utf8))
        let pin = Investigation(name: "private name", job: job, phase: .enabled, observed: Date())
        let run = try XCTUnwrap(pin.evidence(.run))
        XCTAssertTrue(run.contains("2027-01-02T09:00:00Z") && run.contains("failed · exit 2"))
        XCTAssertFalse(run.contains("private") || run.contains("succeeded"))
        let schedule = try XCTUnwrap(pin.evidence(.schedule))
        XCTAssertTrue(schedule.contains("succeeded") && schedule.contains("failed"))
        XCTAssertFalse(schedule.contains("private"))
    }

    func testNoRunOrHistoryInEarlierStatus() throws {
        let data = #"{"enabled":false,"held":false,"clockBehind":false}"#
        let job = try JSONDecoder().decode(NativeScriptPilot.Job.self, from: Data(data.utf8))
        let pin = Investigation(name: "private", job: job, phase: .disabled, observed: Date())
        XCTAssertEqual(pin.scopes, [.schedule])
        XCTAssertNil(pin.evidence(.run))
        XCTAssertTrue(try XCTUnwrap(pin.evidence(.schedule)).contains("Disabled"))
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
