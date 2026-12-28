import AppKit
import UserNotifications
import XCTest
@testable import FreehandCore
@testable import FreehandWorkspace

/// Disposable FREEHAND_HOME, project folder and synthetic `freehand` script. Never the user's sessions or settings.
private final class TurnBox {
    static let ids = ["20261216-190000-aaaaaa", "20261216-190001-bbbbbb"]
    let root: URL
    let home: FreehandHome
    let project: String
    let executable: String

    init(script: String) throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("freehand-turn-tests-\(UUID().uuidString)")
        home = FreehandHome(path: root.appendingPathComponent("Freehand Home").path)
        project = root.appendingPathComponent("Project").path
        executable = root.appendingPathComponent("bin dir/freehand").path
        for folder in Self.ids.map(home.sessionDirectory) + [project, (executable as NSString).deletingLastPathComponent] {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        for id in Self.ids {
            try JSONSerialization.data(withJSONObject: ["id": id, "cwd": project, "title": "Synthetic \(id.suffix(6))"])
                .write(to: URL(fileURLWithPath: home.sessionDirectory(id) + "/session.json"))
        }
        try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: URL(fileURLWithPath: executable))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
    }

    func contents(_ name: String) -> String {
        (try? String(contentsOfFile: root.appendingPathComponent(name).path, encoding: .utf8)) ?? ""
    }

    @MainActor func start(_ id: String, in controller: ResumeController) throws {
        let session = try SessionDiscovery.load(home: home, id: id)
        let plan = ResumePlan(sessionID: id, cwd: project, executable: executable, freehandHome: home.path)
        controller.start(.init(session: session, home: home, destination: .embedded), plan, folder: .capture(project))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// Waits for input; exits on `quit`. Echoes other lines, which is output but never a turn.
private let waitingCLI = """
printf 'ready\\n' > "$OUT_DIR/$2.step"
while IFS= read -r line; do
  [ "$line" = quit ] && exit 0
  printf 'got %s\\n' "$line"
done
"""

/// Holds `.state/session.lock` open between `begin` and `end`, as Freehand does during a turn. Never locks it.
private let lockingCLI = """
lock="$FREEHAND_HOME/sessions/$2/.state/session.lock"
mkdir -p "$FREEHAND_HOME/sessions/$2/.state"
printf 'ready\\n' > "$OUT_DIR/$2.step"
while IFS= read -r line; do
  case "$line" in
    begin) exec 9>>"$lock"; printf 'held\\n' > "$OUT_DIR/$2.step" ;;
    end) exec 9>&-; printf 'released\\n' > "$OUT_DIR/$2.step" ;;
    quit) exit 0 ;;
  esac
done
"""

/// Stubbed samples per child process ID (default `released`), and how many were taken.
private final class Samples: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int32: TurnSample] = [:]
    private var counts: [Int32: Int] = [:]

    func set(_ pid: Int32, _ value: TurnSample) { lock.lock(); values[pid] = value; lock.unlock() }

    func take(_ request: TurnProbe.Request) -> TurnSample {
        lock.lock()
        defer { lock.unlock() }
        counts[request.pid, default: 0] += 1
        return values[request.pid] ?? .released
    }

    func count(_ pid: Int32) -> Int { lock.lock(); defer { lock.unlock() }; return counts[pid] ?? 0 }
}

