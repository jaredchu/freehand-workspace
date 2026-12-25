import Foundation
import SQLite3
import SwiftUI
import XCTest
@testable import FreehandCore
@testable import FreehandWorkspace

private func sid(_ n: Int) -> String { String(format: "20261218-0900%02d-abcdef", n) }
private let t0 = "2026-12-18T09:00:00.000000+00:00"
private let t1 = "2026-12-18T09:01:30.250000+00:00"
private let before = "2026-12-18T08:59:00.000000+00:00"

private struct LedgerRow {
    var session: String?
    var slot: String
    var status = "succeeded"
    var trigger = "scheduled"
    var job = "daily"
    var started = t0
    var finished: String? = t1
}

/// Disposable FREEHAND_HOME, launch agents folder, job folder and Scheduler ledger, all synthetic. Never the user's
/// LaunchAgents, Scheduler state or sessions.
private final class SchedulerBox {
    let root: URL
    let home: FreehandHome
    let agents: String
    let jobs: String
    var config: String { jobs + "/scheduler.toml" }
    var ledgerFolder: String { jobs + "/.freehand-scheduler" }
    var ledger: String { ledgerFolder + "/runs.sqlite3" }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("freehand-scheduler-status-tests-\(UUID().uuidString)")
        home = FreehandHome(path: root.appendingPathComponent("Home").path)
        agents = root.appendingPathComponent("LaunchAgents").path
        jobs = root.appendingPathComponent("Jobs").path
        for folder in [home.sessionsPath, agents, jobs] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try writeConfig("[jobs.daily]\nprompt = \"synthetic\"\n# state_directory = \"/elsewhere\"\n")
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func writeConfig(_ text: String, to path: String? = nil) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path ?? config))
    }

    func session(_ id: String) throws {
        try FileManager.default.createDirectory(atPath: home.sessionDirectory(id), withIntermediateDirectories: true)
    }

    func plist(home declared: String? = nil, config: String? = nil, label: String? = nil, suffix: String = "test",
               arguments: [String]? = nil) -> [String: Any] {
        ["Label": label ?? "io.freehand-scheduler.\(suffix)",
         "EnvironmentVariables": ["FREEHAND_HOME": declared ?? home.path],
         "ProgramArguments": arguments ?? ["/usr/bin/python3", "-B", "-m", "freehand_scheduler", "--config",
                                           config ?? self.config, "launchd-tick"]]
    }

    func agent(_ fields: [String: Any], name: String = "io.freehand-scheduler.test.plist") throws {
        try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: agents + "/" + name))
    }

    func clearAgents() throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: agents) {
            try FileManager.default.removeItem(atPath: agents + "/" + name)
        }
    }

    func exec(_ sql: String, at path: String? = nil) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(path ?? ledger, &db) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "sqlite", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }

    func createLedger(_ rows: [LedgerRow], at path: String? = nil) throws {
        try FileManager.default.createDirectory(atPath: ((path ?? ledger) as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try exec("""
            CREATE TABLE runs (job_id TEXT NOT NULL, slot TEXT NOT NULL, "trigger" TEXT NOT NULL, started_at TEXT NOT NULL,
            finished_at TEXT, status TEXT NOT NULL, session_id TEXT, tool_calls INTEGER NOT NULL DEFAULT 0, report TEXT,
            error TEXT, PRIMARY KEY (job_id, slot, "trigger"));
            """, at: path)
        try insert(rows, at: path)
    }

    func insert(_ rows: [LedgerRow], at path: String? = nil) throws {
        func value(_ text: String?) -> String { text.map { "'\($0)'" } ?? "NULL" }
        for row in rows {
            try exec("""
                INSERT INTO runs VALUES (\(value(row.job)), \(value(row.slot)), \(value(row.trigger)), \(value(row.started)),
                \(value(row.finished)), \(value(row.status)), \(value(row.session)), 3, 'synthetic report', 'synthetic error');
                """, at: path)
        }
    }

    func read() -> SchedulerSnapshot { SchedulerStatus.read(home: home, launchAgents: agents) }
}

final class SchedulerStatusTests: XCTestCase {
    private var box: SchedulerBox!

    override func setUpWithError() throws { box = try SchedulerBox() }
    override func tearDown() { box.remove() }

    // MARK: Mapping

    func testMapsEachScheduledOutcomeByExactSessionIDWithoutWritingTheLedger() throws {
        try box.createLedger([
            LedgerRow(session: sid(1), slot: "a", status: "running", finished: nil),
            LedgerRow(session: sid(2), slot: "b", status: "succeeded"),
            LedgerRow(session: sid(3), slot: "c", status: "failed"),
            LedgerRow(session: sid(4), slot: "d", status: "interrupted"),
            LedgerRow(session: sid(5), slot: "e", status: "interrupted", finished: nil)
        ])
        try box.agent(box.plist())
        try box.session(sid(2))
        let snapshot = box.read()
        XCTAssertEqual(snapshot.runs.mapValues(\.outcome), [sid(1): .running, sid(2): .completed, sid(3): .failed,
                                                            sid(4): .interrupted, sid(5): .interrupted])
        XCTAssertEqual(snapshot.onDisk, [sid(2)])
        let done = try XCTUnwrap(snapshot.runs[sid(2)])
        XCTAssertEqual(done.jobID, "daily")
        XCTAssertEqual(try XCTUnwrap(done.duration), 90.25, accuracy: 0.001)
        XCTAssertNil(snapshot.runs[sid(1)]?.finished)
        XCTAssertNil(snapshot.runs[sid(5)]?.duration)
        // Read-only: no journal, WAL or shared-memory file was created next to the ledger.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: box.ledgerFolder), ["runs.sqlite3"])
    }

    @MainActor func testCompletedResultIsUnreadUntilViewedPerRunAndProfile() throws {
        let suite = "Workspace.ScheduledReads.Tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_800_000_000.123456)
        let run = ScheduledRun(jobID: "daily", outcome: .completed, started: start, finished: start.addingTimeInterval(1))
        var reads = ScheduledReads(home: box.home, defaults: defaults)
        XCTAssertTrue(reads.isUnread(run, sessionID: sid(1)))
        XCTAssertEqual(LocalWorkspace.color(.completed, unread: true), TerminalStatus.unread.color)
        XCTAssertEqual(LocalWorkspace.color(.completed, unread: false), Color.secondary)
        for outcome in [ScheduledRun.Outcome.running, .failed, .interrupted] {
            let other = ScheduledRun(jobID: run.jobID, outcome: outcome, started: start, finished: nil)
            XCTAssertEqual(reads.isUnread(other, sessionID: sid(1)), outcome != .running)
            reads.acknowledge(other, sessionID: sid(1))
            XCTAssertFalse(reads.isUnread(other, sessionID: sid(1)))
            XCTAssertTrue(reads.isUnread(run, sessionID: sid(1)))
        }
        reads.acknowledge(run, sessionID: sid(1))
        XCTAssertFalse(reads.isUnread(run, sessionID: sid(1)))
        let reopened = ScheduledReads(home: box.home, defaults: defaults)
        XCTAssertFalse(reopened.isUnread(run, sessionID: sid(1)))
        XCTAssertTrue(reopened.isUnread(run, sessionID: sid(2)))
        let later = ScheduledRun(jobID: run.jobID, outcome: .completed, started: start.addingTimeInterval(1),
                                 finished: start.addingTimeInterval(2))
        XCTAssertTrue(reopened.isUnread(later, sessionID: sid(1)))
        let otherHome = FreehandHome(path: box.home.path + "-other")
        XCTAssertTrue(ScheduledReads(home: otherHome, defaults: defaults).isUnread(run, sessionID: sid(1)))
    }

    @MainActor func testScheduledOnlyActivityAndBulkReviewRevalidateExactVisibleRuns() throws {
        let suite = "Workspace.ScheduledReads.Tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var reads = ScheduledReads(home: box.home, defaults: defaults)
        let sessions = (1...8).map { n in
            LocalSession(id: sid(n), cwd: "/private/project\(n)", project: nil, title: "Report", interactive: false,
                         lastActivity: nil, directory: box.home.sessionDirectory(sid(n)))
        }
        let outcomes: [ScheduledRun.Outcome] = [.running, .failed, .interrupted, .completed, .completed, .failed, .failed, .completed]
        var runs = [String: ScheduledRun]()
        for (i, outcome) in outcomes.enumerated() {
            runs[sid(i + 1)] = ScheduledRun(jobID: "task", outcome: outcome, started: Date(timeIntervalSince1970: Double(i)), finished: nil)
        }
        func items() -> [ScheduledActivity] {
            ScheduledActivity.items(visible: Array(sessions.dropLast()), runs: runs, reads: reads) { $0.id == sid(7) }
        }
        let blank = LocalSession(id: sid(1), cwd: "/private/secret/ \n", project: nil, title: "Two\nlines",
                                 interactive: false, lastActivity: nil, directory: box.home.sessionDirectory(sid(1)))
        let row = try XCTUnwrap(ScheduledActivity.items(visible: [blank], runs: runs, reads: reads) { _ in false }.first)
        XCTAssertEqual(row.project, "Project")
        XCTAssertEqual(row.title, "Two lines")
        let controller = ResumeController()
        controller.scheduledActivity = items()
        XCTAssertEqual(controller.scheduledActivity.map(\.project), (1...6).map { "project\($0)" })
        XCTAssertEqual(controller.activityRows.map(\.category), [.attention, .attention, .attention, .unread, .unread, .working])
        XCTAssertEqual(controller.activitySummary.label, "1 running · 2 unread · 3 to review")
        XCTAssertFalse(controller.activitySummary.isEmpty)
        XCTAssertTrue(controller.unreadIDs.isEmpty)
        XCTAssertEqual(controller.firstUnreadActivity?.id, .scheduled(controller.scheduledActivity[3].id))
        let choices = Set(controller.scheduledActivity.map(\.id))
        // A replacement and a newly hidden session between showing and confirming the action.
        runs[sid(5)] = ScheduledRun(jobID: "replacement", outcome: .completed, started: Date(), finished: nil)
        let current = items().filter { $0.id.ref.id != sid(6) }
        let results = ScheduledActivity.results(choices, current: current)
        XCTAssertEqual(Set(results.keys), Set([sid(2), sid(3), sid(4)]))
        reads.acknowledge(results)
        reads = ScheduledReads(home: box.home, defaults: defaults)
        XCTAssertEqual(items().map(\.id.ref.id), [sid(1), sid(6), sid(5)])
        XCTAssertTrue(reads.isUnread(try XCTUnwrap(runs[sid(7)]), sessionID: sid(7)))
        XCTAssertTrue(reads.isUnread(try XCTUnwrap(runs[sid(8)]), sessionID: sid(8)))
        controller.scheduledActivity = []
        XCTAssertTrue(controller.activitySummary.isEmpty)
        XCTAssertNil(controller.firstUnreadActivity)
    }

    @MainActor func testOnlyCurrentLatestHistoryCanAcknowledgeCompletion() async throws {
        let directory = box.home.sessionDirectory(sid(1))
        let log = URL(fileURLWithPath: directory).appendingPathComponent("log")
        try FileManager.default.createDirectory(at: log, withIntermediateDirectories: true)
        let journal = log.appendingPathComponent("journal.jsonl")
        let line = #"{"kind":"assistant","text":"answer"}"# + "\n"
        try Data(String(repeating: line, count: 40).utf8).write(to: journal)
        let session = LocalSession(id: sid(1), cwd: box.jobs, project: box.jobs, title: nil, interactive: nil,
                                   lastActivity: nil, directory: directory)
        let model = PreviewModel(session: session, home: box.home)
        model.load()
        XCTAssertNil(model.latestSnapshot)
        for _ in 0..<200 where model.latestSnapshot == nil { try await Task.sleep(for: .milliseconds(10)) }
        let snapshot = try XCTUnwrap(model.latestSnapshot)
        XCTAssertTrue(JournalReader.isCurrent(snapshot, sessionDirectory: directory))
        model.show(page: 1)
        XCTAssertNil(model.latestSnapshot)
        for _ in 0..<200 where model.messages.first?.id != 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.messages.first?.id, 0)
        model.show(page: 0)
        XCTAssertNil(model.latestSnapshot, "older messages still on screen while loading the latest page")
        for _ in 0..<200 where model.latestSnapshot == nil { try await Task.sleep(for: .milliseconds(10)) }
        try Data(String(repeating: line, count: 41).utf8).write(to: journal)
        XCTAssertFalse(JournalReader.isCurrent(try XCTUnwrap(model.latestSnapshot), sessionDirectory: directory))
        model.cancel()
    }

    func testExcludesManualDuplicateMalformedAndUnknownRows() throws {
        try box.createLedger([
            LedgerRow(session: sid(1), slot: "ok", status: "running", finished: nil),
            LedgerRow(session: sid(2), slot: "manual", trigger: "manual"),
            LedgerRow(session: sid(3), slot: "dup-s"),
            LedgerRow(session: sid(3), slot: "dup-s", trigger: "manual"),
            LedgerRow(session: sid(4), slot: "twice-1"),
            LedgerRow(session: sid(4), slot: "twice-2"),
            LedgerRow(session: sid(5), slot: "unknown", status: "cancelled"),
            LedgerRow(session: sid(6), slot: "no-finish", status: "succeeded", finished: nil),
            LedgerRow(session: sid(7), slot: "running-finished", status: "running"),
            LedgerRow(session: sid(8), slot: "zulu", started: "2026-12-18T09:00:00Z"),
            LedgerRow(session: sid(9), slot: "bad-job", job: "Bad_Job"),
            LedgerRow(session: sid(10), slot: "backwards", finished: before),
            LedgerRow(session: sid(11).uppercased(), slot: "upper"),
            LedgerRow(session: "not-a-session", slot: "invalid"),
            LedgerRow(session: nil, slot: "none")
        ])
        try box.agent(box.plist())
        XCTAssertEqual(Set(box.read().runs.keys), [sid(1)])
    }

    func testRunsTransitionAndMissingRecordsLeaveNoStaleStatus() throws {
        try box.createLedger([LedgerRow(session: sid(1), slot: "a", status: "running", finished: nil)])
        try box.agent(box.plist())
        XCTAssertEqual(box.read().runs[sid(1)]?.outcome, .running)
        try box.exec("UPDATE runs SET status = 'failed', finished_at = '\(t1)' WHERE slot = 'a'")
        XCTAssertEqual(box.read().runs[sid(1)]?.outcome, .failed)
        try box.exec("DELETE FROM runs")
        XCTAssertEqual(box.read(), SchedulerSnapshot())
        try FileManager.default.removeItem(atPath: box.ledger)
        XCTAssertEqual(box.read(), SchedulerSnapshot())
    }

    // MARK: Agents, profile and paths

    func testSymlinkedHomeAndAncestorMatchAndOneLedgerIsReadOnce() throws {
        try box.createLedger([LedgerRow(session: sid(1), slot: "a")])
        let homeLink = box.root.appendingPathComponent("HomeLink").path
        let jobsLink = box.root.appendingPathComponent("JobsLink").path
        try FileManager.default.createSymbolicLink(atPath: homeLink, withDestinationPath: box.home.path)
        try FileManager.default.createSymbolicLink(atPath: jobsLink, withDestinationPath: box.jobs)
        try box.agent(box.plist(home: homeLink, config: jobsLink + "/scheduler.toml", suffix: "linked"),
                      name: "io.freehand-scheduler.linked.plist")
        try box.agent(box.plist())
        // Both agents name the same ledger: read once, so its rows are not mistaken for duplicates.
        XCTAssertEqual(box.read().runs[sid(1)]?.outcome, .completed)
    }

    func testRefusesOtherProfilesAgentsArgumentsLayoutsAndSymlinkedLeaves() throws {
        try box.createLedger([LedgerRow(session: sid(1), slot: "a")])
        try box.agent(box.plist())
        XCTAssertEqual(box.read().runs.count, 1, "baseline")

        var refused: [(String, [String: Any], String)] = [
            ("other home", box.plist(home: "/nonexistent/other-home"), "io.freehand-scheduler.test.plist"),
            ("relative home", box.plist(home: "Home"), "io.freehand-scheduler.test.plist"),
            ("label mismatch", box.plist(label: "io.freehand-scheduler.other"), "io.freehand-scheduler.test.plist"),
            ("relative config", box.plist(config: "Jobs/scheduler.toml"), "io.freehand-scheduler.test.plist"),
            ("parent component", box.plist(config: box.jobs + "/../Jobs/scheduler.toml"), "io.freehand-scheduler.test.plist"),
            ("bad suffix", box.plist(suffix: "Bad"), "io.freehand-scheduler.Bad.plist"),
            ("other agent", box.plist(label: "com.example.agent"), "com.example.agent.plist")
        ]
        let arguments = ["/usr/bin/python3", "-B", "-m", "freehand_scheduler", "--config", box.config, "launchd-tick"]
        var otherCommand = arguments
        otherCommand[6] = "run"
        var noBytecodeFlag = arguments
        noBytecodeFlag.remove(at: 1)
        refused.append(("other command", box.plist(arguments: otherCommand), "io.freehand-scheduler.test.plist"))
        refused.append(("missing -B", box.plist(arguments: noBytecodeFlag), "io.freehand-scheduler.test.plist"))
        refused.append(("extra argument", box.plist(arguments: arguments + ["--verbose"]), "io.freehand-scheduler.test.plist"))
        for (reason, fields, name) in refused {
            try box.clearAgents()
            try box.agent(fields, name: name)
            XCTAssertEqual(box.read(), SchedulerSnapshot(), reason)
        }

        // A symlinked agent file.
        try box.clearAgents()
        let outside = box.root.appendingPathComponent("outside.plist").path
        try PropertyListSerialization.data(fromPropertyList: box.plist(), format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: outside))
        try FileManager.default.createSymbolicLink(atPath: box.agents + "/io.freehand-scheduler.test.plist",
                                                   withDestinationPath: outside)
        XCTAssertEqual(box.read(), SchedulerSnapshot(), "symlinked agent")

        // A declared state_directory: the default ledger may be stale.
        try box.clearAgents()
        try box.agent(box.plist())
        try box.writeConfig("[scheduler]\n  state_directory = \"/elsewhere\"\n")
        XCTAssertEqual(box.read(), SchedulerSnapshot(), "custom state directory")

        // A symlinked config.
        let realConfig = box.jobs + "/real.toml"
        try box.writeConfig("[jobs.daily]\n", to: realConfig)
        try FileManager.default.removeItem(atPath: box.config)
        try FileManager.default.createSymbolicLink(atPath: box.config, withDestinationPath: realConfig)
        XCTAssertEqual(box.read(), SchedulerSnapshot(), "symlinked config")
        try FileManager.default.removeItem(atPath: box.config)
        try box.writeConfig("[jobs.daily]\n")
        XCTAssertEqual(box.read().runs.count, 1, "restored")

        // A symlinked ledger.
        let elsewhere = box.root.appendingPathComponent("elsewhere.sqlite3").path
        try FileManager.default.moveItem(atPath: box.ledger, toPath: elsewhere)
        try FileManager.default.createSymbolicLink(atPath: box.ledger, withDestinationPath: elsewhere)
        XCTAssertEqual(box.read(), SchedulerSnapshot(), "symlinked ledger")
    }

    func testWALDatabaseDoesNotCreateSidecarsAndOversizedHistoryIsNotTruncated() throws {
        try box.createLedger([LedgerRow(session: sid(1), slot: "a")])
        try box.agent(box.plist())
        try box.exec("PRAGMA journal_mode=WAL")
        XCTAssertEqual(box.read(), SchedulerSnapshot())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: box.ledgerFolder), ["runs.sqlite3"])
        try box.exec("PRAGMA journal_mode=DELETE")
        XCTAssertEqual(box.read().runs.count, 1)
        try box.exec("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < \(SchedulerStatus.rowLimit))
            INSERT INTO runs(job_id,slot,"trigger",started_at,status,session_id)
            SELECT 'daily', i, 'manual', '\(before)', 'running', CASE WHEN i = \(SchedulerStatus.rowLimit)
            THEN '\(sid(1))' ELSE 'not-a-session' END FROM n;
            """)
        XCTAssertEqual(box.read(), SchedulerSnapshot(), "a duplicate beyond the row limit must not be missed")
    }

    func testMalformedLedgerAndPlistFailQuietly() throws {
        try FileManager.default.createDirectory(atPath: box.ledgerFolder, withIntermediateDirectories: true)
        try Data("not a database".utf8).write(to: URL(fileURLWithPath: box.ledger))
        try box.agent(box.plist())
        XCTAssertEqual(box.read(), SchedulerSnapshot())
        try FileManager.default.removeItem(atPath: box.ledger)
        try box.exec("CREATE TABLE other (x TEXT)")
        XCTAssertEqual(box.read(), SchedulerSnapshot(), "no runs table")
        try FileManager.default.removeItem(atPath: box.ledger)
        try box.createLedger([LedgerRow(session: sid(1), slot: "a")])
        XCTAssertEqual(box.read().runs.count, 1, "valid ledger")
        try Data("garbage".utf8).write(to: URL(fileURLWithPath: box.agents + "/io.freehand-scheduler.test.plist"))
        XCTAssertEqual(box.read(), SchedulerSnapshot(), "malformed plist")
    }

    func testTimestampsAndSlugsAreExact() throws {
        let base = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-18T09:00:00Z"))
        XCTAssertEqual(SchedulerStatus.parseTimestamp("2026-12-18T09:00:00.500000+00:00"), base.addingTimeInterval(0.5))
        for bad in ["2026-12-18T09:00:00Z", "2026-12-18T09:00:00.500+00:00", "2026-12-18T09:00:00.000000+01:00",
                    "2026-02-30T09:00:00.000000+00:00", "2026-12-18 09:00:00.000000+00:00", ""] {
            XCTAssertNil(SchedulerStatus.parseTimestamp(bad), bad)
        }
        XCTAssertEqual(SchedulerStatus.agentLabel("io.freehand-scheduler.a-1.plist"), "io.freehand-scheduler.a-1")
        for bad in ["io.freehand-scheduler.-a.plist", "io.freehand-scheduler..plist", "io.freehand-scheduler.A.plist",
                    "io.freehand-scheduler.a.b.plist", "io.freehand-scheduler." + String(repeating: "a", count: 65) + ".plist"] {
            XCTAssertNil(SchedulerStatus.agentLabel(bad), bad)
        }
    }

    // MARK: Presentation

    func testEachOutcomeHasADistinctSymbolAndDetails() {
        let outcomes: [ScheduledRun.Outcome] = [.running, .completed, .failed, .interrupted]
        XCTAssertEqual(Set(outcomes.map(\.symbol)).count, 4)
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let done = ScheduledRun(jobID: "daily", outcome: .completed, started: started, finished: started.addingTimeInterval(90))
        XCTAssertEqual(done.details.count, 5)
        XCTAssertTrue(done.details[0].hasPrefix("Scheduled run completed"))
        XCTAssertEqual(done.details[1], "Job daily")
        XCTAssertTrue(done.details[3].hasPrefix("Finished "))
        XCTAssertTrue(done.details[4].hasPrefix("Duration "))
        XCTAssertTrue(done.spoken.hasPrefix("scheduled run completed, job daily, started "))
        let running = ScheduledRun(jobID: "daily", outcome: .running, started: started, finished: nil)
        XCTAssertEqual(running.details.count, 3)
        XCTAssertTrue(running.details[0].contains("not checked live"))
        XCTAssertFalse(running.spoken.contains("took"))
    }

    // MARK: Refresh

    func testRefreshPolicyAsksOncePerChangeAndBoundsUnlistedRetries() {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        func run(_ outcome: ScheduledRun.Outcome) -> ScheduledRun {
            ScheduledRun(jobID: "daily", outcome: outcome, started: started, finished: outcome == .running ? nil : started)
        }
        var policy = SchedulerRefreshPolicy()
        let (a, b) = (sid(1), sid(2))
        XCTAssertFalse(policy.shouldRefresh(SchedulerSnapshot(runs: [a: run(.running)], onDisk: [a]), listed: [a]))
        XCTAssertFalse(policy.shouldRefresh(SchedulerSnapshot(runs: [a: run(.running)], onDisk: [a]), listed: [a]))
        XCTAssertTrue(policy.shouldRefresh(SchedulerSnapshot(runs: [a: run(.completed)], onDisk: [a]), listed: [a]), "ended")
        XCTAssertFalse(policy.shouldRefresh(SchedulerSnapshot(runs: [a: run(.completed)], onDisk: [a]), listed: [a]))
        // Recorded but not on disk yet: nothing to list.
        XCTAssertFalse(policy.shouldRefresh(SchedulerSnapshot(runs: [a: run(.completed), b: run(.running)], onDisk: [a]),
                                            listed: [a]))
        let appeared = SchedulerSnapshot(runs: [a: run(.completed), b: run(.running)], onDisk: [a, b])
        for attempt in 1...SchedulerRefreshPolicy.attemptsPerSession {
            XCTAssertTrue(policy.shouldRefresh(appeared, listed: [a]), "unlisted attempt \(attempt)")
        }
        XCTAssertFalse(policy.shouldRefresh(appeared, listed: [a]), "bounded")
        XCTAssertFalse(policy.shouldRefresh(appeared, listed: [a, b]))
        // An empty read asks nothing; a later read only asks for what changed.
        XCTAssertFalse(policy.shouldRefresh(SchedulerSnapshot(), listed: [a, b]))
        XCTAssertFalse(policy.shouldRefresh(appeared, listed: [a, b]))
        // Running, then a failed (empty) read, then ended: the listed row still reloads once.
        XCTAssertFalse(policy.shouldRefresh(SchedulerSnapshot(), listed: [a, b]))
        let ended = SchedulerSnapshot(runs: [a: run(.completed), b: run(.failed)], onDisk: [a, b])
        XCTAssertTrue(policy.shouldRefresh(ended, listed: [a, b]), "ended across a failed read")
        XCTAssertFalse(policy.shouldRefresh(ended, listed: [a, b]))
        // One ledger is temporarily absent, but another job is still listed.
        XCTAssertFalse(policy.shouldRefresh(appeared, listed: [a, b]))
        XCTAssertFalse(policy.shouldRefresh(SchedulerSnapshot(runs: [a: run(.completed)], onDisk: [a]), listed: [a, b]))
        XCTAssertTrue(policy.shouldRefresh(ended, listed: [a, b]))
        XCTAssertFalse(policy.shouldRefresh(ended, listed: [a, b]))
        // Running and not on disk yet, then ended: one reload too.
        XCTAssertFalse(policy.shouldRefresh(SchedulerSnapshot(runs: [a: run(.running)]), listed: []))
        XCTAssertTrue(policy.shouldRefresh(SchedulerSnapshot(runs: [a: run(.interrupted)]), listed: []))
    }

    func testRefreshPolicyWatchesRunsBeforeTheCatalogIsCommitted() {
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        func snapshot(_ outcome: ScheduledRun.Outcome) -> SchedulerSnapshot {
            SchedulerSnapshot(runs: [sid(1): ScheduledRun(jobID: "daily", outcome: outcome, started: started,
                                                           finished: outcome == .running ? nil : started)],
                              onDisk: [sid(1)])
        }
        // Startup or a running Refresh (nil): seen running, then ended before the next committed poll.
        var policy = SchedulerRefreshPolicy()
        XCTAssertFalse(policy.shouldRefresh(snapshot(.running), listed: nil))
        XCTAssertTrue(policy.shouldRefresh(snapshot(.failed), listed: [sid(1)]), "ended after loading")
        XCTAssertFalse(policy.shouldRefresh(snapshot(.failed), listed: [sid(1)]))
        policy = SchedulerRefreshPolicy()
        XCTAssertFalse(policy.shouldRefresh(snapshot(.running), listed: nil))
        XCTAssertTrue(policy.shouldRefresh(snapshot(.completed), listed: nil), "ended while refreshing")
        // Unlisted while loading spends no attempts.
        policy = SchedulerRefreshPolicy()
        for _ in 1...5 { XCTAssertFalse(policy.shouldRefresh(snapshot(.running), listed: nil)) }
        for attempt in 1...SchedulerRefreshPolicy.attemptsPerSession {
            XCTAssertTrue(policy.shouldRefresh(snapshot(.running), listed: []), "unlisted attempt \(attempt)")
        }
        XCTAssertFalse(policy.shouldRefresh(snapshot(.running), listed: []), "bounded")
    }

    @MainActor func testExternalChangeReloadsWithoutExplicitReviewAndCoalesces() async throws {
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        let calls = Counter()
        let stamp = Stamp(first)
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], storage: MemoryPinStorage())
        let home = box.home
        store.discoverSessions = { _ in
            calls.add()
            Thread.sleep(forTimeInterval: 0.2)
            var result = DiscoveryResult()
            result.sessions = [LocalSession(id: sid(1), cwd: "/tmp", project: nil, title: nil, interactive: false,
                                            lastActivity: stamp.value, directory: home.sessionDirectory(sid(1)))]
            return result
        }
        store.refresh(explicit: true)
        try await waitFor { store.commits == 1 && !store.refreshing }
        XCTAssertEqual(store.reviewedActivity[sid(1)], first)
        stamp.value = first.addingTimeInterval(60)
        store.externalChanged()
        store.externalChanged()  // while refreshing: queued once, never cancelling the running read
        store.externalChanged()
        try await waitFor { store.commits == 3 && !store.refreshing }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(calls.value, 3)
        XCTAssertEqual(store.commits, 3)
        XCTAssertEqual(store.sessions.first?.lastActivity, first.addingTimeInterval(60))
        // Not explicit: an open History keeps its page.
        XCTAssertEqual(store.reviewedActivity[sid(1)], first)
    }

    @MainActor private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class Stamp: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Date
    init(_ date: Date) { stored = date }
    var value: Date {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
