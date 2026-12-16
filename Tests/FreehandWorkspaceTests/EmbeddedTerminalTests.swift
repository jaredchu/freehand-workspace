import AppKit
import XCTest
@testable import FreehandCore
@testable import FreehandWorkspace

/// Synthetic FREEHAND_HOME, project folder and `freehand` script in a temporary folder.
private final class Sandbox {
    static let ids = ["20261216-140312-a1b2c3", "20261216-140313-b2c3d4", "20261216-140314-c3d4e5"]
    let root: URL
    let home: FreehandHome
    let project: String
    let executable: String
    let output: String
    let id = Sandbox.ids[0]

    init(script: String) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("freehand-embedded-tests-\(UUID().uuidString)")
        home = FreehandHome(path: root.appendingPathComponent("Freehand Home").path)
        project = root.appendingPathComponent("Client's Project").path
        executable = root.appendingPathComponent("bin dir/freehand").path
        output = root.appendingPathComponent("out.txt").path
        let fm = FileManager.default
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

    func session(_ id: String = Sandbox.ids[0]) throws -> LocalSession { try SessionDiscovery.load(home: home, id: id) }

    func plan(_ id: String) -> ResumePlan {
        ResumePlan(sessionID: id, cwd: project, executable: executable, freehandHome: home.path)
    }

    /// Files written by the synthetic CLI scripts below, one set per session ID.
    func file(_ id: String, _ kind: String) -> String { root.appendingPathComponent("\(id).\(kind)").path }

    func contents(_ id: String, _ kind: String) -> String {
        (try? String(contentsOfFile: file(id, kind), encoding: .utf8)) ?? ""
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

extension ResumeController {
    /// Direct spawn for tests: captures the plan's folder here (the app captures it off the main actor).
    func start(_ target: Target, _ plan: ResumePlan) {
        start(target, plan, folder: .capture(plan.cwd))
    }
}

private final class Recorder<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    func append(_ value: Value) { lock.lock(); stored.append(value); lock.unlock() }
    var values: [Value] { lock.lock(); defer { lock.unlock() }; return stored }
}

/// A simulated interactive CLI: reports its session ID and pid, records each input line, exits 7 on `quit`.
private let echoingCLI = """
printf 'started %s %s\\n' "$2" "$$" > "$OUT_DIR/$2.started"
while IFS= read -r line; do
  printf '%s\\n' "$line" >> "$OUT_DIR/$2.input"
  [ "$line" = quit ] && exit 7
done
exit 0
"""

final class EmbeddedTerminalTests: XCTestCase {
    private let session = LocalSession(id: "20261216-140312-a1b2c3", cwd: "/work/app", project: "App", title: "Synthetic",
                                       interactive: true, lastActivity: nil, directory: "/h/sessions/20261216-140312-a1b2c3")
    private let home = FreehandHome(path: "/h")
    private func plan(_ executable: String = "/bin/freehand") -> ResumePlan {
        ResumePlan(sessionID: session.id, cwd: "/work/app", executable: executable, freehandHome: "/h")
    }

    /// Polls a condition driven by a real child process; never used as a fixed delay before an assertion.
    @MainActor private func waitFor(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @MainActor private func isConfirming(_ controller: ResumeController) -> Bool { controller.confirmation != nil }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor func testPreflightGuardsCancelAndFailure() async {
        let controller = ResumeController()
        let calls = Recorder<Int>()
        let plan = plan()
        controller.prepare = { _, _ in calls.append(1); return plan }
        let target = ResumeController.Target(session: session, home: home, destination: .embedded)

        controller.request(session, home: home, destination: .embedded)
        XCTAssertEqual(controller.phase, .checking(target))
        XCTAssertTrue(controller.isBusy)
        XCTAssertFalse(controller.canSwitch, "switching is held during preflight")
        XCTAssertFalse(controller.select(nil))
        controller.request(session, home: home, destination: .terminalApp)  // ignored while busy
        XCTAssertEqual(controller.phase, .checking(target))
        await waitFor("confirmation") { isConfirming(controller) }
        XCTAssertEqual(controller.phase, .confirming(target, plan))
        XCTAssertNil(controller.terminal, "nothing runs before confirmation")

        controller.cancelConfirmation()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.terminal)
        XCTAssertTrue(controller.terminals.isEmpty)
        XCTAssertEqual(calls.values.count, 1)

        controller.prepare = { _, _ in throw WorkspaceError.sessionBusy("20261216-140312-a1b2c3") }
        controller.request(session, home: home, destination: .embedded)
        await waitFor("error") { controller.error != nil }
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertTrue(controller.error?.contains("running a turn") == true)

        // Quitting during a check drops it instead of spawning later.
        controller.request(session, home: home, destination: .embedded)
        XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child to confirm"); return false }, .terminateNow)
        XCTAssertEqual(controller.phase, .idle)
    }

