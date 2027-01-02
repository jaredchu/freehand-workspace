import XCTest
@testable import ScriptScheduler

/// Synthetic state in a temporary directory. Times and workers are injected. Nothing is registered with launchd.
/// The only real processes are /usr/bin/true, /usr/bin/false and short /bin/sh commands.
final class ScriptSchedulerTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    private struct Interrupted: Error {}

    private let iso = ISO8601DateFormatter()
    private var root = ""
    private var state: String { root + "/state" }
    private var stateFile: String { state + "/state.json" }

    override func setUpWithError() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("script-scheduler-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        // State paths must have no symbolic links, and the temporary directory is reached through /var.
        let resolved = try XCTUnwrap(realpath(made.path, nil))
        defer { free(resolved) }
        root = String(cString: resolved)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: root)
    }

    private func plan(_ executable: String = "/usr/bin/true", _ arguments: [String] = [], time: String = "09:00",
                      zone: String = "Etc/UTC", timeout: Int = 60) -> Plan {
        Plan(time: time, zone: zone, executable: executable, arguments: arguments, workingDirectory: root, timeoutSeconds: timeout)
    }

    private func at(_ text: String) throws -> Date { try XCTUnwrap(iso.date(from: text)) }

    private func scheduler(_ text: String, _ worker: @escaping (Plan) throws -> WorkerResult) throws -> Scheduler {
        let date = try at(text)
        return Scheduler(now: { date }, worker: worker)
    }

    /// Ticks at a time with a worker that must not be called.
    private func quietTick(_ text: String) throws -> Scheduler.Tick {
        try scheduler(text) { _ in XCTFail("Unexpected launch at \(text)"); return .exited(0) }.tick(state)
    }

    private func enable(_ text: String, _ plan: Plan? = nil) throws {
        try scheduler(text) { _ in .exited(0) }.enable(state, plan: plan ?? self.plan())
    }

    private func status(_ text: String) throws -> StatusReport {
        try scheduler(text) { _ in .exited(0) }.status(state)
    }

    private func recorded(_ tick: Scheduler.Tick, file: StaticString = #filePath, line: UInt = #line) throws -> Run {
        guard case .recorded(let run) = tick else {
            XCTFail("Expected a recorded run, got \(tick)", file: file, line: line)
            throw Interrupted()
        }
        return run
    }

    private func message(_ body: () throws -> Void) -> String {
        do { try body(); return "no error" } catch { return "\(error)" }
    }

    // MARK: Timing

    func testRunsOnceInsideGraceAndNotAgainOnDuplicateWakes() throws {
        try enable("2027-01-02T08:00:00Z")
        XCTAssertEqual(try quietTick("2027-01-02T08:59:59Z"), .idle)
        XCTAssertEqual(try status("2027-01-02T08:59:59Z").nextSlot, "2027-01-02T09:00:00Z")

        let count = Counter()
        let run = try recorded(scheduler("2027-01-02T09:10:00Z") { _ in count.add(); return .exited(0) }.tick(state))
        XCTAssertEqual(run.outcome, .succeeded)
        XCTAssertEqual(run.exitCode, 0)
        XCTAssertEqual(count.value, 1)
        XCTAssertEqual(try quietTick("2027-01-02T09:10:00Z"), .idle)
        XCTAssertEqual(try quietTick("2027-01-02T09:11:00Z"), .idle)

        let report = try status("2027-01-02T09:11:00Z")
        XCTAssertEqual(report.latestRun?.slot, "2027-01-02T09:00:00Z")
        XCTAssertEqual(report.latestRun?.result, "succeeded")
        XCTAssertEqual(report.nextSlot, "2027-01-03T09:00:00Z")
        XCTAssertNil(report.unhandledSlot)
    }

    func testBeyondGraceRecordsOnlyTheNewestMiss() throws {
        try enable("2027-01-02T08:00:00Z")
        XCTAssertEqual(try status("2027-01-06T09:10:01Z").unhandledSlot, "2027-01-06T09:00:00Z")
        let run = try recorded(quietTick("2027-01-06T09:10:01Z"))
        XCTAssertEqual(run.outcome, .missed)
        XCTAssertEqual(run.slot, Int64(try at("2027-01-06T09:00:00Z").timeIntervalSince1970))
        XCTAssertEqual(try quietTick("2027-01-06T09:11:00Z"), .idle)
        XCTAssertEqual(try status("2027-01-06T09:11:00Z").nextSlot, "2027-01-07T09:00:00Z")
    }

    func testBacklogRunsOnlyTheNewestSlotInsideGrace() throws {
        try enable("2027-01-02T08:00:00Z")
        let count = Counter()
        let run = try recorded(scheduler("2027-01-09T09:05:00Z") { _ in count.add(); return .exited(0) }.tick(state))
        XCTAssertEqual(run.slot, Int64(try at("2027-01-09T09:00:00Z").timeIntervalSince1970))
        XCTAssertEqual(count.value, 1)
        XCTAssertEqual(try quietTick("2027-01-09T09:06:00Z"), .idle)
    }

    func testEnableNeverClaimsAnEarlierOrEqualSlot() throws {
        try enable("2027-01-02T09:00:00Z")
        XCTAssertEqual(try quietTick("2027-01-02T09:01:00Z"), .idle)
        XCTAssertEqual(try status("2027-01-02T09:01:00Z").nextSlot, "2027-01-03T09:00:00Z")
    }

    func testClockRollbackDoesNotRepeatAHandledSlot() throws {
        try enable("2027-01-02T08:00:00Z")
        _ = try scheduler("2027-01-04T09:00:30Z") { _ in .exited(0) }.tick(state)
        for time in ["2027-01-02T09:00:00Z", "2027-01-03T09:00:30Z", "2027-01-04T08:59:00Z", "2027-01-04T09:00:30Z"] {
            XCTAssertEqual(try quietTick(time), .idle, time)
        }
        XCTAssertTrue(try status("2027-01-03T09:00:30Z").clockBehind)
        XCTAssertEqual(try status("2027-01-03T09:00:30Z").nextSlot, "2027-01-05T09:00:00Z")
    }

    func testDaylightSavingGapIsSkippedAndFoldRunsOnce() throws {
        let berlin = plan(time: "02:30", zone: "Europe/Berlin")
        func due(_ handled: String, _ now: String) throws -> String? {
            Scheduler.latestDue(berlin, after: Int64(try at(handled).timeIntervalSince1970),
                                now: Int64(try at(now).timeIntervalSince1970))
                .map { iso.string(from: Date(timeIntervalSince1970: Double($0))) }
        }
        // No 02:30 on 28 March. The next slot is 02:30 summer time on the 29th.
        XCTAssertNil(try due("2027-03-27T01:30:00Z", "2027-03-28T12:00:00Z"))
        XCTAssertEqual(try due("2027-03-27T01:30:00Z", "2027-03-29T00:30:00Z"), "2027-03-29T00:30:00Z")
        XCTAssertEqual(try due("2027-01-01T00:00:00Z", "2027-03-28T23:00:00Z"), "2027-03-27T01:30:00Z")
        // 02:30 happens twice on 31 October. Only the first one counts.
        XCTAssertEqual(try due("2027-10-30T00:30:00Z", "2027-10-31T00:30:00Z"), "2027-10-31T00:30:00Z")
        XCTAssertNil(try due("2027-10-31T00:30:00Z", "2027-10-31T01:30:00Z"))
        XCTAssertEqual(try due("2027-01-01T00:00:00Z", "2027-10-31T23:00:00Z"), "2027-10-31T00:30:00Z")
    }

    // MARK: Enable and disable

    func testDisableIsIdempotentAndStopsNewClaims() throws {
        try enable("2027-01-02T08:00:00Z")
        try scheduler("2027-01-02T08:30:00Z") { _ in .exited(0) }.disable(state)
        let first = try Data(contentsOf: URL(fileURLWithPath: stateFile))
        try scheduler("2027-01-02T08:40:00Z") { _ in .exited(0) }.disable(state)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: stateFile)), first)
        XCTAssertEqual(try quietTick("2027-01-02T09:00:00Z"), .disabled)
        let report = try status("2027-01-02T09:00:00Z")
        XCTAssertFalse(report.enabled)
        XCTAssertNil(report.nextSlot)
    }

    func testDisableDuringARunKeepsTheResultAndStaysDisabled() throws {
        try enable("2027-01-02T08:00:00Z")
        let path = state
        let other = try scheduler("2027-01-02T09:00:02Z") { _ in .exited(0) }
        let run = try recorded(scheduler("2027-01-02T09:00:01Z") { _ in
            // The lock is free while the program runs, and the claim is already visible.
            XCTAssertEqual(try other.status(path).latestRun?.result, "pending")
            try other.disable(path)
            return .exited(4)
        }.tick(state))
        XCTAssertEqual(run.outcome, .failed)
        let report = try status("2027-01-02T09:01:00Z")
        XCTAssertFalse(report.enabled)
        XCTAssertFalse(report.held)
        XCTAssertEqual(report.latestRun?.exitCode, 4)
        XCTAssertEqual(try quietTick("2027-01-03T09:00:00Z"), .disabled)
    }

    func testEnableCopiesThePlanAndNeverReusesADirectory() throws {
        let manifest = root + "/plan.json"
        let text = #"{"time":"09:00","zone":"Etc/UTC","executable":"/usr/bin/true","arguments":["$HOME *"],"workingDirectory":"\#(root)"}"#
        try text.write(toFile: manifest, atomically: true, encoding: .utf8)
        XCTAssertEqual(SchedulerCLI.run(["enable", state, manifest]).code, 0)
        try text.replacingOccurrences(of: "09:00", with: "10:00").write(toFile: manifest, atomically: true, encoding: .utf8)

        let before = try Data(contentsOf: URL(fileURLWithPath: stateFile))
        let again = SchedulerCLI.run(["enable", state, manifest])
        XCTAssertEqual(again.code, 1)
        XCTAssertTrue(again.err.contains("already exists"), again.err)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: stateFile)), before)
        let stored = try Scheduler().status(state).plan
        XCTAssertEqual(stored.time, "09:00")
        XCTAssertEqual(stored.arguments, ["$HOME *"])
        XCTAssertEqual(stored.timeoutSeconds, 60)
    }

    func testEnableRejectsBadLocationsAndMissingFiles() throws {
        let now = try scheduler("2027-01-02T08:00:00Z") { _ in .exited(0) }
        for path in ["relative", "/", root + "/", root + "/../x", root + "//x", root + "/a\0b", root + "/absent/state"] {
            XCTAssertThrowsError(try now.enable(path, plan: plan()), path)
        }
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: root)
        XCTAssertThrowsError(try now.enable(root + "/link/state", plan: plan()))
        XCTAssertThrowsError(try now.enable(state, plan: plan(root + "/absent")))
        XCTAssertThrowsError(try now.enable(state, plan: plan(root)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: state))
    }

    func testManifestValidation() throws {
        let good: [String: Any] = ["time": "09:00", "zone": "Etc/UTC", "executable": "/usr/bin/true",
                                   "arguments": ["a"], "workingDirectory": "/"]
        func parse(_ changes: [String: Any?]) throws -> Plan {
            var object = good
            for (key, value) in changes { object[key] = value }
            return try Plan.manifest(JSONSerialization.data(withJSONObject: object))
        }
        XCTAssertEqual(try parse([:]).timeoutSeconds, 60)
        XCTAssertEqual(try parse(["timeoutSeconds": 3600]).timeoutSeconds, 3600)
        let bad: [[String: Any?]] = [
            ["time": "9:00"], ["time": "24:00"], ["zone": "Mars/Base"], ["executable": "true"], ["executable": "/"],
            ["executable": "/usr/../bin/true"], ["executable": "/usr/bin/true\0x"], ["arguments": "a"], ["arguments": [1]],
            ["arguments": ["a\0b"]], ["workingDirectory": "~"], ["workingDirectory": "/tmp/"], ["timeoutSeconds": 0],
            ["timeoutSeconds": 3601], ["timeoutSeconds": "60"], ["extra": 1], ["zone": nil], ["arguments": nil]
        ]
        for changes in bad { XCTAssertThrowsError(try parse(changes), "\(changes)") }
        for text in ["", "[]", "{", "null"] { XCTAssertThrowsError(try Plan.manifest(Data(text.utf8)), text) }

        let large = root + "/large.json"
        try Data(repeating: 0x20, count: Plan.manifestLimit + 1).write(to: URL(fileURLWithPath: large))
        XCTAssertTrue(message { _ = try Plan.manifest(at: large) }.contains("larger than"))
        XCTAssertThrowsError(try Plan.manifest(at: root))
        XCTAssertThrowsError(try Plan.manifest(at: root + "/absent.json"))
    }

    // MARK: Claims and damaged state

    func testInterruptedRunIsHeldAndNeverRetried() throws {
        try enable("2027-01-02T08:00:00Z")
        let interrupted = try scheduler("2027-01-02T09:00:05Z") { _ in throw Interrupted() }
        XCTAssertTrue(message { _ = try interrupted.tick(state) }.contains("held"))
        for time in ["2027-01-02T09:00:06Z", "2027-01-03T09:00:00Z", "2027-02-01T12:00:00Z"] {
            guard case .held(let run) = try quietTick(time) else { return XCTFail("Not held at \(time)") }
            XCTAssertNil(run.outcome)
        }
        let report = try status("2027-01-03T09:00:00Z")
        XCTAssertTrue(report.held)
        XCTAssertEqual(report.latestRun?.result, "pending")
        XCTAssertNil(report.nextSlot)
        // Disable stays possible and does not resolve the claim.
        try scheduler("2027-01-03T10:00:00Z") { _ in .exited(0) }.disable(state)
        XCTAssertTrue(try status("2027-01-03T10:00:00Z").held)
        XCTAssertEqual(SchedulerCLI.run(["tick", state]).code, 0)
    }

    func testFailuresAreRecordedAndTheNextDayStillRuns() throws {
        try enable("2027-01-01T08:00:00Z")
        let results: [(WorkerResult, Run.Outcome)] = [
            (.exited(7), .failed), (.signaled(SIGTERM), .signaled), (.timedOut(exit: 0, signal: nil), .timedOut),
            (.timedOut(exit: nil, signal: SIGKILL), .timedOut), (.notStarted("gone"), .notStarted), (.exited(0), .succeeded)
        ]
        for (day, (result, outcome)) in results.enumerated() {
            let time = "2027-01-0\(day + 1)T09:00:00Z"
            XCTAssertEqual(try recorded(scheduler(time) { _ in result }.tick(state)).outcome, outcome)
            XCTAssertEqual(try status(time).latestRun?.result, outcome.rawValue)
            XCTAssertEqual(try quietTick(time), .idle)
        }
    }

    func testConcurrentTicksLaunchOnce() throws {
        try enable("2027-01-02T08:00:00Z")
        let count = Counter(), errors = Counter()
        let path = state
        let shared = try scheduler("2027-01-02T09:00:00Z") { _ in count.add(); usleep(50_000); return .exited(0) }
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do { _ = try shared.tick(path) } catch { errors.add() }
        }
        XCTAssertEqual(count.value, 1)
        XCTAssertEqual(errors.value, 0)
        XCTAssertEqual(try status("2027-01-02T09:00:00Z").latestRun?.result, "succeeded")
    }

    func testBusyLockChangesNothingAndStatusStillReads() throws {
        try enable("2027-01-02T08:00:00Z")
        let fd = open(state + "/lock", O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        var busy = try scheduler("2027-01-02T09:00:00Z") { _ in XCTFail("Launched without the lock"); return .exited(0) }
        busy.lockWait = 0.05
        XCTAssertThrowsError(try busy.tick(state))
        XCTAssertThrowsError(try busy.disable(state))
        let report = try busy.status(state)
        XCTAssertTrue(report.enabled)
        XCTAssertNil(report.latestRun)
    }

    func testDamagedStateFailsClosedAndIsNotReplaced() throws {
        try enable("2027-01-02T08:00:00Z")
        _ = try scheduler("2027-01-02T09:00:00Z") { _ in .exited(0) }.tick(state)
        let file = URL(fileURLWithPath: stateFile)
        let good = try Data(contentsOf: file)
        var lostRun = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any])
        lostRun["latest"] = nil
        var moved = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any])
        moved["handledThrough"] = 0
        let damaged = [Data(), Data("{}".utf8), good.prefix(good.count / 2), Data(repeating: 0x20, count: 600_000),
                       try JSONSerialization.data(withJSONObject: lostRun), try JSONSerialization.data(withJSONObject: moved)]
        for bytes in damaged {
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: bytes)
            try handle.close()
            XCTAssertThrowsError(try quietTick("2027-01-03T09:00:00Z"))
            XCTAssertThrowsError(try status("2027-01-03T09:00:00Z"))
            XCTAssertThrowsError(try scheduler("2027-01-03T09:00:00Z") { _ in .exited(0) }.disable(state))
            XCTAssertEqual(try Data(contentsOf: file), Data(bytes))
        }
    }

    func testMissingOrUnsafeFilesFailClosed() throws {
        try enable("2027-01-02T08:00:00Z")
        let files = FileManager.default
        func refused(_ text: String) {
            XCTAssertThrowsError(try quietTick("2027-01-02T09:00:00Z"), text)
        }
        XCTAssertEqual(chmod(state, 0o755), 0)
        refused("shared directory")
        XCTAssertEqual(chmod(state, 0o700), 0)
        XCTAssertEqual(chmod(stateFile, 0o644), 0)
        refused("shared state")
        XCTAssertEqual(chmod(stateFile, 0o600), 0)

        try files.moveItem(atPath: stateFile, toPath: root + "/moved.json")
        refused("missing state")
        XCTAssertFalse(files.fileExists(atPath: stateFile))
        try files.createSymbolicLink(atPath: stateFile, withDestinationPath: root + "/moved.json")
        refused("linked state")
        try files.removeItem(atPath: stateFile)
        try files.moveItem(atPath: root + "/moved.json", toPath: stateFile)

        try files.removeItem(atPath: state + "/lock")
        refused("missing lock")
        XCTAssertFalse(files.fileExists(atPath: state + "/lock"))
    }

    func testResultIsNotForcedOverDamagedState() throws {
        try enable("2027-01-02T08:00:00Z")
        let file = stateFile
        let tick = try scheduler("2027-01-02T09:00:00Z") { _ in
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
            try handle.truncate(atOffset: 0)
            try handle.close()
            return .exited(0)
        }
        XCTAssertThrowsError(try tick.tick(state))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data())
        XCTAssertThrowsError(try quietTick("2027-01-03T09:00:00Z"))
    }

    // MARK: Real foreground processes

    func testForegroundResults() throws {
        XCTAssertEqual(try ForegroundWorker.run(plan()), .exited(0))
        XCTAssertEqual(try ForegroundWorker.run(plan("/usr/bin/false")), .exited(1))
        XCTAssertEqual(try ForegroundWorker.run(plan("/bin/sh", ["-c", "kill -TERM $$"])), .signaled(SIGTERM))
        guard case .notStarted = try ForegroundWorker.run(plan(root + "/absent")) else { return XCTFail("Started a missing file") }
        // Executable bit but no recognizable format. There is no fallback to a shell.
        let text = root + "/text"
        try "true\n".write(toFile: text, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(text, 0o700), 0)
        guard case .notStarted = try ForegroundWorker.run(plan(text)) else { return XCTFail("Started a file without a format") }
    }

    func testArgumentsDirectoryAndEnvironment() throws {
        setenv("SCRIPT_SCHEDULER_TEST_SECRET", "leak", 1)
        defer { unsetenv("SCRIPT_SCHEDULER_TEST_SECRET") }
        let script = #"printf '%s|%s|%s|%s' "$1" "$PATH" "${SCRIPT_SCHEDULER_TEST_SECRET-unset}" "$(cat)" > out"#
        let result = try ForegroundWorker.run(plan("/bin/sh", ["-c", script, "sh", "$HOME * 'x'"]))
        XCTAssertEqual(result, .exited(0))
        XCTAssertEqual(try String(contentsOfFile: root + "/out", encoding: .utf8),
                       "$HOME * 'x'|/usr/bin:/bin:/usr/sbin:/sbin|unset|")
    }

    func testTimeoutStopsTheChildBeforeReturning() throws {
        XCTAssertEqual(try ForegroundWorker.run(plan("/bin/sleep", ["30"], timeout: 1)), .timedOut(exit: nil, signal: SIGTERM))
        let stubborn = plan("/bin/sh", ["-c", "trap '' TERM; echo $$ > pid; while :; do sleep 1; done"], timeout: 1)
        XCTAssertEqual(try ForegroundWorker.run(stubborn, stopGrace: 0.2), .timedOut(exit: nil, signal: SIGKILL))
        let text = try String(contentsOfFile: root + "/pid", encoding: .utf8)
        let pid = try XCTUnwrap(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        let code = kill(pid, 0), reason = errno
        XCTAssertEqual(code, -1)
        XCTAssertEqual(reason, ESRCH)
    }

    // MARK: Command line

    func testCommandLineReportsJSONAndExitCodes() throws {
        let manifest = root + "/plan.json"
        let text = #"{"time":"09:00","zone":"Etc/UTC","executable":"/usr/bin/false","arguments":[],"workingDirectory":"\#(root)"}"#
        try text.write(toFile: manifest, atomically: true, encoding: .utf8)
        func run(_ time: String, _ arguments: String...) throws -> (code: Int32, out: String, err: String) {
            SchedulerCLI.run(arguments, scheduler: try scheduler(time) { try ForegroundWorker.run($0) })
        }
        XCTAssertEqual(try run("2027-01-02T08:00:00Z", "enable", state, manifest).code, 0)
        XCTAssertEqual(try run("2027-01-02T08:01:00Z", "tick", state).code, 0)
        let failed = try run("2027-01-02T09:00:00Z", "tick", state)
        XCTAssertEqual(failed.code, 2)
        let report = try JSONDecoder().decode(TickReport.self, from: Data(failed.out.utf8))
        XCTAssertEqual(report.tick, "recorded")
        XCTAssertEqual(report.run?.result, "failed")
        XCTAssertEqual(report.run?.exitCode, 1)
        let status = try run("2027-01-02T09:01:00Z", "status", state)
        XCTAssertEqual(try JSONDecoder().decode(StatusReport.self, from: Data(status.out.utf8)).latestRun, report.run)
        XCTAssertEqual(try run("2027-01-02T09:01:00Z", "disable", state).code, 0)
        XCTAssertEqual(try run("2027-01-02T09:01:00Z", "disable", state).code, 0)

        XCTAssertEqual(SchedulerCLI.run(["status", root + "/absent"]).code, 1)
        for arguments in [[], ["tick"], ["tick", state, "--now", "2027-01-02T09:00:00Z"], ["install", state]] {
            XCTAssertEqual(SchedulerCLI.run(arguments).code, 64)
        }
    }

    func testAgentPlistOnlyDescribesTheTick() throws {
        try enable("2027-01-02T08:00:00Z")
        let before = try FileManager.default.subpathsOfDirectory(atPath: root).sorted()
        let result = SchedulerCLI.run(["agent-plist", state, "com.example.daily"], runner: { "/opt/example/a & b" })
        XCTAssertEqual(result.code, 0, result.err)
        let object = try PropertyListSerialization.propertyList(from: Data(result.out.utf8), format: nil)
        let agent = try XCTUnwrap(object as? [String: Any])
        XCTAssertEqual(Set(agent.keys), ["Label", "ProgramArguments", "StartInterval", "RunAtLoad"])
        XCTAssertEqual(agent["Label"] as? String, "com.example.daily")
        XCTAssertEqual(agent["ProgramArguments"] as? [String], ["/opt/example/a & b", "tick", state])
        XCTAssertEqual(agent["StartInterval"] as? Int, 60)
        XCTAssertEqual(agent["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: root).sorted(), before)

        for label in ["", ".x", "a b", "a/b", "a\n", "é", String(repeating: "a", count: 129)] {
            XCTAssertEqual(SchedulerCLI.run(["agent-plist", state, label]).code, 1, label)
        }
        XCTAssertEqual(SchedulerCLI.run(["agent-plist", state, "ok"], runner: { "relative" }).code, 1)
        XCTAssertEqual(SchedulerCLI.run(["agent-plist", root + "/absent", "ok"]).code, 1)
        XCTAssertTrue(try SchedulerCLI.currentRunner().hasPrefix("/"))
    }
}
