import XCTest
import FreehandCore
@testable import ScheduleBridge
@testable import FreehandWorkspace

final class ScheduleInventoryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1778576400)
    private let row = """
        {"id":"mirror","kind":"script","timezone":"Etc/UTC","weekdays":[0,1],"at":"09:00",
         "graceMinutes":10,"configuration":"matched","loaded":false,"disabled":true,
         "nominal":1778576400,"nextNominal":1779094800,"history":"unknown"}
        """

    private func snapshot(_ rows: [String]) throws -> ScheduleSnapshot {
        let json = "{\"schema\":1,\"observed\":1778576400,\"jobs\":[\(rows.joined(separator: ","))]}"
        return try ScheduleSnapshot.read(Data(json.utf8), now: now)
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

    @MainActor func testScheduleTabSearchAndFiltersShareDetailWithoutReadingAgain() async throws {
        let second = row.replacingOccurrences(of: "mirror", with: "archive")
        let sample = try snapshot([row, second])
        var calls = 0
        let inventory = ScheduleInventory { _ in calls += 1; return sample }
        XCTAssertEqual(WorkspaceTab.allCases, [.projects, .schedules])
        await inventory.read(inventory.request)
        XCTAssertEqual(calls, 0)
        inventory.begin(watch: false)
        await inventory.read(inventory.request)
        XCTAssertTrue(inventory.showingOverview)
        XCTAssertNil(inventory.list.selectedID)
        inventory.query = "ARCH"
        XCTAssertEqual(inventory.rows.map(\.id), ["archive"])
        inventory.select("mirror") // stale sidebar event
        XCTAssertEqual(inventory.list.selectedID, "archive")
        inventory.choose(.enabled)
        XCTAssertNil(inventory.list.selected)
        inventory.choose(.paused)
        XCTAssertEqual(inventory.list.selected?.id, "archive")
        inventory.query = ""
        XCTAssertEqual(inventory.rows.count, 2)
        inventory.select("mirror")
        XCTAssertEqual(inventory.list.selected?.id, "mirror")
        XCTAssertEqual(calls, 1)
        inventory.overview()
        XCTAssertTrue(inventory.showingOverview)
        XCTAssertNil(inventory.list.selected)
        XCTAssertEqual(inventory.rows.count, 2)
        inventory.stop()
        XCTAssertNil(inventory.list.snapshot)
    }

    @MainActor func testLeavingSchedulesRejectsLateWatchAndDoesNotRestartOnReturn() async throws {
        let sample = try snapshot([row])
        var pending: CheckedContinuation<ScheduleSnapshot, Never>?
        var calls = 0
        let inventory = ScheduleInventory { watching in
            calls += 1
            if watching { return await withCheckedContinuation { pending = $0 } }
            return sample
        }
        inventory.begin(watch: true)
        let request = try XCTUnwrap(inventory.request)
        let task = Task { await inventory.read(request) }
        while pending == nil { await Task.yield() }
        inventory.leaveSchedules()
        inventory.begin(watch: false) // no overlapping reads
        XCTAssertNil(inventory.request)
        pending?.resume(returning: sample)
        await task.value
        await inventory.read(inventory.request)
        XCTAssertFalse(inventory.watching)
        XCTAssertFalse(inventory.reading)
        XCTAssertNil(inventory.list.snapshot)
        XCTAssertEqual(calls, 1)
        inventory.begin(watch: false)
        await inventory.read(request) // stale task cannot consume the next request
        XCTAssertEqual(calls, 1)
        await inventory.read(inventory.request)
        XCTAssertTrue(inventory.showingOverview)
        XCTAssertNil(inventory.list.selectedID)
        XCTAssertEqual(calls, 2)
    }

    private var live: String {
        row.replacingOccurrences(of: "\"unknown\"", with: """
            "recorded","latest":{"slot":1778576300,"started":1778576352,"status":"running",
            "runner":"present","events":[{"stage":"scriptVerified","at":1778576354},{"stage":"scriptSpawned","at":1778576355}]}
            """)
    }

    func testOverviewKeepsTimerAndActivityIndependentAndSortsVerifiedSlots() throws {
        let active = row.replacingOccurrences(of: "mirror", with: "agent")
            .replacingOccurrences(of: "\"loaded\":false,\"disabled\":true", with: "\"loaded\":true,\"disabled\":false,\"pathMatches\":true")
        let soon = active.replacingOccurrences(of: "agent", with: "early").replacingOccurrences(of: "1779094800", with: "1778576500")
        let drift = soon.replacingOccurrences(of: "early", with: "drift").replacingOccurrences(of: "matched", with: "drift")
        let unknown = live.replacingOccurrences(of: "mirror", with: "waiting").replacingOccurrences(of: "present", with: "suspended")
        var list = ScheduleList()
        list.replace(try snapshot([row]))
        XCTAssertFalse(ScheduleOverview(list: list).sampled)
        list.replace(try snapshot([active, drift, soon, live, unknown]), watching: true)
        let overview = ScheduleOverview(list: list)
        XCTAssertEqual(overview.enabled, 3)
        XCTAssertEqual(overview.paused, 2)
        XCTAssertEqual(overview.running.map(\.id), ["mirror"])
        XCTAssertEqual(overview.running.first?.status, ScheduleOverview.duration(48))
        XCTAssertTrue(overview.running.first?.detail.contains("Bash process started") == true)
        XCTAssertEqual(overview.attention.map(\.id), ["agent", "drift", "early", "waiting"])
        XCTAssertEqual(overview.upcoming.map(\.id), ["early", "agent"])
    }

    @MainActor func testBackgroundWatchKeepsOneRequestAndCountsOnlyNewObservedResults() async throws {
        let open = try snapshot([live])
        let closed = try snapshot([live.replacingOccurrences(of: "\"status\":\"running\"", with: "\"status\":\"failed\",\"finished\":1778576400")
            .replacingOccurrences(of: "\"runner\":\"present\",", with: "")])
        var calls = 0
        let inventory = ScheduleInventory { watch in
            XCTAssertTrue(watch)
            calls += 1
            return calls == 1 ? open : closed
        }
        inventory.begin(watch: true)
        let request = inventory.request
        await inventory.read(request) {
            XCTAssertEqual(inventory.request, request)
            if calls == 1 {
                inventory.select("mirror")
                inventory.background = true
                inventory.leaveSchedules()
                XCTAssertEqual(inventory.counts(at: now), "1 running · 0 attention")
                XCTAssertNil(inventory.counts(at: now.addingTimeInterval(16)))
                inventory.begin(watch: true)
            } else if calls == 2 {
                XCTAssertEqual(inventory.counts(at: now), "0 running · 1 attention · 1 new")
                inventory.returnToSchedules()
                XCTAssertEqual(inventory.list.selected?.latest?.status, .failed)
                inventory.leaveSchedules()
            } else {
                XCTAssertEqual(inventory.counts(at: now), "0 running · 1 attention")
                inventory.stop()
            }
        }
        XCTAssertEqual(calls, 3)
        XCTAssertFalse(inventory.background)
        XCTAssertNil(inventory.request)
        XCTAssertNil(inventory.counts(at: now))
    }

    @MainActor func testBackgroundFailureHidesPreviousSampleAndRequiresOptInAgain() async throws {
        let sample = try snapshot([live])
        var calls = 0
        let inventory = ScheduleInventory { _ in
            calls += 1
            guard calls == 1 else { throw ScheduleSnapshot.Failure.invalid }
            return sample
        }
        inventory.begin(watch: true)
        inventory.background = true
        await inventory.read(inventory.request) { inventory.leaveSchedules() }
        XCTAssertNotNil(inventory.problem)
        XCTAssertFalse(inventory.background)
        XCTAssertNil(inventory.list.snapshot)
        XCTAssertNil(inventory.counts(at: now))
        XCTAssertFalse(inventory.watching)
        XCTAssertEqual(calls, 2)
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

    func testDriftCoexistsWithPauseAndPartialEvidence() throws {
        var list = ScheduleList()
        let drift = row.replacingOccurrences(of: "matched", with: "drift")
        let unknown = row.replacingOccurrences(of: "mirror", with: "alias").replacingOccurrences(of: "false", with: "null")
        list.replace(try snapshot([drift, unknown]))
        XCTAssertEqual(list.jobs.count, 2)
        list.choose(.paused)
        XCTAssertEqual(list.rows.count, 1)
        XCTAssertTrue(try XCTUnwrap(list.selected).summary.contains("Paused, configuration drift"))
        list.choose(.attention)
        XCTAssertEqual(list.rows.count, 2)
        XCTAssertEqual(list.rows.last?.timerTitle, "Unknown")
        XCTAssertTrue(list.fresh(at: now.addingTimeInterval(60)))
        XCTAssertFalse(list.fresh(at: now.addingTimeInterval(61)))
        XCTAssertFalse(list.fresh(at: now.addingTimeInterval(-1)))
    }

    func testSelectionSurvivesRefreshWithoutCorruptingCounts() throws {
        var list = ScheduleList()
        list.replace(try snapshot([row]))
        list.choose(.paused)
        let loaded = row.replacingOccurrences(of: "false", with: "true")
            .replacingOccurrences(of: "\"disabled\":true", with: "\"disabled\":false,\"pathMatches\":true")
        let other = row.replacingOccurrences(of: "mirror", with: "other")
        list.replace(try snapshot([other, loaded]))
        XCTAssertEqual(list.selected?.id, "mirror")
        XCTAssertEqual(list.selected?.timerTitle, "Enabled")
        XCTAssertEqual(list.selected?.evidenceTitle, "Not inspected")
        XCTAssertEqual(list.rows.count, 2)
        XCTAssertEqual(list.jobs.filter { list.filter.includes($0) }.map(\.id), ["other"])
        list.replace(try snapshot([other]))
        XCTAssertEqual(list.selectedID, "other")
        list.replace(try snapshot([]))
        XCTAssertNil(list.selectedID)
    }

    func testHistoricalResultIsNotNominalAndRunningIsUncertain() throws {
        let history = row.replacingOccurrences(of: "\"unknown\"", with: """
            "recorded","latest":{"slot":1778490000,"started":1778490001,"status":"running"}
            """)
        let jobs = try snapshot([history]).jobs
        let job = try XCTUnwrap(jobs.first)
        XCTAssertTrue(job.needsAttention)
        XCTAssertNil(job.nominalResult)
        XCTAssertEqual(job.evidenceTitle, "Uncertain")
        XCTAssertEqual(job.cadence, "Mon, Tue · 09:00 · Etc/UTC")
        XCTAssertEqual(job.localTime(job.nominal), "12 May 2026 · 09:00:00 +0000")
        XCTAssertNotEqual(job.localTime(job.latest?.started), job.localTime(job.nominal))
    }

    func testWatchRejectsMismatchedStageEvidence() throws {
        let script = row.replacingOccurrences(of: "\"unknown\"", with: """
            "recorded","latest":{"slot":1778490000,"started":1778490001,"status":"failed","finished":1778490005,
            "events":[{"stage":"scriptVerified","at":1778490001},{"stage":"scriptSpawned","at":1778490002}]}
            """)
        XCTAssertEqual(try snapshot([script]).jobs.first?.latest?.events?.last?.stage, .scriptSpawned)
        for invalid in ["scriptVerified", "firstText", "unknown"] {
            XCTAssertThrowsError(try snapshot([script.replacingOccurrences(of: "scriptSpawned", with: invalid)]))
        }
        for time in ["1778490000", "1778490006"] {
            XCTAssertThrowsError(try snapshot([script.replacingOccurrences(of: "1778490002", with: time)]))
        }
        let agent = script.replacingOccurrences(of: "scriptVerified", with: "promptRead")
            .replacingOccurrences(of: "scriptSpawned", with: "sessionCreated")
            .replacingOccurrences(of: "script", with: "scheduler")
        XCTAssertThrowsError(try snapshot([agent]))
        let confirmed = agent.replacingOccurrences(of: "\"events\"", with: "\"sessionRecorded\":true,\"events\"")
        XCTAssertEqual(try snapshot([confirmed]).jobs.first?.latest?.events?.count, 2)
    }

    func testRunnerEvidenceAndReconnect() throws {
        var list = ScheduleList()
        func attempt(_ state: String) -> String {
            row.replacingOccurrences(of: "\"unknown\"", with: """
                "recorded","latest":{"slot":1778490000,"started":1778490001,"status":"running",
                "runner":"\(state)","events":[{"stage":"scriptVerified","at":1778490001}]}
                """)
        }
        let present = try snapshot([attempt("present")])
        list.replace(present, watching: true)
        list.choose(.running)
        XCTAssertTrue(list.fresh(at: now.addingTimeInterval(15)))
        XCTAssertFalse(list.fresh(at: now.addingTimeInterval(16)))
        for (state, title) in [("present", "Running"), ("suspended", "Unresponsive"),
                               ("present", "Running"), ("gone", "Interrupted*")] {
            list.replace(try snapshot([attempt(state)]), watching: true)
            let selected = try XCTUnwrap(list.selected)
            XCTAssertEqual(selected.evidence(watching: true), title)
            XCTAssertEqual(selected.needsAttention, state != "present")
            XCTAssertEqual(list.filter.includes(selected, watching: true), state == "present")
            XCTAssertEqual(selected.latest?.status, .uncertain)
            XCTAssertTrue(selected.openRecord)
        }
        XCTAssertThrowsError(try snapshot([attempt("dead")]))
        let finished = attempt("present").replacingOccurrences(of: "\"running\"", with: "\"failed\",\"finished\":1778490010")
        XCTAssertThrowsError(try snapshot([finished]))
        let empty = attempt("present").replacingOccurrences(of: "\"events\"", with: "\"absent\"")
        XCTAssertThrowsError(try snapshot([empty]))
    }

    func testWatchTimelineAndSelectionAfterCompletion() throws {
        let engine = row.replacingOccurrences(of: "script", with: "scheduler")
            .replacingOccurrences(of: "false", with: "true")
            .replacingOccurrences(of: "\"disabled\":true", with: "\"disabled\":false,\"pathMatches\":true")
        let open = engine.replacingOccurrences(of: "\"unknown\"", with: """
            "recorded","latest":{"slot":1778490000,"started":1778490001,"status":"running","sessionRecorded":true}
            """)
        var list = ScheduleList()
        list.replace(try snapshot([open]), watching: true)
        list.choose(.open)
        XCTAssertTrue(list.fresh(at: now.addingTimeInterval(15)))
        XCTAssertFalse(list.fresh(at: now.addingTimeInterval(16)))
        XCTAssertEqual(list.selected?.latest?.sessionRecorded, true)
        XCTAssertEqual(list.selected?.evidence(watching: true), "Unknown")
        XCTAssertTrue(try XCTUnwrap(list.selected).needsAttention)
        let failed = open.replacingOccurrences(of: "\"running\"", with: "\"failed\",\"finished\":1778490040")
        list.replace(try snapshot([failed]), watching: true)
        XCTAssertEqual(list.rows.count, 1)
        XCTAssertEqual(list.selected?.id, "mirror")
        XCTAssertEqual(list.selected?.latest?.status, .failed)
        XCTAssertFalse(list.filter.includes(try XCTUnwrap(list.selected)))
        list.replace(try snapshot([engine]), watching: true)
        XCTAssertNil(list.selected?.latest)
        list.choose(.attention)
        XCTAssertEqual(list.rows.count, 1)
        XCTAssertEqual(list.selected?.evidence(watching: true), "Unknown")
        list.replace(try snapshot([open]), watching: true)
        XCTAssertTrue(try XCTUnwrap(list.selected).openRecord)
        XCTAssertThrowsError(try snapshot([open.replacingOccurrences(of: "scheduler", with: "script")]))
    }

    @MainActor func testMessagesDoNotExposeRawDiagnostics() {
        let error = NSError(domain: "secret-path", code: 1, userInfo: [NSLocalizedDescriptionKey: "secret-report"])
        XCTAssertFalse(ScheduleInventory.message(for: error).contains("secret"))
        XCTAssertTrue(ScheduleInventory.message(for: ScheduleCapture.Failure.timeout).contains("timed out"))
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
            XCTAssertEqual($0 as? ScheduleSnapshot.Failure, .invalid)
        }
        XCTAssertThrowsError(try ScheduleCapture.run(executable: "/usr/bin/false", arguments: [], home: home))
    }

    func testFailureAttributionAndCurrentPinStaySeparate() throws {
        let failed = row.replacingOccurrences(of: "\"history\":\"unknown\"", with: """
        "history":"recorded","latest":{"slot":1,"started":2,"finished":3,"status":"failed","exitCode":70,"error":"secret"}
        """)
        let drift = row.replacingOccurrences(of: "mirror", with: "other")
            .replacingOccurrences(of: "\"matched\"", with: "\"drift\",\"mismatch\":\"config\"")
        let sample = try snapshot([failed, drift])
        var list = ScheduleList()
        list.replace(sample)
        let rows = ScheduleOverview(list: list).attention
        XCTAssertEqual(rows.map(\.status), ["Failed", "Configuration drift"])
        XCTAssertTrue(rows[0].detail.contains("Exit status 70"))
        XCTAssertTrue(rows[1].detail.contains("Configuration digest mismatch"))
        let job = sample.jobs[0]
        XCTAssertTrue(job.registeredChecks.contains("script matched"))
        let pin = Investigation(job: job, observed: sample.observed)
        let run = try XCTUnwrap(pin.evidence(.run))
        XCTAssertTrue(run.contains("Exit status 70") && run.contains("not verified"))
        XCTAssertFalse(run.contains("secret") || run.contains("mirror"))
        XCTAssertFalse(try XCTUnwrap(pin.evidence(.schedule)).contains("Exit status"))
        let other = Investigation(job: sample.jobs[1], observed: sample.observed)
        XCTAssertNil(other.evidence(.run))
        XCTAssertTrue(try XCTUnwrap(other.evidence(.schedule)).contains("Configuration digest mismatch"))
        let unknown = failed.replacingOccurrences(of: ",\"exitCode\":70", with: "")
        XCTAssertEqual(try snapshot([unknown]).jobs.first?.failureDiagnostic?.title, "Cause unknown")
    }

    func testRejectContradictoryDiagnostics() throws {
        let attempt = #"{"slot":1,"started":2,"finished":3,"status":"failed","reason":"timeout"}"#
        let failed = row.replacingOccurrences(of: #""history":"unknown""#, with: #""history":"recorded","latest":\#(attempt)"#)
        XCTAssertEqual(try snapshot([failed]).jobs.first?.failureDiagnostic?.title, "Script timed out")
        for bad in ["cursor", "private", #"timeout","exitCode":1,"x":""#] {
            XCTAssertThrowsError(try snapshot([failed.replacingOccurrences(of: "timeout", with: bad)]))
        }
        for code in [0, 256, -1] {
            XCTAssertThrowsError(try snapshot([failed.replacingOccurrences(of: #""reason":"timeout""#, with: "\"exitCode\":\(code)")]))
        }
        XCTAssertThrowsError(try snapshot([failed.replacingOccurrences(of: "failed", with: "succeeded")]))
        XCTAssertThrowsError(try snapshot([failed.replacingOccurrences(of: "script", with: "scheduler")]))
        XCTAssertThrowsError(try snapshot([row.replacingOccurrences(of: #""matched""#, with: #""matched","mismatch":"script""#)]))
        let previous = #""previous":[\#(attempt)],"latest""#
        XCTAssertThrowsError(try snapshot([failed.replacingOccurrences(of: #""latest""#, with: previous)
            .replacingOccurrences(of: #""latest":{"slot":1"#, with: #""latest":{"slot":2"#)]))
    }

    func testScheduleScopeAlwaysStatesVerificationLimits() throws {
        for kind in ["script", "scheduler", "local-timer"] {
            for state in ["matched", "drift", "unknown"] {
                let item = row.replacingOccurrences(of: "script", with: kind).replacingOccurrences(of: "matched", with: state)
                let sample = try snapshot([item])
                let job = try XCTUnwrap(sample.jobs.first)
                let evidence = try XCTUnwrap(Investigation(job: job, observed: sample.observed).evidence(.schedule))
                XCTAssertTrue(evidence.contains(job.registeredChecks))
                XCTAssertTrue(evidence.contains(kind == "scheduler" ? "skills, helpers and other inputs not checked" : "external inputs not inspected"))
                if state != "matched" {
                    var list = ScheduleList()
                    list.replace(sample)
                    let issue = try XCTUnwrap(ScheduleOverview(list: list).attention.first)
                    XCTAssertTrue(issue.detail.contains(state == "unknown" ? "Registration not verified" : "Registration verification failed"))
                }
            }
        }
    }

    func testAskSharesFirstFailureLimitForEveryDrift() throws {
        let warning = "Only the first failed check is reported. Later registration checks may not have run. History withheld."
        for (kind, pins) in [("script", ["plist", "config", "script"]),
                             ("scheduler", ["plist", "config"]), ("local-timer", ["plist"])] {
            let base = row.replacingOccurrences(of: "script", with: kind)
            for pin in pins + [""] {
                let mismatch = pin.isEmpty ? "" : #","mismatch":"\#(pin)""#
                let item = base.replacingOccurrences(of: #""matched""#, with: #""drift"\#(mismatch)"#)
                let sample = try snapshot([item])
                let job = try XCTUnwrap(sample.jobs.first)
                let ask = Investigation(job: job, observed: sample.observed)
                let evidence = try XCTUnwrap(ask.evidence(.schedule))
                XCTAssertTrue(evidence.contains(job.registeredChecks))
                XCTAssertTrue(evidence.contains(warning))
                XCTAssertTrue(evidence.contains(job.verificationLimits))
                XCTAssertTrue(evidence.contains(job.uncheckedInputs))
                XCTAssertNil(ask.evidence(.run))
            }
            for state in ["matched", "unknown"] {
                let sample = try snapshot([base.replacingOccurrences(of: "matched", with: state)])
                let ask = Investigation(job: try XCTUnwrap(sample.jobs.first), observed: sample.observed)
                XCTAssertFalse(try XCTUnwrap(ask.evidence(.schedule)).contains(warning))
            }
        }
    }

    func testDiagnosticTitlesDoNotMergeFailureAndCurrentChecks() throws {
        for (pin, name) in [("plist", "LaunchAgent"), ("script", "Script"), ("config", "Configuration")] {
            let item = row.replacingOccurrences(of: #""matched""#, with: #""drift","mismatch":"\#(pin)""#)
            XCTAssertEqual(try snapshot([item]).jobs.first?.registeredChecks, "\(name) digest mismatch")
        }
        let cases = ["late": "Grace window ended before launch", "scriptPin": "Script digest mismatch",
                     "promptPin": "Prompt digest mismatch", "helperPin": "Evidence helper digest mismatch",
                     "invalidInput": "Invalid input", "missingSource": "Missing read source", "cursor": "Review checkpoint rejected"]
        for (reason, title) in cases {
            let kind = ["late", "scriptPin"].contains(reason) ? "script" : "scheduler"
            let latest = #""history":"recorded","latest":{"slot":1,"started":2,"finished":3,"status":"failed","reason":"\#(reason)"}"#
            let item = row.replacingOccurrences(of: "script", with: kind).replacingOccurrences(of: #""history":"unknown""#, with: latest)
            let job = try XCTUnwrap(snapshot([item]).jobs.first)
            XCTAssertEqual(job.failureDiagnostic?.title, title)
            XCTAssertTrue(job.registeredChecks.contains("matched"))
            let run = try XCTUnwrap(Investigation(job: job, observed: 3).evidence(.run))
            XCTAssertTrue(run.contains(title) && run.contains(job.uncheckedInputs))
        }
    }

    func testSyntheticTransferFromPython() throws {
        guard let fixture = ProcessInfo.processInfo.environment["SCHEDULE_TEST_FIXTURE"] else {
            throw XCTSkip("Opt in with the fictional Python transfer fixture in FW-016.")
        }
        let snapshot = try ScheduleSnapshot.read(Data(fixture.utf8), now: now)
        XCTAssertEqual(snapshot.jobs.map(\.timer), [.paused, .enabled, .conflicting, .unknown, .paused, .paused, .paused, .paused, .draft])
        XCTAssertEqual(snapshot.jobs[7].pinIssue, "Configuration digest mismatch")
        XCTAssertEqual(snapshot.jobs[5].failureDiagnostic?.title, "Exit status 79")
        XCTAssertEqual(snapshot.jobs[6].failureDiagnostic?.title, "Missing read source")
        XCTAssertFalse(fixture.contains("secret"))
        XCTAssertEqual(snapshot.jobs.first?.latest?.status, .uncertain)
        XCTAssertEqual(snapshot.jobs.last?.timerTitle, "Draft")
        XCTAssertFalse(snapshot.jobs.contains { $0.timer == .enabled && $0.latest != nil })
    }

    func testPackagedReaderSelectionDoesNotDependOnResourceAvailability() {
        XCTAssertTrue(ScheduleCapture.usesPackagedReader("com.jaredchu.FreehandWorkspace"))
        XCTAssertTrue(ScheduleCapture.usesPackagedReader("com.jaredchu.FreehandWorkspace.SchedulerPreview"))
        XCTAssertFalse(ScheduleCapture.usesPackagedReader("com.jaredchu.FreehandWorkspace.Tests"))
        XCTAssertFalse(ScheduleCapture.usesPackagedReader(nil))
    }

    func testStagedLocalAppUsesOnlyTheBundledEngine() throws {
        guard let path = ProcessInfo.processInfo.environment["WORKSPACE_TEST_APP"] else {
            throw XCTSkip("Set WORKSPACE_TEST_APP to a trusted staged Workspace app")
        }
        try checkPackagedReader(path, identifier: ScheduleCapture.workspaceID)
    }

    func testStagedPreviewReaderUsesOnlyTheBundledEngine() throws {
        guard let path = ProcessInfo.processInfo.environment["WORKSPACE_TEST_PREVIEW"] else {
            throw XCTSkip("Set WORKSPACE_TEST_PREVIEW to a trusted staged preview app")
        }
        try checkPackagedReader(path, identifier: ScheduleCapture.previewID)
    }

    private func checkPackagedReader(_ path: String, identifier: String) throws {
        let app = try XCTUnwrap(Bundle(path: path))
        XCTAssertEqual(app.bundleIdentifier, identifier)
        let resources = try XCTUnwrap(app.resourceURL)
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let config = home.appendingPathComponent(".config/freehand-scheduler")
        try fm.createDirectory(at: config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: home) }
        let registry = config.appendingPathComponent("registry.toml")
        let draft = """
            [[timers]]
            id = "preview-only"
            kind = "draft"
            timezone = "Etc/UTC"
            weekdays = ["mon"]
            at = "09:00"
            """
        try Data(draft.utf8).write(to: registry)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: registry.path)
        for watch in [false, true] {
            let data = try ScheduleCapture.capture(home: home.path, bundle: app, watch: watch)
            let jobs = try ScheduleSnapshot.read(data, now: Date()).jobs
            XCTAssertEqual(jobs.map(\.id), ["preview-only"])
            XCTAssertEqual(jobs.first?.timer, .draft)
        }
        let bridge = "FreehandWorkspace_ScheduleBridge.bundle"
        let broken = home.appendingPathComponent("Broken.app")
        let contents = broken.appendingPathComponent("Contents")
        let root = contents.appendingPathComponent("Resources")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.copyItem(at: app.bundleURL.appendingPathComponent("Contents/Info.plist"),
                        to: contents.appendingPathComponent("Info.plist"))
        try fm.copyItem(at: resources.appendingPathComponent(bridge), to: root.appendingPathComponent(bridge))
        let missingEngine = try XCTUnwrap(Bundle(url: broken))
        XCTAssertEqual(missingEngine.bundleIdentifier, identifier)
        XCTAssertThrowsError(try ScheduleCapture.capture(home: home.path, bundle: missingEngine, watch: true)) {
            XCTAssertEqual($0 as? ScheduleCapture.Failure, .missingResource)
        }
    }

    func testBothResourceLayoutsRequireTheReviewedExporter() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Tools/schedule_snapshot.py")
        let expected = try String(contentsOf: source, encoding: .utf8)
        XCTAssertThrowsError(try ScheduleCapture.exporter(roots: [root]))
        for layout in ["Contents/Resources/schedule_snapshot.py", "schedule_snapshot.py"] {
            let file = root.appendingPathComponent("FreehandWorkspace_ScheduleBridge.bundle").appendingPathComponent(layout)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: file)
            XCTAssertEqual(try ScheduleCapture.exporter(roots: [root]), expected)
            try (expected + "# changed").write(to: file, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try ScheduleCapture.exporter(roots: [root]))
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: source)
            XCTAssertThrowsError(try ScheduleCapture.exporter(roots: [root]))
        }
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