    @MainActor func testChangeAfterConfirmationLaunchesNothing() async {
        let controller = ResumeController()
        let plans = [plan("/bin/freehand"), plan("/other/freehand")]
        let calls = Recorder<Int>()
        let opened = Recorder<ResumePlan>()
        // Odd calls (preflight) see the original plan, even calls (after confirmation) a changed one.
        controller.prepare = { _, _ in calls.append(1); return plans[(calls.values.count + 1) % 2] }
        controller.openTerminalApp = { opened.append($0) }
        for destination in [ResumeController.Destination.embedded, .terminalApp] {
            controller.error = nil
            controller.request(session, home: home, destination: destination)
            await waitFor("confirmation") { isConfirming(controller) }
            controller.confirm()
            await waitFor("refusal") { controller.error != nil }
            XCTAssertEqual(controller.phase, .idle)
            XCTAssertTrue(controller.error?.contains("changed after confirmation") == true, controller.error ?? "")
            XCTAssertNil(controller.terminal)
            XCTAssertTrue(controller.terminals.isEmpty)
        }
        XCTAssertTrue(opened.values.isEmpty)
    }

    @MainActor func testTerminalAppDestinationUsesExternalLauncher() async {
        let controller = ResumeController()
        let plan = plan()
        let opened = Recorder<ResumePlan>()
        controller.prepare = { _, _ in plan }
        controller.openTerminalApp = { opened.append($0) }
        controller.request(session, home: home, destination: .terminalApp)
        await waitFor("confirmation") { isConfirming(controller) }
        controller.confirm()
        await waitFor("launch") { controller.phase == .idle }
        XCTAssertEqual(opened.values, [plan])
        XCTAssertNil(controller.terminal)
        XCTAssertNil(controller.error)
    }

    /// Quitting while the post-confirmation re-check is still pending drops it; Terminal is never opened,
    /// even though the re-check succeeds afterwards.
    @MainActor func testQuitDuringExternalRecheckOpensNothing() async {
        let controller = ResumeController()
        let plan = plan()
        let calls = Recorder<Int>()
        let opened = Recorder<ResumePlan>()
        let replies = Recorder<Bool>()
        let gate = DispatchSemaphore(value: 0)
        controller.prepare = { _, _ in
            calls.append(1)
            if calls.values.count == 2 { gate.wait() }  // hold the re-check after confirmation
            return plan
        }
        controller.openTerminalApp = { opened.append($0) }
        controller.replyToQuit = { replies.append($0) }
        let target = ResumeController.Target(session: session, home: home, destination: .terminalApp)

        controller.request(session, home: home, destination: .terminalApp)
        await controller.work?.value
        XCTAssertEqual(controller.phase, .confirming(target, plan))
        controller.confirm()
        XCTAssertEqual(controller.phase, .launching(target, plan))
        await waitFor("re-check") { calls.values.count == 2 }
        XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child to confirm"); return false }, .terminateNow)
        XCTAssertEqual(controller.phase, .idle)

        gate.signal()
        await controller.work?.value  // the re-check finishes after the quit and is discarded
        XCTAssertTrue(opened.values.isEmpty, "no external side effect after quit")
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.error)
        XCTAssertTrue(replies.values.isEmpty)
    }

