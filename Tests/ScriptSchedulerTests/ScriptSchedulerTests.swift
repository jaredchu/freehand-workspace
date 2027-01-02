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
        return Scheduler(now: { date }, worker: { plan, _ in try worker(plan) })
    }

    private func seconds(_ text: String) throws -> Int64 { Int64(try at(text).timeIntervalSince1970) }

    private func launch(_ plan: Plan, slot: String = "2027-01-02T09:00:00Z", stopGrace: Double = 5) throws -> WorkerResult {
        try ForegroundWorker.run(plan, slot: seconds(slot), stopGrace: stopGrace)
    }

    private func due(_ plan: Plan, after handled: String, now: String) throws -> String? {
        try Scheduler.latestDue(plan, after: seconds(handled), now: seconds(now))
            .map { iso.string(from: Date(timeIntervalSince1970: Double($0))) }
    }

    /// Replaces the contents in place, which keeps the private file mode.
    private func overwriteState(_ data: Data, in path: String? = nil) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: (path ?? state) + "/state.json"))
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
        try handle.close()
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

    func testHistoryIsBoundedAndDoesNotChangeClaims() throws {
        try enable("2027-01-01T08:00:00Z")
        for day in 1...12 {
            let time = String(format: "2027-01-%02dT09:00:00Z", day)
            _ = try recorded(scheduler(time) { _ in .notStarted("private reason") }.tick(state))
            XCTAssertEqual(try quietTick(time), .idle)
        }
        let report = try status("2027-01-12T10:00:00Z")
        XCTAssertEqual(report.latestRun?.slot, "2027-01-12T09:00:00Z")
        XCTAssertEqual(report.previousRuns.count, 9)
        XCTAssertEqual(report.previousRuns.first?.slot, "2027-01-11T09:00:00Z")
        XCTAssertEqual(report.previousRuns.last?.slot, "2027-01-03T09:00:00Z")
        XCTAssertTrue(report.previousRuns.allSatisfy { $0.detail == nil })
        XCTAssertEqual(report.nextSlot, "2027-01-13T09:00:00Z")
        var stored = try JSONDecoder().decode(State.self, from: Data(contentsOf: URL(fileURLWithPath: stateFile)))
        stored.previous = [try XCTUnwrap(stored.latest)]
        XCTAssertThrowsError(try stored.validate())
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

    func testWeeklyPlanRunsOnlyOnItsDaysAndNeverReplays() throws {
        // 2 January 2027 is a Saturday.
        var weekly = plan()
        weekly.weekdays = ["Mon", "Thu"]
        try enable("2027-01-02T08:00:00Z", weekly)
        XCTAssertEqual(try quietTick("2027-01-02T09:00:00Z"), .idle)
        XCTAssertEqual(try quietTick("2027-01-03T09:00:00Z"), .idle)
        XCTAssertEqual(try status("2027-01-03T09:00:00Z").nextSlot, "2027-01-04T09:00:00Z")

        let run = try recorded(scheduler("2027-01-04T09:00:30Z") { _ in .exited(0) }.tick(state))
        XCTAssertEqual(run.outcome, .succeeded)
        XCTAssertEqual(run.slot, try seconds("2027-01-04T09:00:00Z"))
        XCTAssertEqual(try quietTick("2027-01-06T09:00:00Z"), .idle)
        XCTAssertEqual(try status("2027-01-06T09:00:00Z").nextSlot, "2027-01-07T09:00:00Z")

        // Thursday 7 and Monday 11 are skipped. Only Thursday 14 is recorded.
        let missed = try recorded(quietTick("2027-01-15T09:00:00Z"))
        XCTAssertEqual(missed.outcome, .missed)
        XCTAssertEqual(missed.slot, try seconds("2027-01-14T09:00:00Z"))
        XCTAssertEqual(try quietTick("2027-01-15T09:01:00Z"), .idle)
        XCTAssertEqual(try status("2027-01-15T09:01:00Z").nextSlot, "2027-01-18T09:00:00Z")
        XCTAssertEqual(try status("2027-01-15T09:01:00Z").plan.weekdays, ["Mon", "Thu"])
    }

    func testWeekdaysFollowTheZoneOfThePlan() throws {
        // Monday 07:00 in Tokyo is still Sunday in UTC.
        var tokyo = plan(time: "07:00", zone: "Asia/Tokyo")
        tokyo.weekdays = ["Mon"]
        XCTAssertEqual(try due(tokyo, after: "2027-01-04T00:00:00Z", now: "2027-01-10T22:00:00Z"), "2027-01-10T22:00:00Z")
        XCTAssertNil(try due(tokyo, after: "2027-01-04T00:00:00Z", now: "2027-01-10T21:59:59Z"))
    }

    func testWeeklyDaylightSavingGapAndFold() throws {
        var berlin = plan(time: "02:30", zone: "Europe/Berlin")
        berlin.weekdays = ["Sun"]
        // Sunday 28 March has no 02:30, so the newest slot is up to two weeks old.
        XCTAssertNil(try due(berlin, after: "2027-03-21T01:30:00Z", now: "2027-03-28T12:00:00Z"))
        XCTAssertNil(try due(berlin, after: "2027-03-21T01:30:00Z", now: "2027-04-04T00:29:59Z"))
        XCTAssertEqual(try due(berlin, after: "2027-01-01T00:00:00Z", now: "2027-04-04T00:29:59Z"), "2027-03-21T01:30:00Z")
        XCTAssertEqual(try due(berlin, after: "2027-03-21T01:30:00Z", now: "2027-04-04T00:30:00Z"), "2027-04-04T00:30:00Z")
        // Sunday 31 October has 02:30 twice. Only the first one counts.
        XCTAssertEqual(try due(berlin, after: "2027-10-24T00:30:00Z", now: "2027-10-31T00:30:00Z"), "2027-10-31T00:30:00Z")
        XCTAssertNil(try due(berlin, after: "2027-10-31T00:30:00Z", now: "2027-10-31T01:30:00Z"))
        XCTAssertEqual(try due(berlin, after: "2027-10-24T00:30:00Z", now: "2027-10-31T01:30:00Z"), "2027-10-31T00:30:00Z")
        XCTAssertEqual(try due(berlin, after: "2027-10-31T00:30:00Z", now: "2027-11-07T01:30:00Z"), "2027-11-07T01:30:00Z")
    }

    func testGraceBorders() throws {
        // Minutes, the last second late that still runs, and the limit named in a miss.
        let cases: [(minutes: Int?, last: Double, limit: Int)] = [
            (nil, 600, 600), (0, 59.9, 59), (1, 60, 60), (10, 600, 600), (60, 3600, 3600)
        ]
        let enabled = try at("2027-01-02T08:00:00Z"), slot = try at("2027-01-02T09:00:00Z")
        for (index, item) in cases.enumerated() {
            var timed = plan()
            timed.graceMinutes = item.minutes
            for late in [false, true] {
                let path = root + "/grace-\(index)-\(late)"
                try Scheduler(now: { enabled }).enable(path, plan: timed)
                let count = Counter()
                let time = slot.addingTimeInterval(late ? Double(item.limit + 1) : item.last)
                let tick = try Scheduler(now: { time }, worker: { _, _ in count.add(); return .exited(0) }).tick(path)
                let run = try recorded(tick)
                XCTAssertEqual(run.outcome, late ? .missed : .succeeded, path)
                XCTAssertEqual(count.value, late ? 0 : 1, path)
                if late {
                    XCTAssertEqual(run.detail, "First seen \(item.limit + 1) seconds after the slot. The limit is \(item.limit). Not run.")
                }
            }
        }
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
        XCTAssertEqual(try parse(["timeoutSeconds": 43_200]).timeoutSeconds, 43_200)
        let bad: [[String: Any?]] = [
            ["time": "9:00"], ["time": "24:00"], ["zone": "Mars/Base"], ["executable": "true"], ["executable": "/"],
            ["executable": "/usr/../bin/true"], ["executable": "/usr/bin/true\0x"], ["arguments": "a"], ["arguments": [1]],
            ["arguments": ["a\0b"]], ["workingDirectory": "~"], ["workingDirectory": "/tmp/"], ["timeoutSeconds": 0],
            ["timeoutSeconds": 43_201], ["timeoutSeconds": "60"], ["extra": 1], ["zone": nil], ["arguments": nil]
        ]
        for changes in bad { XCTAssertThrowsError(try parse(changes), "\(changes)") }
        for text in ["", "[]", "{", "null"] { XCTAssertThrowsError(try Plan.manifest(Data(text.utf8)), text) }

        let large = root + "/large.json"
        try Data(repeating: 0x20, count: Plan.manifestLimit + 1).write(to: URL(fileURLWithPath: large))
        XCTAssertTrue(message { _ = try Plan.manifest(at: large) }.contains("larger than"))
        XCTAssertThrowsError(try Plan.manifest(at: root))
        XCTAssertThrowsError(try Plan.manifest(at: root + "/absent.json"))
    }

    func testOptionalManifestKeys() throws {
        func parse(_ key: String, _ value: Any) throws -> Plan {
            let object: [String: Any] = ["time": "09:00", "zone": "Etc/UTC", "executable": "/usr/bin/true",
                                         "arguments": [String](), "workingDirectory": "/", key: value]
            return try Plan.manifest(JSONSerialization.data(withJSONObject: object))
        }
        func variables(_ count: Int) -> [String: String] {
            Dictionary(uniqueKeysWithValues: (0..<count).map { ("SYNTHETIC_\($0)", "x") })
        }
        XCTAssertEqual(try parse("weekdays", ["Sun", "Mon"]).weekdays, ["Sun", "Mon"])
        let all = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        XCTAssertEqual(try parse("weekdays", all).weekdays, all)
        XCTAssertEqual(try parse("graceMinutes", 0).graceMinutes, 0)
        XCTAssertEqual(try parse("graceMinutes", 60).graceMinutes, 60)
        let widest = [String(repeating: "A", count: 64): String(repeating: "x", count: 4096), "_a1": ""]
        XCTAssertEqual(try parse("environment", widest).environment, widest)
        XCTAssertEqual(try parse("environment", variables(64)).environment?.count, 64)
        for id in ["a", "9-lives", String(repeating: "a", count: 64)] { XCTAssertEqual(try parse("jobID", id).jobID, id) }

        let weekdays: [Any] = [[String](), ["mon"], ["Monday"], ["Mon", "Mon"], ["Mon", ""], "Mon", [1], NSNull()]
        let graces: [Any] = [-1, 61, 1.5, "10", true, NSNull()]
        let environments: [Any] = [
            [String](), "A=B", ["A": 1], ["": "x"], ["1A": "x"], ["A-B": "x"], ["A=B": "x"], ["A ": "x"], ["É": "x"],
            ["\u{212A}": "x"], ["PATH": "/tmp"], ["HOME": "/tmp"], ["SCHEDULED_JOB": "x"], ["SCHEDULED_SLOT": "x"],
            ["A": "a\0b"], [String(repeating: "A", count: 65): "x"], ["A": String(repeating: "x", count: 4097)],
            variables(65), NSNull()
        ]
        let ids: [Any] = ["", "A", "-a", "a_b", "a.b", "a/b", "a b", "a\n", "é", String(repeating: "a", count: 65), 1, NSNull()]
        for (key, values) in [("weekdays", weekdays), ("graceMinutes", graces), ("environment", environments), ("jobID", ids)] {
            for value in values { XCTAssertThrowsError(try parse(key, value), "\(key): \(value)") }
        }
    }

    // MARK: Older plans and states

    /// The stored form before weekdays, graceMinutes, environment and jobID existed. Do not add keys here.
    private struct OldState: Encodable {
        struct Plan: Encodable {
            let time, zone, executable: String
            let arguments: [String]
            let workingDirectory: String
            let timeoutSeconds: Int
        }
        struct Run: Encodable {
            let id: UUID
            let slot, claimedAt: Int64
            var finishedAt: Int64?
            var outcome: String?
            var exitCode: Int32?
        }
        let format = 1
        let plan: Plan
        let enabledAt: Int64
        let enabled = true
        let handledThrough: Int64
        var latest: Run?

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
    }

    private func oldState(_ run: OldState.Run? = nil) throws -> OldState {
        let time = try seconds("2027-01-02T08:00:00Z")
        let plan = OldState.Plan(time: "09:00", zone: "Etc/UTC", executable: "/usr/bin/true", arguments: ["a/b"],
                                 workingDirectory: root, timeoutSeconds: 60)
        return OldState(plan: plan, enabledAt: time, handledThrough: run?.slot ?? time, latest: run)
    }

    func testOldManifestIsStoredInItsOldFormWithOldDefaults() throws {
        let manifest = root + "/plan.json"
        let text = #"{"time":"09:00","zone":"Etc/UTC","executable":"/usr/bin/true","arguments":["a/b"],"workingDirectory":"\#(root)"}"#
        try text.write(toFile: manifest, atomically: true, encoding: .utf8)
        try enable("2027-01-02T08:00:00Z", Plan.manifest(at: manifest))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: stateFile)), try oldState().encoded())
        XCTAssertEqual(try status("2027-01-02T08:00:00Z").plan.graceSeconds, 600)
    }

    func testOldStateKeepsItsFormAndDailyBehavior() throws {
        try enable("2027-01-02T08:00:00Z")
        let first = try seconds("2027-01-02T09:00:00Z")
        try overwriteState(oldState(.init(id: UUID(), slot: first, claimedAt: first + 5, finishedAt: first + 6,
                                          outcome: "succeeded", exitCode: 0)).encoded())
        XCTAssertEqual(try quietTick("2027-01-02T09:01:00Z"), .idle)
        // Sunday, at the end of the original ten minutes.
        let run = try recorded(scheduler("2027-01-03T09:10:00Z") { _ in .exited(0) }.tick(state))
        XCTAssertEqual(run.outcome, .succeeded)
        let expected = try oldState(.init(id: run.id, slot: run.slot, claimedAt: run.claimedAt, finishedAt: run.finishedAt,
                                          outcome: "succeeded", exitCode: 0)).encoded()
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: stateFile)), expected)
    }

    func testOldPendingClaimStaysHeld() throws {
        try enable("2027-01-02T08:00:00Z")
        let slot = try seconds("2027-01-02T09:00:00Z")
        let bytes = try oldState(.init(id: UUID(), slot: slot, claimedAt: slot)).encoded()
        try overwriteState(bytes)
        guard case .held = try quietTick("2027-01-03T09:00:00Z") else { return XCTFail("Not held") }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: stateFile)), bytes)
    }

    /// Plans with the state format each must use. Older runners accept only format 1 and ignore unknown plan keys.
    private func formatCases() -> [(name: String, format: Int, plan: Plan)] {
        func changed(_ change: (inout Plan) -> Void) -> Plan {
            var result = plan()
            change(&result)
            return result
        }
        return [
            ("old", 1, plan()),
            ("timeout-3600", 1, plan(timeout: 3600)),
            ("timeout-3601", 2, plan(timeout: 3601)),
            ("weekdays", 2, changed { $0.weekdays = ["Mon"] }),
            ("grace", 2, changed { $0.graceMinutes = 10 }),
            ("environment", 2, changed { $0.environment = ["REPORT_MODE": "short"] }),
            ("empty-environment", 2, changed { $0.environment = [:] }),
            ("job", 2, changed { $0.jobID = "weekly-report" })
        ]
    }

    private func storedObject(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path + "/state.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testStateFormatFollowsThePlanThroughEveryUpdate() throws {
        // The slot is on a Monday.
        let enabled = try at("2027-01-02T08:00:00Z"), slot = try at("2027-01-04T09:00:00Z")
        for item in formatCases() {
            let path = root + "/" + item.name
            try Scheduler(now: { enabled }).enable(path, plan: item.plan)
            XCTAssertEqual(try storedObject(path)["format"] as? Int, item.format, item.name)

            let later = Scheduler(now: { slot }, worker: { _, _ in .exited(0) })
            XCTAssertEqual(try recorded(later.tick(path)).outcome, .succeeded, item.name)
            XCTAssertEqual(try storedObject(path)["format"] as? Int, item.format, item.name)
            try later.disable(path)
            XCTAssertEqual(try storedObject(path)["format"] as? Int, item.format, item.name)

            let report = try later.status(path)
            XCTAssertFalse(report.enabled, item.name)
            XCTAssertEqual(report.plan, item.plan, item.name)
        }
    }

    func testFormatThatDoesNotMatchThePlanIsRefusedAndLeftUnchanged() throws {
        let enabled = try at("2027-01-02T08:00:00Z"), slot = try at("2027-01-04T09:00:00Z")
        let later = Scheduler(now: { slot }, worker: { _, _ in XCTFail("Launched from a refused state"); return .exited(0) })
        for item in formatCases() {
            let path = root + "/" + item.name
            try Scheduler(now: { enabled }).enable(path, plan: item.plan)
            var object = try storedObject(path)
            // The other known format first, then unknown, mistyped and missing ones.
            let formats: [Any?] = [3 - item.format, 0, 3, "\(item.format)", nil]
            for format in formats {
                object["format"] = format
                let bytes = try JSONSerialization.data(withJSONObject: object)
                try overwriteState(bytes, in: path)
                let note = "\(item.name), format \(String(describing: format))"
                XCTAssertTrue(message { _ = try later.tick(path) }.contains("left unchanged"), note)
                XCTAssertTrue(message { _ = try later.status(path) }.contains("left unchanged"), note)
                XCTAssertTrue(message { try later.disable(path) }.contains("left unchanged"), note)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path + "/state.json")), bytes, note)
            }
            // Only the format was wrong.
            object["format"] = item.format
            try overwriteState(JSONSerialization.data(withJSONObject: object), in: path)
            XCTAssertEqual(try later.status(path).plan, item.plan, item.name)
        }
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

    func testInterruptedWeeklyRunIsHeldOverLaterSlots() throws {
        var weekly = plan()
        weekly.weekdays = ["Mon"]
        try enable("2027-01-02T08:00:00Z", weekly)
        let interrupted = try scheduler("2027-01-04T09:00:05Z") { _ in throw Interrupted() }
        XCTAssertTrue(message { _ = try interrupted.tick(state) }.contains("held"))
        for time in ["2027-01-05T09:00:00Z", "2027-01-11T09:00:00Z", "2027-03-01T09:00:00Z"] {
            guard case .held(let run) = try quietTick(time) else { return XCTFail("Not held at \(time)") }
            XCTAssertEqual(run.slot, try seconds("2027-01-04T09:00:00Z"))
            XCTAssertNil(try status(time).nextSlot)
            XCTAssertNil(try status(time).unhandledSlot)
        }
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
        XCTAssertEqual(try launch(plan()), .exited(0))
        XCTAssertEqual(try launch(plan("/usr/bin/false")), .exited(1))
        XCTAssertEqual(try launch(plan("/bin/sh", ["-c", "kill -TERM $$"])), .signaled(SIGTERM))
        guard case .notStarted = try launch(plan(root + "/absent")) else { return XCTFail("Started a missing file") }
        // Executable bit but no recognizable format. There is no fallback to a shell.
        let text = root + "/text"
        try "true\n".write(toFile: text, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(text, 0o700), 0)
        guard case .notStarted = try launch(plan(text)) else { return XCTFail("Started a file without a format") }
    }

    func testArgumentsDirectoryAndEnvironment() throws {
        setenv("SCRIPT_SCHEDULER_TEST_SECRET", "leak", 1)
        defer { unsetenv("SCRIPT_SCHEDULER_TEST_SECRET") }
        let script = #"printf '%s|%s|%s|%s' "$1" "$PATH" "${SCRIPT_SCHEDULER_TEST_SECRET-unset}" "$(cat)" > out"#
        let result = try launch(plan("/bin/sh", ["-c", script, "sh", "$HOME * 'x'"]))
        XCTAssertEqual(result, .exited(0))
        XCTAssertEqual(try String(contentsOfFile: root + "/out", encoding: .utf8),
                       "$HOME * 'x'|/usr/bin:/bin:/usr/sbin:/sbin|unset|")
    }

    func testProgramGetsItsEnvironmentAndTheClaimedSlot() throws {
        for (name, value) in [("SCHEDULED_JOB", "wrong"), ("SCHEDULED_SLOT", "wrong"), ("SCRIPT_SCHEDULER_TEST_SECRET", "leak")] {
            setenv(name, value, 1)
        }
        defer { for name in ["SCHEDULED_JOB", "SCHEDULED_SLOT", "SCRIPT_SCHEDULER_TEST_SECRET"] { unsetenv(name) } }
        let script = #"printf '%s|%s|%s|%s|%s|%s|%s' "${SCHEDULED_JOB-unset}" "${SCHEDULED_SLOT-unset}" "${REPORT_MODE-unset}" "#
            + #""${EMPTY-unset}" "$PATH" "${HOME:+home}" "${SCRIPT_SCHEDULER_TEST_SECRET-unset}" > out"#
        var job = plan("/bin/sh", ["-c", script])
        job.weekdays = ["Mon"]
        job.graceMinutes = 5
        job.environment = ["REPORT_MODE": "synthetic $HOME; 'x'", "EMPTY": ""]
        job.jobID = "weekly-report"
        try enable("2027-01-02T08:00:00Z", job)

        // The default worker, as the command line uses it, ticking three minutes after the slot.
        let late = try at("2027-01-04T09:03:07Z")
        XCTAssertEqual(try recorded(Scheduler(now: { late }).tick(state)).outcome, .succeeded)
        XCTAssertEqual(try String(contentsOfFile: root + "/out", encoding: .utf8),
                       "weekly-report|2027-01-04T09:00:00Z|synthetic $HOME; 'x'||/usr/bin:/bin:/usr/sbin:/sbin|home|unset")
        let report = try XCTUnwrap(status("2027-01-04T09:04:00Z").latestRun)
        XCTAssertEqual(report.slot, "2027-01-04T09:00:00Z")
        XCTAssertEqual(report.claimedAt, "2027-01-04T09:03:07Z")

        // Without the new keys a program still gets only PATH and HOME.
        XCTAssertEqual(try launch(plan("/bin/sh", ["-c", script])), .exited(0))
        XCTAssertEqual(try String(contentsOfFile: root + "/out", encoding: .utf8),
                       "unset|unset|unset|unset|/usr/bin:/bin:/usr/sbin:/sbin|home|unset")
    }

    func testTimeoutStopsTheChildBeforeReturning() throws {
        XCTAssertEqual(try launch(plan("/bin/sleep", ["30"], timeout: 1)), .timedOut(exit: nil, signal: SIGTERM))
        let stubborn = plan("/bin/sh", ["-c", "trap '' TERM; echo $$ > pid; while :; do sleep 1; done"], timeout: 1)
        XCTAssertEqual(try launch(stubborn, stopGrace: 0.2), .timedOut(exit: nil, signal: SIGKILL))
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
            SchedulerCLI.run(arguments, scheduler: try scheduler(time) { try self.launch($0) })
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