final class TurnActivityTests: XCTestCase {
    @MainActor private func waitFor(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: Pure state

    func testFinishWhileHiddenIsUnreadUntilAcknowledged() {
        var turn = TurnActivity()
        XCTAssertTrue(turn.observe(.held, seen: false))
        XCTAssertTrue(turn.isRunning)
        XCTAssertFalse(turn.observe(.held, seen: false), "unchanged state is not republished")
        XCTAssertTrue(turn.observe(.released, seen: false))
        XCTAssertTrue(turn.isRunning, "one released sample is not yet a finished turn")
        XCTAssertFalse(turn.unread)
        XCTAssertTrue(turn.observe(.released, seen: false))
        XCTAssertFalse(turn.isRunning)
        XCTAssertTrue(turn.unread)
        XCTAssertFalse(turn.observe(.released, seen: false), "no second completion without another turn")
        XCTAssertTrue(turn.acknowledge())
        XCTAssertFalse(turn.unread)
        XCTAssertFalse(turn.acknowledge())

        // Another turn while unread keeps the mark; it shows as running meanwhile.
        turn.observe(.held, seen: false)
        turn.observe(.released, seen: false)
        turn.observe(.released, seen: false)
        turn.observe(.held, seen: false)
        XCTAssertTrue(turn.isRunning && turn.unread)
    }

    func testFinishSeenAtEitherSampleOrAcknowledgedWhileSettlingIsNotUnread() {
        for (first, second) in [(true, false), (false, true), (true, true)] {
            var turn = TurnActivity()
            turn.observe(.held, seen: false)
            turn.observe(.released, seen: first)
            turn.observe(.released, seen: second)
            XCTAssertEqual(turn, TurnActivity(), "seen \(first) \(second)")
        }
        var turn = TurnActivity()
        turn.observe(.held, seen: false)
        turn.observe(.released, seen: false)
        XCTAssertTrue(turn.acknowledge(), "shown while settling")
        turn.observe(.released, seen: false)
        XCTAssertFalse(turn.unread)
    }

    func testIdleUnknownAndHeldAgainNeverComplete() {
        var turn = TurnActivity()
        XCTAssertFalse(turn.observe(.released, seen: false), "no turn seen: nothing finishes")
        XCTAssertFalse(turn.observe(.unknown, seen: false))
        XCTAssertEqual(turn, TurnActivity())

        turn.observe(.held, seen: false)
        for _ in 0..<5 { XCTAssertFalse(turn.observe(.unknown, seen: false)) }
        XCTAssertTrue(turn.isRunning, "failure to sample is not a completion")
        turn.observe(.released, seen: false)
        turn.observe(.unknown, seen: false)
        turn.observe(.held, seen: false)
        XCTAssertEqual(turn.phase, .running, "held again before confirmation: still the same running state")
        turn.observe(.released, seen: false)
        turn.observe(.unknown, seen: false)
        turn.observe(.released, seen: false)
        XCTAssertTrue(turn.unread, "unknown between two released samples does not prevent the completion")
    }

    func testEndIsNeverACompletion() {
        var turn = TurnActivity()
        turn.observe(.held, seen: false)
        turn.observe(.released, seen: false)
        XCTAssertTrue(turn.end())
        XCTAssertEqual(turn, TurnActivity())
        turn.observe(.released, seen: false)
        XCTAssertFalse(turn.unread)

        turn.observe(.held, seen: false)
        turn.observe(.released, seen: false)
        turn.observe(.released, seen: false)
        XCTAssertTrue(turn.unread)
        XCTAssertTrue(turn.end(), "an ended tab shows ENDED, not unread")
        XCTAssertFalse(turn.unread || turn.isRunning)
    }

    func testStatusTextAndLockPathMatching() {
        XCTAssertEqual([TerminalStatus.live, .running, .unread, .stopping, .ended].map(\.label),
                       ["LIVE", "RUNNING", "UNREAD", "STOPPING…", "ENDED"])
        for status in [TerminalStatus.waiting, .question] {
            XCTAssertTrue(FocusMode.keeps(status))
            XCTAssertTrue(status.help.contains("F2"))
        }
        XCTAssertTrue(TerminalStatus.unread.help.hasPrefix("Turn finished · unread"))
        XCTAssertEqual(TerminalStatus.unread.spoken, "turn finished, unread")

        let roots = ["/h/sessions", "/private/h/sessions/"]
        let id = "20261216-190000-aaaaaa"
        XCTAssertTrue(TurnProbe.isSessionLock("/h/sessions/\(id)/.state/session.lock", roots: roots))
        XCTAssertTrue(TurnProbe.isSessionLock("/private/h/sessions/\(id)/.state/session.lock", roots: roots))
        for path in ["/h/sessions/\(id)/.state/session.lock.tmp", "/h/sessions/\(id)/session.lock",
                     "/h/sessions/../\(id)/.state/session.lock", "/h/sessionsX/\(id)/.state/session.lock",
                     "/h/sessions/20261216-190000-AAAAAA/.state/session.lock", "/h/sessions//\(id)/.state/session.lock",
                     "/h/sessions/\(id)/.state/session.lock/x", "/other/sessions/\(id)/.state/session.lock",
                     "/h/sessions/\(id)/.state/config.lock", ""] {
            XCTAssertFalse(TurnProbe.isSessionLock(path, roots: roots), path)
        }
        XCTAssertFalse(TurnProbe.isSessionLock("/h/sessions/\(id)/.state/session.lock", roots: []))
        XCTAssertEqual(TurnProbe.sessionRoots(freehandHome: "/nonexistent-freehand-turn//home/"),
                       [])
        XCTAssertEqual(TurnProbe.sessionRoots(freehandHome: "relative"), [])
    }

    // MARK: Freehand 0.2.0 question prompts

    @MainActor func testOnlyCurrentQuestionBannerCountsIncludingWrappedHintsAndAnswerEditor() {
        _ = NSApplication.shared
        let view = FreehandTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
        view.resize(cols: 64, rows: 24)
        let rule = String(repeating: "─", count: 64)
        let heading = "\u{1b}[1m ◆ Waiting for your answer 1/2  \u{1b}[0m"
        func show(_ text: String) -> QuestionPrompt? {
            view.feed(text: "\u{1b}[2J\u{1b}[H\(text)\r\n\(rule)\r\n› ")
            return QuestionPrompt.sample(view)
        }
        XCTAssertEqual(show(heading + "Which color?   F2 to answer"), .waiting)
        XCTAssertEqual(show(heading + "Which color?\r\n   ○ Blue\r\n   Enter confirm · F3 skip request · Esc back"), .waiting)
        XCTAssertEqual(show("\u{1b}[1m ◆ Question for you  \u{1b}[0m" + String(repeating: "a", count: 36) + "   F2 to answer"), .question)
        XCTAssertNil(show(" ◆ Waiting for your answer  Example   F2 to answer"), "unformatted text is not a prompt")
        XCTAssertNil(show(heading + "Example"), "header alone")
        XCTAssertNil(show(heading + "Example   F2 to answer\r\n\(rule)\r\n› Old input\r\n\(rule)\r\nNew output"))
        XCTAssertNil(show(""), "cleared banner")
    }

    @MainActor func testLiveQuestionsFollowRedrawsWithoutConsumingTurnCompletion() async throws {
        let script = #"""
        stty -echo
        printf 'ready\n' > "$OUT_DIR/$2.step"
        while IFS= read -r line; do
          printf '\033[2J\033[H'
          case "$line" in
            wait) printf '\033[1m ◆ Waiting for your answer  \033[0mPrivate?   F2 to answer\r\n' ;;
            ask) printf '\033[1m ◆ Question for you  \033[0mPrivate?   F2 to answer\r\n' ;;
            quit) exit 0 ;;
          esac
          printf '%s\r\n› ' "$RULE"
        done
        """#
        let box = try TurnBox(script: script)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        let samples = Samples()
        controller.probeTurn = { samples.take($0) }
        controller.turnPollInterval = 0.03
        let id = TurnBox.ids[0]
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path,
                                    "RULE": String(repeating: "─", count: 64)] }
        try box.start(id, in: controller)
        let view = try XCTUnwrap(controller.selected?.view)
        view.resize(cols: 64, rows: 24)
        await waitFor("ready") { box.contents("\(id).step") == "ready\n" }
        XCTAssertTrue(controller.select(nil))
        let pid = view.process.shellPid
        samples.set(pid, .held)
        view.send(txt: "wait\r")
        await waitFor("waiting in background") { controller.entry(id)?.status == .waiting }
        XCTAssertTrue(controller.unreadIDs.isEmpty)
        XCTAssertEqual(controller.activityItems.first?.category, .questions)
        XCTAssertFalse(controller.activityItems.first?.label.contains("Private") ?? true)
        XCTAssertEqual(controller.activitySummary.conversations.top, .waiting)
        XCTAssertEqual(controller.activitySummary.label, "1 live · 1 waiting")
        XCTAssertTrue(controller.select(id))
        XCTAssertEqual(controller.selected?.status, .waiting, "showing a question is not answering it")
        view.send(txt: "clear\r")
        await waitFor("back to work") { controller.selected?.status == .running }
        XCTAssertTrue(controller.select(nil))
        view.send(txt: "ask\r")
        await waitFor("nonblocking question") { controller.entry(id)?.status == .question }
        samples.set(pid, .released)
        await waitFor("unread result") { controller.unreadIDs == [id] }
        XCTAssertEqual(controller.activitySummary.label, "1 live · 1 question · 1 unread")
        guard case .terminal(let item) = controller.firstUnreadActivity else { return XCTFail("missing unread question") }
        XCTAssertEqual(item.status, .question)
        XCTAssertTrue(item.label.hasSuffix("QUESTION · unread"))
        XCTAssertTrue(controller.select(id))
        XCTAssertNil(controller.firstUnreadActivity)
        XCTAssertEqual(controller.activityItems.first?.category, .questions)
        XCTAssertEqual(controller.selected?.status, .question)
        view.send(txt: "clear\r")
        await waitFor("idle after dismissal") { controller.selected?.status == .live }
        view.send(txt: "wait\r")
        await waitFor("waiting again") { controller.selected?.status == .waiting }
        controller.stop(id)
        XCTAssertEqual(controller.selected?.status, .stopping)
        await waitFor("stopped") { !controller.hasChild }
        XCTAssertTrue(controller.activitySummary.isEmpty)
    }

    // MARK: Controller with stubbed samples (real PTY children)

    /// Background completion is unread until shown; completion while shown is not; with the app inactive the selected tab
    /// counts as hidden until it is active again. Output alone never starts or finishes a turn and keeps its own mark.
    @MainActor func testStubbedSamplesDriveStatusesAndAcknowledgement() async throws {
        let box = try TurnBox(script: waitingCLI)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        let samples = Samples()
        controller.probeTurn = { samples.take($0) }
        controller.turnPollInterval = 0.02
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let (a, b) = (TurnBox.ids[0], TurnBox.ids[1])
        for id in [a, b] {
            try box.start(id, in: controller)
            await waitFor("\(id) ready") { box.contents("\(id).step") == "ready\n" }
        }
        XCTAssertEqual(controller.selectedID, b)
        XCTAssertTrue(controller.isPollingTurns)
        let viewA = try XCTUnwrap(controller.entry(a)?.view), viewB = try XCTUnwrap(controller.entry(b)?.view)
        let (pidA, pidB) = (viewA.process.shellPid, viewB.process.shellPid)
        func status(_ id: String) -> TerminalStatus? { controller.entry(id)?.status }
        func rounds(_ pid: Int32, _ n: Int) async {
            let start = samples.count(pid)
            await waitFor("\(n) rounds") { samples.count(pid) >= start + n }
        }

        // Output in the hidden tab A: its output mark only.
        viewA.send(txt: "hello\r")
        await waitFor("output mark") { controller.entry(a)?.unseenOutput == true }
        await rounds(pidA, 3)
        XCTAssertEqual(status(a), .live, "output is not a turn")

        // A turn finishing in hidden A is unread until A is shown.
        samples.set(pidA, .held)
        await waitFor("A running") { status(a) == .running }
        XCTAssertEqual(status(b), .live)
        samples.set(pidA, .released)
        await waitFor("A unread") { status(a) == .unread }
        XCTAssertTrue(controller.entry(a)?.unseenOutput == true, "the output mark is kept separately")
        await rounds(pidA, 3)
        XCTAssertEqual(status(a), .unread, "it stays unread while hidden")
        XCTAssertTrue(controller.select(a))
        XCTAssertEqual(status(a), .live, "showing the tab clears it")
        XCTAssertFalse(controller.entry(a)!.turn.unread || controller.entry(a)!.unseenOutput)
        await rounds(pidA, 3)
        XCTAssertEqual(status(a), .live, "no stale completion after re-selection")
        XCTAssertTrue(controller.select(b))

        // A release already in flight when the user shows and hides the tab cannot resurrect unread.
        samples.set(pidA, .unknown)
        await rounds(pidA, 2)
        let pending = ResumeController.TurnTarget(id: a, view: viewA, pid: pidA, freehandHome: box.home.path,
                                                  seen: false, visits: controller.entry(a)!.view.turnVisits)
        controller.applyTurn(.held, to: pending)
        XCTAssertTrue(controller.select(a))
        XCTAssertTrue(controller.select(b))
        controller.applyTurn(.released, to: pending)
        samples.set(pidA, .released)
        await rounds(pidA, 3)
        XCTAssertEqual(status(a), .live, "acknowledged between sampling and delivery")

        // A turn finishing in the shown tab B is not unread.
        samples.set(pidB, .held)
        await waitFor("B running") { status(b) == .running }
        samples.set(pidB, .released)
        await waitFor("B finished") { controller.entry(b)?.turn.isRunning == false }
        XCTAssertEqual(status(b), .live)

        // The app in the background: the selected tab is not watched.
        controller.setAppActive(false)
        XCTAssertFalse(controller.isAttended(b))
        samples.set(pidB, .held)
        await waitFor("B running") { status(b) == .running }
        samples.set(pidB, .released)
        await waitFor("B unread") { status(b) == .unread }
        controller.setAppActive(true)
        XCTAssertEqual(status(b), .live, "returning to the app clears the shown tab")

        // Sampling failures never complete a turn, and neither does the process exit.
        samples.set(pidA, .held)
        await waitFor("A running") { status(a) == .running }
        samples.set(pidA, .unknown)
        await rounds(pidA, 4)
        XCTAssertEqual(status(a), .running)
        viewA.send(txt: "quit\r")
        await waitFor("A ended") { controller.entry(a) == nil }
        XCTAssertFalse(controller.unreadIDs.contains(a), "an exit is never unread")
        XCTAssertFalse(controller.activityItems.contains { $0.target == .conversation(a) })

        // A late or stale sample for the ended, removed and replaced tab changes nothing.
        let stale = ResumeController.TurnTarget(id: a, view: viewA, pid: pidA, freehandHome: box.home.path, seen: false, visits: 0)
        controller.applyTurn(.held, to: stale)
        XCTAssertNil(status(a))
        try box.start(a, in: controller)
        await waitFor("A again ready") { controller.entry(a)?.view.process.shellPid ?? 0 > 0 }
        XCTAssertFalse(controller.entry(a)?.view === viewA)
        XCTAssertTrue(controller.select(b))
        controller.applyTurn(.held, to: stale)
        controller.applyTurn(.released, to: stale)
        controller.applyTurn(.released, to: stale)
        XCTAssertEqual(status(a), .live, "the replacement starts fresh")

        // Stop interrupts a running turn: stopping, then ended, never unread.
        samples.set(pidB, .held)
        await waitFor("B running") { status(b) == .running }
        XCTAssertTrue(controller.select(a))
        controller.requestStop(b)
        controller.confirmStop(b)
        XCTAssertEqual(status(b), .stopping)
        XCTAssertEqual(TerminalSummary([try XCTUnwrap(controller.entry(b))]).top, .stopping)
        samples.set(pidB, .released)
        await waitFor("B ended") { controller.entry(b) == nil }
        XCTAssertFalse(controller.unreadIDs.contains(b), "a stopped turn is never unread")
        XCTAssertNil(controller.exitFailure, "a confirmed Stop is not a failure")

        // Polling stops with the last running tab.
        let viewA2 = try XCTUnwrap(controller.entry(a)?.view)
        let pidA2 = viewA2.process.shellPid
        XCTAssertGreaterThan(samples.count(pidA2), 0, "the replacement is sampled under its own process ID")
        viewA2.send(txt: "quit\r")
        await waitFor("A ended") { controller.entry(a) == nil }
        XCTAssertFalse(controller.isPollingTurns)
        try await Task.sleep(nanoseconds: 50_000_000)  // a round already in flight may still sample once
        let taken = samples.count(pidA2) + samples.count(pidB)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(samples.count(pidA2) + samples.count(pidB), taken, "no samples after the last child ended")
    }

    // MARK: Real Darwin probe

    /// The real probe sees the session lock only while the app's own direct child has it open, only under its
    /// FREEHAND_HOME, and reports anything else (not our child, no roots, reaped) as unknown.
    @MainActor func testRealProbeSeesTheLockOnlyWhileTheDirectChildHoldsIt() async throws {
        let box = try TurnBox(script: lockingCLI)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        controller.probeTurn = { _ in .unknown }  // only the direct calls below sample
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let id = TurnBox.ids[0]
        try box.start(id, in: controller)
        let view = try XCTUnwrap(controller.entry(id)?.view)
        await waitFor("ready") { box.contents("\(id).step") == "ready\n" }
        let pid = view.process.shellPid
        let roots = TurnProbe.sessionRoots(freehandHome: box.home.path)
        let request = TurnProbe.Request(pid: pid, sessionRoots: roots)
        XCTAssertTrue(TurnProbe.isDirectChild(pid))
        XCTAssertEqual(TurnProbe.sample(request), .released)

        view.send(txt: "begin\r")
        await waitFor("held") { box.contents("\(id).step") == "held\n" }
        XCTAssertEqual(TurnProbe.sample(request), .held)
        let fm = FileManager.default
        let alias = box.root.appendingPathComponent("Freehand Shortcut").path
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: box.home.path)
        func fromAlias() -> TurnSample {
            TurnProbe.sample(.init(pid: pid, sessionRoots: TurnProbe.sessionRoots(freehandHome: alias)))
        }
        var turn = TurnActivity()
        turn.observe(fromAlias(), seen: false)
        XCTAssertTrue(turn.isRunning)
        try fm.removeItem(atPath: alias)
        for _ in 0..<3 {
            let result = fromAlias()
            XCTAssertEqual(result, .unknown)
            turn.observe(result, seen: false)
        }
        XCTAssertTrue(turn.isRunning && !turn.unread)
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: box.home.path)
        XCTAssertEqual(fromAlias(), .held)
        let other = box.root.appendingPathComponent("Other Home")
        try fm.createDirectory(at: other.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        let elsewhere = TurnProbe.sessionRoots(freehandHome: other.path)
        XCTAssertEqual(TurnProbe.sample(.init(pid: pid, sessionRoots: elsewhere)), .released, "only the tab's own home")
        XCTAssertEqual(TurnProbe.sample(.init(pid: pid, sessionRoots: [])), .unknown)
        XCTAssertFalse(TurnProbe.isDirectChild(getpid()))
        for other in [getpid(), 0, -1] {
            XCTAssertEqual(TurnProbe.sample(.init(pid: other, sessionRoots: roots)), .unknown, "pid \(other)")
        }

        view.send(txt: "end\r")
        await waitFor("released") { box.contents("\(id).step") == "released\n" }
        XCTAssertEqual(TurnProbe.sample(request), .released)
        XCTAssertEqual(fromAlias(), .released)
        XCTAssertEqual(controller.entry(id)?.status, .live, "unknown samples changed nothing")

        view.send(txt: "quit\r")
        await waitFor("ended") { controller.entry(id) == nil }
        XCTAssertEqual(TurnProbe.sample(request), .unknown, "a reaped child is not sampled")
    }

    @MainActor func testNewSessionWithoutKnownIDShowsUnread() async throws {
        let id = TurnBox.ids[0]
        // The CLI, not Workspace, chooses the ID. A bare launch must supply no session arguments.
        let script = "[ \"$#\" -eq 0 ] || exit 2\n" + lockingCLI.replacingOccurrences(of: "$2", with: id)
        let box = try TurnBox(script: script)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        controller.turnPollInterval = 0.05
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let folder = try XCTUnwrap(FolderPath.resolved(box.project))
        let plan = try NewSessionLauncher.prepare(folder: folder, home: box.home, executable: box.executable)
        controller.startNew(.init(folder: folder, name: "New", home: box.home), plan)
        let tab = try XCTUnwrap(controller.selected)
        XCTAssertNil(tab.sessionID)
        await waitFor("ready") { box.contents("\(id).step") == "ready\n" }
        XCTAssertTrue(controller.select(nil))
        tab.view.send(txt: "begin\r")
        await waitFor("running") { controller.entry(tab.id)?.status == .running }
        tab.view.send(txt: "end\r")
        await waitFor("finished") { controller.entry(tab.id)?.status == .unread }
        XCTAssertTrue(controller.select(tab.id))
        XCTAssertEqual(controller.selected?.status, .live)
        tab.view.send(txt: "quit\r")
        await waitFor("reaped") { !controller.hasChild }
    }

    /// End to end with the real probe: a turn in a hidden tab shows RUNNING, then UNREAD until shown; a turn in the shown
    /// tab returns to LIVE; exit ends polling.
    @MainActor func testRealLockTurnStatusesEndToEnd() async throws {
        let box = try TurnBox(script: lockingCLI)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        controller.turnPollInterval = 0.05
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let id = TurnBox.ids[1]
        try box.start(id, in: controller)
        let view = try XCTUnwrap(controller.entry(id)?.view)
        await waitFor("ready") { box.contents("\(id).step") == "ready\n" }
        func status() -> TerminalStatus? { controller.entry(id)?.status }
        XCTAssertEqual(status(), .live)

        XCTAssertTrue(controller.select(nil))
        view.send(txt: "begin\r")
        await waitFor("running") { status() == .running }
        view.send(txt: "end\r")
        await waitFor("unread") { status() == .unread }
        XCTAssertTrue(controller.select(id))
        XCTAssertEqual(status(), .live)

        view.send(txt: "begin\r")
        await waitFor("running while shown") { status() == .running }
        view.send(txt: "end\r")
        await waitFor("finished while shown") { controller.entry(id)?.turn.isRunning == false }
        XCTAssertEqual(status(), .live)

        view.send(txt: "quit\r")
        await waitFor("ended") { controller.entry(id) == nil }
        XCTAssertNil(status())
        XCTAssertFalse(controller.isPollingTurns)
    }
}

extension TurnActivityTests {
    func testUnreadOrderRetainsCompletionOrderRatherThanTabOrder() {
        var order = UnreadOrder()
        XCTAssertEqual(order.update(["b"]), ["b"])
        XCTAssertEqual(order.update(["a", "b"]), ["a"])
        XCTAssertEqual(order.ids, ["b", "a"])
        XCTAssertEqual(order.update(["a", "b"]), [])
        XCTAssertEqual(order.update(["a"]), [])
        XCTAssertEqual(order.update(["a", "b"]), ["b"])
        XCTAssertEqual(order.ids, ["a", "b"])
        XCTAssertEqual(order.update([]), [])
        XCTAssertTrue(order.ids.isEmpty)
    }

    @MainActor func testNotificationsRequireConsentAndNeverIncludeTerminalData() async throws {
        var requests = 0, allow = false
        var remembered: [Bool] = [], deliveries: [UNNotificationRequest] = [], badges: [String?] = []
        let alerts = UnreadAlerts(badge: { badges.append($0) }, request: { requests += 1; return allow },
                                  remember: { remembered.append($0) }, deliver: { deliveries.append($0) })
        XCTAssertFalse(alerts.enabled)
        alerts.finished(project: "Project", title: "First")
        XCTAssertEqual(requests, 0)
        alerts.setEnabled(true)
        alerts.setEnabled(true)
        await waitFor("denial") { !alerts.requesting }
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(alerts.enabled)
        XCTAssertNotNil(alerts.notice)
        alerts.finished(project: "Project", title: "Denied")
        alerts.showCount(1)
        alerts.showCount(0)
        XCTAssertEqual(badges, ["1", nil])
        allow = true
        alerts.setEnabled(true)
        await waitFor("permission") { alerts.enabled }
        XCTAssertNil(alerts.notice)
        alerts.finished(project: "Project", title: "Visible\nTitle")
        await waitFor("notification") { deliveries.count == 1 }
        let note = try XCTUnwrap(deliveries.first)
        XCTAssertEqual(note.content.title, "Turn finished")
        XCTAssertEqual(note.content.body, "Project · Visible Title")
        XCTAssertTrue(note.content.userInfo.isEmpty)
        XCTAssertNil(note.content.sound)
        XCTAssertNil(note.trigger)
        alerts.finished(project: "Project", title: "Disabled before dispatch")
        alerts.setEnabled(false)
        alerts.finished(project: "Project", title: "Disabled")
        await Task.yield()
        XCTAssertEqual(deliveries.count, 1)
        XCTAssertEqual(remembered, [false, true, false])
    }

    @MainActor func testUnavailableAndFailedNotificationsDoNotEnableOrRetry() async {
        let unavailable = UnreadAlerts(enabled: true)
        unavailable.setEnabled(true)
        XCTAssertFalse(unavailable.available || unavailable.enabled || unavailable.requesting)
        var attempts = 0, preference = true
        let alerts = UnreadAlerts(enabled: true, request: { XCTFail("No automatic permission request"); return true },
                                  remember: { preference = $0 }, deliver: { _ in attempts += 1; throw CancellationError() })
        alerts.finished(project: "Project", title: "Offline")
        await waitFor("delivery failure") { alerts.notice != nil }
        XCTAssertFalse(preference || alerts.enabled)
        alerts.finished(project: "Project", title: "Disabled")
        await Task.yield()
        XCTAssertEqual(attempts, 1)
    }

    @MainActor func testDockBadgeAndOldestUnreadFollowRealTabsNotOutputOrChanges() async throws {
        let box = try TurnBox(script: waitingCLI)
        defer { box.remove() }
        _ = NSApplication.shared
        var badges: [String?] = [], deliveries: [String] = []
        let alerts = UnreadAlerts(enabled: true, badge: { badges.append($0) }, request: { true },
                                  deliver: { deliveries.append($0.content.body) })
        let controller = ResumeController(alerts: alerts)
        controller.probeTurn = { _ in .unknown }
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let a = TurnBox.ids[0], b = TurnBox.ids[1]
        for id in [a, b] {
            try box.start(id, in: controller)
            await waitFor("ready") { box.contents("\(id).step") == "ready\n" }
        }
        func sample(_ id: String, _ values: [TurnSample]) throws {
            let view = try XCTUnwrap(controller.entry(id)?.view)
            let target = ResumeController.TurnTarget(id: id, view: view, pid: view.process.shellPid,
                                                      freehandHome: box.home.path, seen: false, visits: view.turnVisits)
            for value in values { controller.applyTurn(value, to: target) }
        }
        try sample(b, [.held, .released, .released])  // visible
        controller.entry(a)?.view.send(txt: "only output\r")
        await waitFor("output") { controller.entry(a)?.unseenOutput == true }
        XCTAssertTrue(badges.isEmpty && deliveries.isEmpty)
        XCTAssertNil(controller.oldestUnread)
        controller.select(nil)
        try sample(b, [.held, .released, .released, .released])
        try sample(a, [.held, .released, .released])
        await waitFor("two alerts") { deliveries.count == 2 }
        XCTAssertEqual(badges, ["1", "2"])
        XCTAssertEqual(controller.oldestUnread?.id, b)
        controller.refreshResumedTitles([try SessionDiscovery.load(home: box.home, id: b).withTitle("Later")])
        controller.requestStop(a)
        XCTAssertNil(controller.oldestUnread, "navigation held during Stop confirmation")
        controller.cancelStop()
        XCTAssertEqual(controller.oldestUnread?.id, b)
        XCTAssertTrue(controller.select(b))
        XCTAssertEqual(controller.oldestUnread?.id, a)
        XCTAssertTrue(controller.select(a))
        XCTAssertNil(controller.oldestUnread)
        XCTAssertEqual(badges, ["1", "2", "1", nil])
        controller.setAppActive(false)
        try sample(a, [.held, .released, .released])
        controller.setAppActive(true)
        XCTAssertEqual(badges.suffix(2), ["1", nil])
        try sample(b, [.held, .released, .released])
        controller.entry(b)?.view.send(txt: "quit\r")
        await waitFor("unread exited") { controller.entry(b) == nil }
        XCTAssertNil(controller.oldestUnread)
        XCTAssertEqual(badges.suffix(2), ["1", nil])
        controller.select(nil)
        try sample(a, [.held, .released])
        controller.stop(a)
        await waitFor("stop") { !controller.hasChild }
        XCTAssertEqual(deliveries.count, 4, "only confirmed transitions, never output, refresh, stop or exit")
    }
}