    /// Once the Terminal hand-off has started it is not cancelled: quit is deferred until the launcher
    /// returns and nothing is launched twice. Success approves the quit; failure cancels it before the
    /// error is published, so the workspace stays open to show it. Without a pending quit, no reply is sent.
    @MainActor func testQuitWaitsForTerminalHandOff() async {
        _ = NSApplication.shared
        let failure = describe(WorkspaceError.launchFailed("synthetic osascript failure"))
        for (fails, quits) in [(false, true), (true, true), (true, false), (false, false)] {
            let label = "fails=\(fails) quits=\(quits)"
            let controller = ResumeController()
            let plan = plan()
            let started = Recorder<ResumePlan>()
            let replies = Recorder<Bool>()
            let errorAtReply = Recorder<String?>()
            let gate = DispatchSemaphore(value: 0)
            controller.prepare = { _, _ in plan }
            controller.openTerminalApp = {
                started.append($0)
                gate.wait()  // osascript still running
                if fails { throw WorkspaceError.launchFailed("synthetic osascript failure") }
            }
            controller.replyToQuit = { [weak controller] in
                replies.append($0)
                errorAtReply.append(controller?.error)
            }
            let window = makeWindow()
            controller.window = window
            let target = ResumeController.Target(session: session, home: home, destination: .terminalApp)

            controller.request(session, home: home, destination: .terminalApp)
            await controller.work?.value
            controller.confirm()
            await waitFor("hand-off") { !started.values.isEmpty }
            XCTAssertEqual(controller.phase, .openingTerminal(target, plan), label)
            XCTAssertTrue(controller.isBusy, label)
            XCTAssertFalse(window.styleMask.contains(.closable), "the window cannot close during the hand-off; \(label)")
            controller.request(session, home: home, destination: .terminalApp)  // ignored while busy
            controller.request(session, home: home, destination: .embedded)  // ignored while busy
            controller.confirm()  // ignored: nothing to confirm
            if quits {
                XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child to confirm"); return false }, .terminateLater)
                XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child to confirm"); return false }, .terminateCancel,
                               "one pending quit at a time")
            }
            XCTAssertEqual(controller.phase, .openingTerminal(target, plan), "a committed hand-off is not cancelled; \(label)")
            XCTAssertTrue(replies.values.isEmpty, "quit waits for the launcher; \(label)")

            gate.signal()
            await controller.work?.value
            XCTAssertEqual(started.values, [plan], "launched exactly once; \(label)")
            XCTAssertEqual(controller.phase, .idle, label)
            XCTAssertNil(controller.terminal, label)
            XCTAssertTrue(controller.terminals.isEmpty, label)
            XCTAssertTrue(window.styleMask.contains(.closable), "the window guard is restored; \(label)")
            switch (fails, quits) {
            case (false, true):
                XCTAssertEqual(replies.values, [true], label)
                XCTAssertNil(controller.error, label)
            case (true, true):
                XCTAssertEqual(replies.values, [false], "a failed hand-off cancels the quit; \(label)")
                XCTAssertEqual(errorAtReply.values, [nil], "the quit is cancelled before the error is published")
                XCTAssertEqual(controller.error, failure, "the error stays visible in the workspace")
            case (true, false):
                XCTAssertTrue(replies.values.isEmpty, "no quit reply without a pending quit; \(label)")
                XCTAssertEqual(controller.error, failure, label)
            case (false, false):
                XCTAssertTrue(replies.values.isEmpty, label)
                XCTAssertNil(controller.error, label)
            }
            // Nothing stays pending: a later quit is answered at once and sends no deferred reply.
            let count = replies.values.count
            XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child to confirm"); return false }, .terminateNow, label)
            XCTAssertEqual(replies.values.count, count, label)
        }
    }

    /// Real PTY, real `/usr/bin/env -C`, synthetic `freehand` script.
    @MainActor func testEmbeddedResumeRunsOneChildInTheSessionFolder() async throws {
        let box = try Sandbox(script: """
        {
          printf 'pwd=%s\\n' "$PWD"
          printf 'phys=%s\\n' "$(pwd -P)"
          printf 'home=%s\\n' "$FREEHAND_HOME"
          printf 'term=%s\\n' "$TERM"
          printf 'program=%s\\n' "${TERM_PROGRAM-unset}"
          printf 'args=%s|%s|%s\\n' "$#" "$1" "$2"
          if [ -t 0 ] && [ -t 2 ]; then echo tty=yes; else echo tty=no; fi
          if read -t 1 line; then echo input=yes; else echo input=no; fi
        } > "$OUT_FILE"
        exit 3
        """)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        let executable = box.executable
        let calls = Recorder<Int>()
        controller.prepare = { calls.append(1); return try ResumeLauncher.prepare(session: $0, home: $1, executable: executable) }
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_FILE": box.output, "TERM": "dumb", "TERM_PROGRAM": "Apple_Terminal"] }
        let window = makeWindow()
        controller.window = window

        controller.request(try box.session(), home: box.home, destination: .embedded)
        await waitFor("confirmation") { isConfirming(controller) }
        controller.confirm()
        await waitFor("child") { controller.hasChild || controller.shownTerminal != nil }
        let view = try XCTUnwrap(controller.terminal)
        XCTAssertEqual(controller.selectedID, box.id, "a new terminal is shown")
        if controller.hasChild {
            XCTAssertFalse(window.styleMask.contains(.closable), "window close is blocked while the child lives")
        }
        guard case .resume(let shownTarget, let shownPlan)? = controller.shownTerminal?.launch else {
            return XCTFail("a resume tab is shown")
        }
        XCTAssertEqual(controller.shownTerminal?.sessionID, box.id)
        controller.request(try box.session(), home: box.home, destination: .embedded)  // duplicate: shows the tab
        controller.start(shownTarget, shownPlan)  // duplicate spawn: ignored
        XCTAssertTrue(controller.terminal === view)
        XCTAssertEqual(controller.terminals.count, 1)
        XCTAssertEqual(calls.values.count, 2, "no preflight for a session that already has a tab")

        await waitFor("exit") { controller.shownTerminal?.ended != nil }
        XCTAssertEqual(controller.shownTerminal?.ended, "Freehand exited with code 3.")
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertFalse(controller.isBusy, "an ended terminal does not hold the browser")
        XCTAssertEqual(controller.terminals.count, 1, "the ended terminal stays until Back to History")
        controller.request(try box.session(), home: box.home, destination: .embedded)  // no implicit restart
        XCTAssertEqual(calls.values.count, 2)
        XCTAssertTrue(controller.terminal === view)

        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        XCTAssertNotNil(realpath(box.project, &resolved))
        let lines = try String(contentsOfFile: box.output, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, [
            "pwd=\(box.project)", "phys=\(String(cString: resolved))", "home=\(box.home.path)", "term=xterm-256color",
            "program=unset", "args=2|--resume|\(box.id)", "tty=yes", "input=no"
        ])

        controller.close(box.id)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.terminal)
        XCTAssertNil(controller.selectedID)
        XCTAssertTrue(controller.terminals.isEmpty)
    }

    /// Two real, simultaneous PTYs for different sessions: switching, focus, deduplication by full session ID,
    /// background input, a background natural exit, an ended tab without implicit restart, and a confirmed stop
    /// of one child while the other keeps running.
    @MainActor func testConcurrentTerminalsSwitchDedupeAndTargetedExit() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        let executable = box.executable
        let calls = Recorder<String>()
        let opened = Recorder<ResumePlan>()
        controller.prepare = { calls.append($0.id); return try ResumeLauncher.prepare(session: $0, home: $1, executable: executable) }
        controller.openTerminalApp = { opened.append($0) }
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let window = makeWindow()
        controller.window = window
        let container = TerminalContainer(frame: window.contentLayoutRect)
        window.contentView = container
        let (a, b) = (Sandbox.ids[0], Sandbox.ids[1])

        func resume(_ id: String) async throws {
            controller.request(try box.session(id), home: box.home, destination: .embedded)
            await controller.work?.value
            XCTAssertNotNil(controller.confirmation, controller.error ?? "")
            controller.confirm()
            await controller.work?.value
            XCTAssertEqual(controller.selectedID, id, "the new terminal is shown")
            let view = try XCTUnwrap(controller.entry(id)?.view)
            await waitFor("\(id) pid") { view.process.shellPid > 0 }
            let expected = "started \(id) \(view.process.shellPid)\n"
            await waitFor("\(id) started") { box.contents(id, "started") == expected }
        }

        try await resume(a)
        try await resume(b)  // the first one keeps running
        XCTAssertEqual(controller.terminals.map(\.id), [a, b])
        let viewA = try XCTUnwrap(controller.entry(a)?.view)
        let viewB = try XCTUnwrap(controller.entry(b)?.view)
        let (pidA, pidB) = (viewA.process.shellPid, viewB.process.shellPid)
        XCTAssertNotEqual(pidA, pidB)
        XCTAssertEqual(kill(pidA, 0), 0)
        XCTAssertEqual(kill(pidB, 0), 0)
        XCTAssertFalse(window.styleMask.contains(.closable))
        XCTAssertEqual(calls.values, [a, a, b, b])

        // Duplicates by full session ID: plain repeat, changed metadata (other folder and title), direct spawn.
        XCTAssertTrue(controller.select(b))
        controller.request(try box.session(a), home: box.home, destination: .embedded)
        XCTAssertEqual(controller.selectedID, a, "an open session switches to its tab")
        XCTAssertTrue(controller.select(b))
        let moved = LocalSession(id: a, cwd: box.root.path, project: "Moved", title: "Renamed", interactive: true,
                                 lastActivity: nil, directory: box.home.sessionDirectory(a))
        controller.request(moved, home: box.home, destination: .embedded)
        XCTAssertEqual(controller.selectedID, a)
        controller.start(.init(session: moved, home: box.home, destination: .embedded),
                         ResumePlan(sessionID: a, cwd: box.root.path, executable: executable, freehandHome: box.home.path))
        XCTAssertEqual(controller.terminals.map(\.id), [a, b], "one PTY per session ID")
        XCTAssertTrue(controller.entry(a)?.view === viewA)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(calls.values.count, 4, "no preflight for duplicates")
        XCTAssertFalse(controller.select("20261216-999999-ffffff"), "unknown tabs cannot be selected")

        // Switching moves the existing views in and out; focus follows the shown one, processes are untouched.
        container.show(try XCTUnwrap(controller.terminal))
        XCTAssertTrue(window.firstResponder === viewA)
        XCTAssertTrue(controller.select(b))
        container.show(try XCTUnwrap(controller.terminal))
        XCTAssertTrue(window.firstResponder === viewB)
        XCTAssertNil(viewA.superview)
        XCTAssertEqual(kill(pidA, 0), 0)

        // With focus moved elsewhere (e.g. sidebar Search), a mere redraw, a refused or history selection does not
        // take it back; explicitly reselecting the shown tab does, without re-adding or duplicating the view.
        window.makeFirstResponder(nil)
        XCTAssertFalse(window.firstResponder === viewB)
        container.show(try XCTUnwrap(controller.terminal))
        XCTAssertFalse(window.firstResponder === viewB, "an unrelated redraw does not steal focus")
        XCTAssertFalse(controller.select("20261216-999999-ffffff"))
        XCTAssertFalse(window.firstResponder === viewB, "a refused selection does not steal focus")
        XCTAssertTrue(controller.select(b))
        XCTAssertTrue(window.firstResponder === viewB, "reselecting the shown tab focuses its terminal again")
        container.show(try XCTUnwrap(controller.terminal))
        XCTAssertEqual(container.subviews.count, 1)
        XCTAssertTrue(container.subviews.first === viewB, "the same view stays shown, not a duplicate")
        XCTAssertEqual(controller.terminals.map(\.id), [a, b])
        XCTAssertEqual(kill(pidB, 0), 0)
        XCTAssertTrue(controller.select(nil))
        container.detach()  // as the UI does when History replaces the terminal pane
        window.makeFirstResponder(nil)
        XCTAssertTrue(controller.select(b))
        XCTAssertFalse(window.firstResponder === viewB, "switching from History focuses only once the container shows it")
        container.show(try XCTUnwrap(controller.terminal))
        XCTAssertTrue(window.firstResponder === viewB)

        // Input to each PTY reaches only its own child, including the one in the background.
        viewA.send(txt: "draft for a\r")
        viewB.send(txt: "draft for b\r")
        await waitFor("background input") { box.contents(a, "input") == "draft for a\n" }
        await waitFor("foreground input") { box.contents(b, "input") == "draft for b\n" }

        // Terminal.app is refused while embedded children live, with a reason; nothing is checked or opened.
        controller.request(try box.session(Sandbox.ids[2]), home: box.home, destination: .terminalApp)
        XCTAssertEqual(controller.error, ResumeController.externalRefusal)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(calls.values.count, 4)
        controller.error = nil

        // A natural exit in the background changes only that tab: no selection or focus change.
        viewA.send(txt: "quit\r")
        await waitFor("A exit") { controller.entry(a)?.ended != nil }
        XCTAssertEqual(controller.entry(a)?.ended, "Freehand exited with code 7.")
        XCTAssertEqual(controller.selectedID, b)
        XCTAssertTrue(window.firstResponder === viewB)
        XCTAssertEqual(controller.entry(b)?.state, .running)
        XCTAssertEqual(kill(pidB, 0), 0)
        XCTAssertFalse(window.styleMask.contains(.closable), "B still holds the window")

        // The ended tab is retained and shown again; requesting it starts nothing.
        controller.request(try box.session(a), home: box.home, destination: .embedded)
        XCTAssertEqual(controller.selectedID, a)
        XCTAssertTrue(controller.entry(a)?.view === viewA)
        XCTAssertEqual(calls.values.count, 4)
        controller.requestStop(a)
        XCTAssertNil(controller.stopConfirmation, "an ended child has nothing to stop")

        // Closed explicitly, it can be resumed again as a new child.
        controller.close(a)
        XCTAssertNil(controller.entry(a))
        XCTAssertNil(controller.selectedID)
        try await resume(a)
        let viewA2 = try XCTUnwrap(controller.entry(a)?.view)
        XCTAssertFalse(viewA2 === viewA)
        let pidA2 = viewA2.process.shellPid

        // Stop… is pinned to its session: switching is held while it is confirmed, and only that child stops.
        controller.requestStop(a)
        XCTAssertEqual(controller.stopConfirmation, a)
        XCTAssertFalse(controller.select(b), "switching is held while the stop is confirmed")
        controller.requestStop(b)
        controller.confirmStop(b)
        XCTAssertEqual(controller.stopConfirmation, a, "another tab cannot supersede this confirmation")
        XCTAssertEqual(controller.entry(b)?.state, .running)
        controller.cancelStop()
        controller.confirmStop(a)
        XCTAssertEqual(controller.entry(a)?.state, .running, "ignore a cancelled Stop action")
        XCTAssertTrue(controller.select(b))
        controller.requestStop(a)  // a background tab
        controller.confirmStop(a)
        XCTAssertNil(controller.stopConfirmation)
        await waitFor("A stop") { controller.entry(a)?.ended != nil }
        XCTAssertEqual(controller.entry(a)?.ended, "Stopped from the app.")
        XCTAssertEqual(kill(pidA2, 0), -1, "the stopped child was reaped")
        XCTAssertEqual(controller.selectedID, b)
        XCTAssertEqual(controller.entry(b)?.state, .running)
        XCTAssertEqual(kill(pidB, 0), 0)

        viewB.send(txt: "quit\r")
        await waitFor("B exit") { controller.entry(b)?.ended != nil }
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertEqual(kill(pidB, 0), -1)
        XCTAssertTrue(opened.values.isEmpty)
        XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child"); return false }, .terminateNow)
    }

    /// Quit with two live children: one confirmation lists both; declining keeps both; confirming stops both,
    /// drops a pending check, launches nothing while draining and answers once, after the last child is reaped.
    @MainActor func testQuitStopsEveryChildAndLaunchesNothingMeanwhile() async throws {
        let (a, b, c) = (Sandbox.ids[0], Sandbox.ids[1], Sandbox.ids[2])
        // B ignores SIGTERM (so it needs SIGKILL); A exits on it.
        let box = try Sandbox(script: """
        [ "$2" = "\(b)" ] && trap '' TERM
        printf 'started\\n' > "$OUT_DIR/$2.started"
        exec /bin/sleep 30
        """)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        let replies = Recorder<Bool>()
        let calls = Recorder<String>()
        let gate = DispatchSemaphore(value: 0)
        controller.replyToQuit = { replies.append($0) }
        controller.killDelay = 0.5
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        controller.prepare = { [box] session, _ in
            calls.append(session.id)
            gate.wait()
            return box.plan(session.id)
        }
        let window = makeWindow()
        controller.window = window

        for id in [a, b] {
            controller.start(.init(session: try box.session(id), home: box.home, destination: .embedded), box.plan(id))
            await waitFor("\(id) started") { box.contents(id, "started") == "started\n" }  // after the trap
        }
        let pids = try [a, b].map { try XCTUnwrap(controller.entry($0)?.view.process.shellPid) }
        XCTAssertEqual(controller.terminals.count, 2)

        // Declining keeps everything running. A check that was pending is dropped either way.
        // Each check is held in `prepare` (after the folder capture) when the quit arrives.
        controller.request(try box.session(c), home: box.home, destination: .embedded)
        XCTAssertTrue(controller.isBusy)
        await waitFor("first check") { calls.values.count == 1 }
        let asked = Recorder<[String]>()
        XCTAssertEqual(controller.prepareToQuit { asked.append($0.map(\.id)); return false }, .terminateCancel)
        XCTAssertEqual(asked.values, [[a, b]], "one confirmation lists every running child")
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(controller.terminals.map(\.state), [.running, .running])
        XCTAssertTrue(pids.allSatisfy { kill($0, 0) == 0 })
        XCTAssertTrue(replies.values.isEmpty)

        // Confirming stops both and waits.
        controller.request(try box.session(c), home: box.home, destination: .embedded)
        await waitFor("second check") { calls.values.count == 2 }
        XCTAssertEqual(controller.prepareToQuit { $0.map(\.id) == [a, b] }, .terminateLater)
        XCTAssertEqual(controller.phase, .idle, "the pending check was dropped")
        XCTAssertEqual(controller.terminals.map(\.state), [.stopping, .stopping])
        XCTAssertEqual(controller.prepareToQuit { _ in true }, .terminateCancel, "one pending quit at a time")
        XCTAssertFalse(controller.canSwitch)
        XCTAssertFalse(window.styleMask.contains(.closable))

        // Nothing new starts while draining, including the dropped checks finishing late.
        await waitFor("both checks") { calls.values.count == 2 }
        gate.signal()
        gate.signal()
        await controller.work?.value
        controller.request(try box.session(c), home: box.home, destination: .embedded)
        controller.request(try box.session(c), home: box.home, destination: .terminalApp)
        controller.start(.init(session: try box.session(c), home: box.home, destination: .embedded), box.plan(c))
        controller.confirm()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.confirmation)
        XCTAssertEqual(controller.terminals.map(\.id), [a, b])
        XCTAssertEqual(calls.values, [c, c])

        await waitFor("A stopped") { controller.entry(a)?.ended != nil }
        if controller.entry(b)?.isAlive == true {
            XCTAssertTrue(replies.values.isEmpty, "quit waits for every child")
        }
        await waitFor("B killed") { controller.entry(b)?.ended != nil }
        XCTAssertEqual(controller.terminals.map(\.ended), ["Stopped from the app.", "Stopped from the app."])
        XCTAssertEqual(replies.values, [true], "answered once, after the last child")
        XCTAssertTrue(pids.allSatisfy { kill($0, 0) == -1 }, "every child was reaped")
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child"); return false }, .terminateNow)
    }

    @MainActor func testStopEscalatesAndQuitWaitsForTheChild() async throws {
        // Ignores SIGTERM; the marker is written after the trap is installed.
        let box = try Sandbox(script: "trap '' TERM\nprintf ok > \"$OUT_DIR/$2.started\"\nexec /bin/sleep 30")
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        let replies = Recorder<Bool>()
        controller.replyToQuit = { replies.append($0) }
        controller.killDelay = 0.5
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let session = try box.session()
        let plan = box.plan(box.id)
        controller.start(.init(session: session, home: box.home, destination: .embedded), plan)
        let view = try XCTUnwrap(controller.terminal)
        await waitFor("trap") { box.contents(box.id, "started") == "ok" }
        let pid = view.process.shellPid
        XCTAssertTrue(controller.hasChild)

        controller.requestStop(box.id)
        XCTAssertEqual(controller.stopConfirmation, box.id)
        controller.cancelStop()
        XCTAssertEqual(controller.prepareToQuit { _ in false }, .terminateCancel)
        XCTAssertTrue(controller.hasChild, "declining keeps Freehand running")
        XCTAssertEqual(controller.prepareToQuit { $0.map(\.id) == [plan.sessionID] }, .terminateLater)
        XCTAssertEqual(controller.prepareToQuit { _ in true }, .terminateCancel, "one pending quit at a time")
        XCTAssertEqual(controller.entry(box.id)?.state, .stopping)

        await waitFor("stop") { controller.shownTerminal?.ended != nil }
        XCTAssertEqual(controller.shownTerminal?.ended, "Stopped from the app.")
        XCTAssertEqual(replies.values, [true])
        XCTAssertEqual(kill(pid, 0), -1, "the child was reaped")
        XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child"); return false }, .terminateNow)
    }

    @MainActor func testMissingFolderFailsClosedInEnv() async throws {
        let box = try Sandbox(script: "touch \"$OUT_FILE\"")
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_FILE": box.output] }
        let gone = box.root.appendingPathComponent("deleted folder").path
        let plan = ResumePlan(sessionID: box.id, cwd: gone, executable: box.executable, freehandHome: box.home.path)
        controller.start(.init(session: try box.session(), home: box.home, destination: .embedded), plan)
        await waitFor("exit") { controller.shownTerminal?.ended != nil }
        XCTAssertTrue(controller.shownTerminal?.ended?.contains("could not enter the working folder") == true,
                      controller.shownTerminal?.ended ?? "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.output), "freehand must not run elsewhere")
    }
}
