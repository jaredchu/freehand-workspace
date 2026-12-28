import AppKit
import SwiftTerm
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

/// Exercise AppKit's drag destination entry points without a global drag or clipboard.
private final class FileDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = .copy
    init(_ board: NSPasteboard, window: NSWindow) {
        draggingPasteboard = board
        draggingDestinationWindow = window
    }
    let draggingLocation = NSPoint.zero, draggedImageLocation = NSPoint.zero
    let draggedImage: NSImage? = nil, draggingSource: Any? = nil
    let draggingSequenceNumber = 1
    var draggingFormation = NSDraggingFormation.none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    let springLoadingHighlight = NSSpringLoadingHighlight.none
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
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

        // A failed exit: the tab goes at once, History of the same session is shown and the reason is kept inline.
        await waitFor("exit") { controller.terminals.isEmpty }
        XCTAssertEqual(controller.exitFailure?.message, "Freehand exited with code 3.")
        XCTAssertEqual(controller.exitFailure?.tab, box.id)
        XCTAssertNil(controller.selectedID)
        XCTAssertNil(controller.terminal)
        XCTAssertEqual(controller.exitReturn?.session?.id, box.id)
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertFalse(controller.isBusy, "an exit does not hold the browser")
        XCTAssertEqual(calls.values.count, 2, "nothing restarts by itself")

        // Resume Here is offered without dismissing the error first: an explicit request checks the session again.
        controller.request(try box.session(), home: box.home, destination: .embedded)
        await waitFor("confirmation") { isConfirming(controller) }
        XCTAssertEqual(calls.values.count, 3)
        XCTAssertNotNil(controller.exitFailure)
        controller.cancelConfirmation()
        XCTAssertTrue(controller.terminals.isEmpty)

        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        XCTAssertNotNil(realpath(box.project, &resolved))
        let lines = try String(contentsOfFile: box.output, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, [
            "pwd=\(box.project)", "phys=\(String(cString: resolved))", "home=\(box.home.path)", "term=xterm-256color",
            "program=unset", "args=2|--resume|\(box.id)", "tty=yes", "input=no"
        ])
        XCTAssertEqual(controller.phase, .idle)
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

        // A natural exit in the background removes only that tab: no selection, focus or return change.
        viewA.send(txt: "quit\r")
        await waitFor("A exit") { controller.entry(a) == nil }
        XCTAssertEqual(controller.terminals.map(\.id), [b])
        XCTAssertEqual(controller.exitFailure?.message, "Freehand exited with code 7.", "a nonzero status is reported")
        XCTAssertNil(controller.exitReturn, "a background exit never navigates")
        XCTAssertEqual(controller.selectedID, b)
        XCTAssertTrue(window.firstResponder === viewB)
        XCTAssertEqual(controller.entry(b)?.state, .running)
        XCTAssertEqual(kill(pidB, 0), 0)
        XCTAssertFalse(window.styleMask.contains(.closable), "B still holds the window")
        controller.requestStop(a)
        XCTAssertNil(controller.stopConfirmation, "an ended child has nothing to stop")

        // Resumed again with one explicit request: checked, a new child, never the old terminal.
        try await resume(a)
        XCTAssertEqual(calls.values.count, 6)
        let viewA2 = try XCTUnwrap(controller.entry(a)?.view)
        XCTAssertFalse(viewA2 === viewA)
        XCTAssertNil(controller.exitFailure, "the new run clears the earlier failure of that tab")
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
        await waitFor("A stop") { controller.entry(a) == nil }
        XCTAssertNil(controller.exitFailure, "a confirmed stop is not an error")
        XCTAssertNil(controller.exitReturn)
        XCTAssertEqual(kill(pidA2, 0), -1, "the stopped child was reaped")
        XCTAssertEqual(controller.selectedID, b)
        XCTAssertEqual(controller.entry(b)?.state, .running)
        XCTAssertEqual(kill(pidB, 0), 0)

        // The shown tab exiting returns to its own History.
        viewB.send(txt: "quit\r")
        await waitFor("B exit") { controller.terminals.isEmpty }
        XCTAssertNil(controller.selectedID)
        XCTAssertEqual(controller.exitReturn?.session?.id, b)
        XCTAssertEqual(controller.exitFailure?.tab, b)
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

        await waitFor("A stopped") { controller.entry(a) == nil }
        if controller.entry(b) != nil {
            XCTAssertTrue(replies.values.isEmpty, "quit waits for every child")
        }
        await waitFor("B killed") { controller.terminals.isEmpty }
        XCTAssertNil(controller.exitFailure, "stopped by Quit, not a failure")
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

        await waitFor("stop") { controller.terminals.isEmpty }
        XCTAssertNil(controller.exitFailure, "stopped by Quit, not a failure")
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
        await waitFor("exit") { controller.exitFailure != nil }
        XCTAssertTrue(controller.exitFailure?.message.contains("could not enter the working folder") == true,
                      controller.exitFailure?.message ?? "")
        XCTAssertTrue(controller.terminals.isEmpty)
        XCTAssertEqual(controller.exitReturn?.session?.id, box.id, "its History is shown with the reason")
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.output), "freehand must not run elsewhere")
    }
}

extension EmbeddedTerminalTests {
    @MainActor func testRenameResumedTabKeepsProcessAndSendsNoInput() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let session = try box.session()
        controller.start(.init(session: session, home: box.home, destination: .embedded), box.plan(box.id))
        await waitFor("ready") { !box.contents(box.id, "started").isEmpty }
        let view = try XCTUnwrap(controller.terminal)
        let pid = view.process.shellPid
        let saved = try SessionRename.save("New name", for: session, home: box.home)
        controller.didRename(saved)
        XCTAssertEqual(controller.selected?.title, "New name")
        XCTAssertEqual(controller.selectedID, box.id)
        controller.refreshResumedTitles([saved.withTitle("From CLI")])
        XCTAssertEqual(controller.selected?.title, "From CLI")
        XCTAssertTrue(controller.terminal === view)
        XCTAssertEqual(view.process.shellPid, pid)
        view.send(txt: "quit\r")
        await waitFor("exit") { !controller.hasChild }
        XCTAssertEqual(box.contents(box.id, "input"), "quit\n")
    }
}

extension EmbeddedTerminalTests {
    /// Freehand's full-screen log copies on the SGR release. Local SwiftTerm selection
    /// tests alone miss a swallowed release because the CLI owns the drag in this mode.
    @MainActor func testMouseReportingDeliversDragReleasesOverLinks() async throws {
        let box = try Sandbox(script: #"""
        stty -echo -icanon min 1 time 0
        printf '\033[?1002h\033[?1006hprefix https://example.org/path\r\nprefix Sources/App.swift:12\r\nprefix \033]8;;https://example.org/\033\\linked text\033]8;;\033\\\r\n'
        exec /bin/cat > "$OUT_DIR/$2.input"
        """#)
        defer { box.remove() }
        _ = NSApplication.shared
        let window = makeWindow()
        defer { window.close() }
        let controller = ResumeController()
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        controller.start(.init(session: try box.session(), home: box.home, destination: .embedded), box.plan(box.id))
        let view = try XCTUnwrap(controller.terminal)
        window.contentView = view
        view.copyLink = { _ in XCTFail("Never copy the destination instead of the dragged text") }
        await waitFor("three link rows") { view.visibleRowsText(0..<3).last?.contains("linked text") == true }
        let cell = view.caretFrame.size
        func mouse(_ type: NSEvent.EventType, column: Int, row: Int, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            let point = NSPoint(x: (CGFloat(column) + 0.5) * cell.width, y: view.bounds.maxY - (CGFloat(row) + 0.5) * cell.height)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 0.5))
        }
        for row in 0..<3 {
            view.mouseDown(with: try mouse(.leftMouseDown, column: 0, row: row))
            view.mouseDragged(with: try mouse(.leftMouseDragged, column: 12, row: row))
            view.mouseUp(with: try mouse(.leftMouseUp, column: 12, row: row, flags: row == 1 ? .command : []))
        }
        await waitFor("mouse reports", timeout: 2) { box.contents(box.id, "input").contains(";3m") }
        controller.requestStop(box.id)
        controller.confirmStop(box.id)
        await waitFor("terminal exit") { !controller.hasChild }
        let reports = box.contents(box.id, "input")
        for row in 1...3 {
            let release = "\u{1b}[<0;13;\(row)m"
            XCTAssertEqual(reports.components(separatedBy: release).count, 2, "Expected one release: \(reports.debugDescription)")
        }
    }
}

// MARK: Project Terminal

extension EmbeddedTerminalTests {
    /// Two separate PTYs: the disposable Freehand stand-in and a real interactive
    /// shell with an empty HOME and no user startup files, in a folder with spaces.
    @MainActor private func shellFixture(_ box: Sandbox) async throws -> (ResumeController, SessionStore, EmbeddedTerminal) {
        _ = NSApplication.shared
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], storage: MemoryPinStorage())
        store.refresh()
        await waitFor("catalog") { store.phase == .ready }
        let controller = ResumeController()
        controller.environment = { ["PATH": "/usr/bin:/bin", "HOME": box.root.path, "ZDOTDIR": box.root.path,
                                    "HISTFILE": "/dev/null", "OUT_DIR": box.root.path] }
        controller.loginShell = { "/bin/zsh" }
        controller.replyToQuit = { _ in XCTFail("unexpected quit") }
        controller.start(.init(session: try box.session(), home: box.home, destination: .embedded), box.plan(box.id))
        await waitFor("started") { !box.contents(box.id, "started").isEmpty }
        return (controller, store, try XCTUnwrap(controller.selected))
    }

    @MainActor private func launchShell(_ owner: EmbeddedTerminal, _ controller: ResumeController,
                                        _ store: SessionStore) async throws -> WorkspaceTerminalView {
        controller.openShell(owner, store: store)
        controller.openShell(owner, store: store)
        await waitFor("checked") { controller.shellCheck == nil }
        let shell = try XCTUnwrap(controller.shell(for: owner), controller.error ?? "no shell")
        XCTAssertTrue(shell.view.process.running)
        return shell.view
    }

    @MainActor func testShellRunsBesideFreehandAndSurvivesHideAndSameFolderTabSwitch() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (controller, store, first) = try await shellFixture(box)
        let one = try await launchShell(first, controller, store)
        XCTAssertFalse(one is FreehandTerminalView)
        XCTAssertNotEqual(one.process.shellPid, first.view.process.shellPid)
        XCTAssertEqual(controller.terminals.count, 1)
        XCTAssertEqual(controller.shells.count, 1)
        XCTAssertTrue(controller.syncedSessions.isEmpty)
        XCTAssertNil(controller.reservation(matching: .capture(box.project)))
        first.view.send(txt: "draft")
        one.send(txt: "pwd -P > \"$OUT_DIR/\(box.id).pwd\"; cd ..\recho one")
        await waitFor("cwd") { !box.contents(box.id, "pwd").isEmpty }
        let physical = try XCTUnwrap(FolderPath.resolved(box.project))
        XCTAssertEqual(box.contents(box.id, "pwd"), physical + "\n")
        controller.showShell(first, visible: false)
        let next = Sandbox.ids[1]
        controller.start(.init(session: try box.session(next), home: box.home, destination: .embedded), box.plan(next))
        let second = try XCTUnwrap(controller.selected)
        XCTAssertNil(controller.shell(for: second))
        let two = try await launchShell(second, controller, store)
        XCTAssertNotEqual(one.process.shellPid, two.process.shellPid)
        XCTAssertEqual(controller.shells.count, 2)
        XCTAssertTrue(controller.select(first.id))
        controller.openShell(first, store: store)
        XCTAssertTrue(controller.shell(for: first)?.view === one)
        XCTAssertEqual(controller.shellInput, controller.shell(for: first)?.id)
        XCTAssertTrue(controller.select(next))
        XCTAssertTrue(controller.select(first.id))
        XCTAssertNil(controller.shellInput, "return to a conversation does not target its shell")
        XCTAssertTrue(controller.shell(for: first)?.visible == true)
        first.view.send(txt: " intact\r")
        one.send(txt: " > \"$OUT_DIR/\(box.id).shell\"; pwd -P > \"$OUT_DIR/\(box.id).after\"\r")
        await waitFor("both drafts") { !box.contents(box.id, "input").isEmpty && !box.contents(box.id, "after").isEmpty }
        XCTAssertEqual(box.contents(box.id, "input"), "draft intact\n")
        XCTAssertEqual(box.contents(box.id, "shell"), "one\n")
        XCTAssertEqual(box.contents(box.id, "after"), (physical as NSString).deletingLastPathComponent + "\n")
        XCTAssertNil(controller.oldestUnread)
        one.send(txt: "exit\r")
        two.send(txt: "exit\r")
        await waitFor("shell exits") { controller.shells.values.allSatisfy { !$0.live } }
        XCTAssertTrue(controller.hasChild)
        controller.openShell(first, store: store, restart: true)
        await waitFor("restart") { controller.shellCheck == nil }
        let restarted = try XCTUnwrap(controller.shell(for: first)?.view)
        XCTAssertFalse(restarted === one)
        restarted.send(txt: "exit\r")
        first.view.send(txt: "quit\r")
        second.view.send(txt: "quit\r")
        await waitFor("all exited") { !controller.hasChild }
    }

    @MainActor func testQuitWaitsForHiddenShellAfterFreehandEnds() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (controller, store, entry) = try await shellFixture(box)
        let shell = try await launchShell(entry, controller, store)
        shell.send(txt: "echo ready > \"$OUT_DIR/\(entry.id).ready\"\r")
        await waitFor("ready") { !box.contents(entry.id, "ready").isEmpty }
        controller.showShell(entry, visible: false)
        controller.stop(entry.id)
        await waitFor("Freehand exit") { controller.terminals.isEmpty }
        XCTAssertTrue(controller.hasChild, "the hidden shell keeps running")
        XCTAssertTrue(shell.process.running)
        let lone = try XCTUnwrap(controller.shells.values.first)
        XCTAssertTrue(lone.view === shell)
        XCTAssertNil(lone.owner, "on its own once its Freehand has exited")
        XCTAssertNil(controller.selectedID)
        XCTAssertEqual(controller.exitReturn?.session?.id, entry.id, "the conversation's History, not the shell")
        XCTAssertNil(controller.exitFailure, "a confirmed stop is not an error")

        // Reachable from Activity without counting as a live conversation; shown on its own, with keyboard input.
        XCTAssertEqual(controller.activityItems.map(\.target), [.shell(lone.id)])
        XCTAssertEqual(controller.activityItems.first?.alone, true)
        XCTAssertEqual(controller.activitySummary.label, "1 shell")
        XCTAssertTrue(controller.selectShell(lone.id))
        XCTAssertEqual(controller.shownShell, lone.id)
        XCTAssertEqual(controller.shellInput, lone.id)
        XCTAssertNil(controller.exitReturn, "choosing the shell supersedes the return")
        controller.requestShellStop(lone.id)
        XCTAssertEqual(controller.shellStop?.id, lone.id)
        controller.cancelShellStop()

        // The same conversation resumes normally; the new run never adopts the shell.
        controller.start(.init(session: try box.session(), home: box.home, destination: .embedded), box.plan(box.id))
        let rerun = try XCTUnwrap(controller.entry(box.id))
        XCTAssertNotEqual(rerun.serial, entry.serial)
        XCTAssertNil(controller.shell(for: rerun))
        XCTAssertNil(controller.shells[lone.id]?.owner)
        XCTAssertNil(controller.shownShell, "showing the new run replaces the lone shell")
        XCTAssertEqual(controller.activityItems.map(\.target), [.conversation(box.id), .shell(lone.id)])
        await waitFor("rerun started") { rerun.view.process.shellPid > 0 }

        XCTAssertEqual(controller.prepareToQuit { _ in false }, .terminateCancel, "declining keeps both")
        XCTAssertTrue(shell.process.running)
        var replies: [Bool] = []
        controller.replyToQuit = { replies.append($0) }
        XCTAssertEqual(controller.prepareToQuit { $0.map(\.id) == [box.id] }, .terminateLater)
        await waitFor("shell reaped") { replies == [true] }
        XCTAssertFalse(shell.process.running)
        XCTAssertFalse(controller.hasChild)
        XCTAssertTrue(controller.shells.isEmpty, "a lone shell is removed once it ends")
    }

    /// Only a lone shell runs: Quit still asks once (with no Freehand listed) and waits for it.
    @MainActor func testQuitAsksForALoneShell() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (controller, store, entry) = try await shellFixture(box)
        let shell = try await launchShell(entry, controller, store)
        entry.view.send(txt: "quit\r")
        await waitFor("Freehand exit") { controller.terminals.isEmpty }
        XCTAssertEqual(controller.runningShells.map(\.view), [shell])
        var asked: [[String]] = []
        XCTAssertEqual(controller.prepareToQuit { asked.append($0.map(\.id)); return false }, .terminateCancel)
        XCTAssertEqual(asked, [[]], "asked once, although no Freehand runs")
        var replies: [Bool] = []
        controller.replyToQuit = { replies.append($0) }
        XCTAssertEqual(controller.prepareToQuit { $0.isEmpty }, .terminateLater)
        await waitFor("shell reaped") { replies == [true] }
        XCTAssertFalse(controller.hasChild)
    }

    @MainActor func testEndTerminalIsSeparateFromFreehandStopAndOutlivesIt() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (controller, store, entry) = try await shellFixture(box)
        _ = try await launchShell(entry, controller, store)
        let firstID = try XCTUnwrap(controller.shell(for: entry)?.id)
        controller.requestShellStop(firstID)
        controller.confirmShellStop(firstID)
        await waitFor("first shell exit") { controller.shell(for: entry)?.live == false }
        XCTAssertTrue(entry.view.process.running)
        controller.dismissShell(entry)
        XCTAssertTrue(controller.shells.isEmpty)
        let shell = try await launchShell(entry, controller, store)
        let id = try XCTUnwrap(controller.shell(for: entry)?.id)
        XCTAssertNotEqual(id, firstID, "shell IDs are never reused")
        entry.view.send(txt: "quit\r")
        await waitFor("Freehand ended") { controller.terminals.isEmpty }
        XCTAssertTrue(shell.process.running, "Freehand's exit never stops its shell")
        XCTAssertNil(controller.shellInput, "History is shown, not an implicit command prompt")
        controller.requestShellStop(id)
        controller.confirmShellStop(id)
        await waitFor("shell reaped and removed") { controller.shells.isEmpty }
        XCTAssertFalse(shell.process.running)
        XCTAssertFalse(controller.hasChild)
    }

    @MainActor func testShellRefusesHiddenAndReplacedFolderAndCanceledLaunch() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (controller, store, entry) = try await shellFixture(box)
        controller.openShell(entry, store: store)
        XCTAssertNotNil(controller.shellCheck)
        XCTAssertEqual(controller.prepareToQuit { _ in false }, .terminateCancel)
        XCTAssertNil(controller.shellCheck)
        let config = URL(fileURLWithPath: box.home.path + "/config.json")
        try JSONSerialization.data(withJSONObject: ["web_projects": ["hidden": [box.project]]]).write(to: config)
        store.refresh()
        await waitFor("hidden") { store.phase == .ready }
        controller.openShell(entry, store: store)
        XCTAssertNil(controller.shellCheck)
        XCTAssertTrue(controller.shells.isEmpty)
        try FileManager.default.removeItem(at: config)
        store.refresh()
        await waitFor("visible") { store.phase == .ready }
        try FileManager.default.moveItem(atPath: box.project, toPath: box.project + " moved")
        try FileManager.default.createDirectory(atPath: box.project, withIntermediateDirectories: true)
        controller.openShell(entry, store: store)
        await waitFor("refused") { controller.shellCheck == nil }
        XCTAssertNotNil(controller.error)
        XCTAssertTrue(controller.shells.isEmpty)
        entry.view.send(txt: "quit\r")
        await waitFor("exit") { !controller.hasChild }
    }

    /// Compact width shows only the shell while its Freehand runs unseen. Activity marks what is on screen, and when that
    /// Freehand exits the shell stays in front on its own, with its draft and keyboard, instead of History replacing it.
    @MainActor func testCompactShellStaysInFrontWhenItsUnseenFreehandExits() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (controller, store, entry) = try await shellFixture(box)
        let shell = try await launchShell(entry, controller, store)
        let id = try XCTUnwrap(controller.shell(for: entry)?.id)
        XCTAssertEqual(controller.activityItems.map(\.target), [.conversation(entry.id), .shell(id)])
        controller.reportDisplayed(.init(owner: entry.serial, freehand: true, shell: id), owner: entry.serial)
        XCTAssertEqual(controller.activityItems.map(\.shown), [true, true], "wide: both panes")
        controller.reportDisplayed(.init(owner: entry.serial, freehand: true, shell: nil), owner: entry.serial)
        XCTAssertEqual(controller.activityItems.map(\.shown), [true, false], "a shell not on screen is not marked shown")
        controller.reportDisplayed(.init(owner: entry.serial, freehand: false, shell: id), owner: entry.serial)
        XCTAssertEqual(controller.activityItems.map(\.shown), [false, true], "compact: only the shell")

        shell.send(txt: "echo dra")
        entry.view.send(txt: "quit\r")
        await waitFor("Freehand exit") { controller.terminals.isEmpty }
        XCTAssertNil(controller.selectedID)
        XCTAssertEqual(controller.shownShell, id, "the shell the user is in stays shown")
        XCTAssertEqual(controller.shellInput, id)
        XCTAssertNil(controller.exitReturn, "History does not replace it")
        XCTAssertEqual(controller.exitFailure?.tab, entry.id, "the unexpected exit is still reported")
        XCTAssertNil(controller.displayed)
        XCTAssertNil(controller.shells[id]?.owner)
        let items = controller.activityItems
        XCTAssertEqual(items.map(\.target), [.shell(id)])
        XCTAssertEqual(items.map(\.shown), [true])
        XCTAssertEqual(items.map(\.alone), [true])
        XCTAssertFalse(items[0].label.contains(box.root.path))
        shell.send(txt: "ft > \"$OUT_DIR/\(entry.id).draft\"\r")
        await waitFor("draft") { !box.contents(entry.id, "draft").isEmpty }
        XCTAssertEqual(box.contents(entry.id, "draft"), "draft\n", "the shell draft was kept")
        shell.send(txt: "exit\r")
        await waitFor("shell exit") { !controller.hasChild }
        XCTAssertNil(controller.shownShell)
    }

    /// An Activity entry built before its shell ended (its Freehand still runs, behind another conversation) is refused
    /// before any navigation: no switch, no read mark, no keyboard request.
    @MainActor func testStaleShellChoiceChangesNothing() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (controller, store, entry) = try await shellFixture(box)
        controller.probeTurn = { _ in .unknown }
        let shell = try await launchShell(entry, controller, store)
        let id = try XCTUnwrap(controller.shell(for: entry)?.id)
        let next = Sandbox.ids[1]
        controller.start(.init(session: try box.session(next), home: box.home, destination: .embedded), box.plan(next))
        XCTAssertEqual(controller.selectedID, next)
        let turn = ResumeController.TurnTarget(id: entry.id, view: entry.view, pid: entry.view.process.shellPid,
                                               freehandHome: box.home.path, seen: false, visits: entry.view.turnVisits)
        for sample: TurnSample in [.held, .released, .released] { controller.applyTurn(sample, to: turn) }
        XCTAssertEqual(controller.unreadIDs, [entry.id])
        let stale = controller.activityItems
        XCTAssertTrue(stale.contains { $0.target == .shell(id) })

        shell.send(txt: "exit\r")
        await waitFor("shell ended") { controller.shells[id]?.live == false }
        XCTAssertFalse(controller.choose(.shell(id)))
        XCTAssertEqual(controller.selectedID, next, "the conversation did not switch")
        XCTAssertEqual(controller.unreadIDs, [entry.id], "nothing was marked read")
        XCTAssertNil(controller.shellInput)
        XCTAssertNil(controller.focusRequest)
        XCTAssertFalse(controller.choose(.conversation("20261216-999999-ffffff")), "an ended conversation too")
        XCTAssertEqual(controller.selectedID, next)

        XCTAssertTrue(controller.choose(.conversation(entry.id)))
        XCTAssertEqual(controller.selectedID, entry.id)
        XCTAssertTrue(controller.unreadIDs.isEmpty, "choosing it shows it")
        entry.view.send(txt: "quit\r")
        controller.entry(next)?.view.send(txt: "quit\r")
        await waitFor("all exited") { !controller.hasChild }
    }

    /// Split width: A's shell is beside A, its foreground job ignores TERM so End Terminal leaves it STOPPING… while it
    /// drains, and B is displayed with the keyboard. Activity keeps listing the shell but disables it; choosing it anyway
    /// is refused before any navigation, and the deferred focus step never hands a shell choice to a Freehand prompt.
    @MainActor func testStoppingShellIsListedButCannotBeChosenAtSplitWidth() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (controller, store, entry) = try await shellFixture(box)
        controller.probeTurn = { _ in .unknown }
        let shell = try await launchShell(entry, controller, store)
        let id = try XCTUnwrap(controller.shell(for: entry)?.id)
        XCTAssertNotNil(ProjectSplit.width(available: 1160, requested: nil), "wide enough for both panes")
        controller.reportDisplayed(.init(owner: entry.serial, freehand: true, shell: id), owner: entry.serial)
        // The disposable child has a fixed lifetime even if cleanup fails.
        shell.send(txt: "/bin/sh -c 'trap \"\" HUP TERM; echo $$ > \"$OUT_DIR/\(entry.id).job\"; exec /bin/sleep 10'\r")
        await waitFor("foreground job") { !box.contents(entry.id, "job").isEmpty }
        let job = try XCTUnwrap(pid_t(box.contents(entry.id, "job").trimmingCharacters(in: .whitespacesAndNewlines)))

        let next = Sandbox.ids[1]
        controller.start(.init(session: try box.session(next), home: box.home, destination: .embedded), box.plan(next))
        let other = try XCTUnwrap(controller.entry(next))
        XCTAssertEqual(controller.selectedID, next)
        let window = makeWindow()
        defer { window.close() }
        window.contentView?.addSubview(entry.view)
        window.contentView?.addSubview(other.view)
        XCTAssertTrue(window.makeFirstResponder(other.view))

        // Running: selectable and chosen as before.
        XCTAssertEqual(controller.activityItems.first { $0.target == .shell(id) }?.selectable, true)
        XCTAssertTrue(controller.choose(.shell(id)))
        XCTAssertEqual(controller.selectedID, entry.id)
        XCTAssertEqual(controller.shellInput, id)
        XCTAssertTrue(controller.select(next))
        XCTAssertTrue(window.makeFirstResponder(other.view))

        controller.requestShellStop(id)
        controller.confirmShellStop(id)
        XCTAssertEqual(controller.shells[id]?.state, .stopping, "draining its foreground job")
        let item = try XCTUnwrap(controller.activityItems.first { $0.target == .shell(id) }, "still listed")
        XCTAssertEqual(item.status, .stopping)
        XCTAssertTrue(item.label.contains("STOPPING…"))
        XCTAssertFalse(item.selectable, "the menu disables it")
        XCTAssertTrue(controller.activityItems.filter { $0.target != .shell(id) }.allSatisfy(\.selectable))

        XCTAssertFalse(controller.choose(.shell(id)))
        XCTAssertFalse(controller.selectShell(id))
        XCTAssertEqual(controller.selectedID, next, "no switch to its Freehand")
        XCTAssertNil(controller.shellInput)
        XCTAssertNil(controller.focusRequest)
        XCTAssertTrue(window.firstResponder === other.view, "the keyboard stays where it was")

        // The deferred focus step: a pending request for a shell that can no longer take input moves nothing.
        let stopping = try XCTUnwrap(controller.shells[id])
        XCTAssertNil(SessionTerminalDetail.focusTarget(freehand: entry.view, shell: stopping, toShell: false,
                                                       pendingRequest: id))
        XCTAssertTrue(SessionTerminalDetail.focusTarget(freehand: entry.view, shell: stopping, toShell: false,
                                                        pendingRequest: nil) === entry.view, "passive: unchanged")
        XCTAssertTrue(SessionTerminalDetail.focusTarget(freehand: entry.view, shell: stopping, toShell: false,
                                                        pendingRequest: entry.serial) === entry.view)

        await waitFor("shell drained") { !shell.process.running }
        await waitFor("job exited", timeout: 2) { kill(job, 0) == -1 && errno == ESRCH }
        await waitFor("shell ended") { controller.shells[id]?.live == false }
        XCTAssertFalse(controller.activityItems.contains { $0.target == .shell(id) }, "an ended shell is not listed")
        XCTAssertEqual(controller.selectedID, next)
        entry.view.send(txt: "quit\r")
        other.view.send(txt: "quit\r")
        await waitFor("all exited") { !controller.hasChild }
    }

    /// Split width: A is selected with its running shell hidden (no window yet) and sidebar search has the keyboard.
    /// Choosing A's own shell from Activity never passes the keyboard through A's Freehand prompt: the request waits
    /// for the shell view, which takes it when it attaches while running, and nothing takes it when the shell exits
    /// before attaching. Ordinary reselection of A still refocuses Freehand.
    @MainActor func testChoosingSelectedOwnersHiddenShellNeverFocusesFreehand() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (controller, store, entry) = try await shellFixture(box)
        controller.probeTurn = { _ in .unknown }
        let shell = try await launchShell(entry, controller, store)
        let id = try XCTUnwrap(controller.shell(for: entry)?.id)
        XCTAssertNotNil(ProjectSplit.width(available: 1160, requested: nil), "wide enough for both panes")
        let window = makeWindow()
        defer { window.close() }
        let search = NSTextField(frame: .init(x: 0, y: 270, width: 200, height: 24))
        search.stringValue = "Same"
        window.contentView?.addSubview(search)
        window.contentView?.addSubview(entry.view)
        func hideAndFocusSearch() {
            shell.removeFromSuperview()
            controller.showShell(entry, visible: false)
            controller.reportDisplayed(.init(owner: entry.serial, freehand: true, shell: nil), owner: entry.serial)
            XCTAssertNil(shell.window, "the hidden shell is detached")
            XCTAssertTrue(window.makeFirstResponder(search))
            XCTAssertTrue(window.firstResponder is NSTextView, "the search field editor has the keyboard")
        }

        // Running: the request waits for the shell view and is granted to it alone.
        hideAndFocusSearch()
        XCTAssertEqual(controller.selectedID, entry.id)
        XCTAssertTrue(controller.choose(.shell(id)))
        XCTAssertEqual(controller.selectedID, entry.id)
        XCTAssertEqual(controller.shellInput, id)
        XCTAssertEqual(controller.focusRequest, id, "pending until the shell attaches")
        XCTAssertTrue(window.firstResponder is NSTextView, "Freehand never takes it on the way")
        window.contentView?.addSubview(shell)
        XCTAssertTrue(window.firstResponder === shell, "the attached shell takes the keyboard")
        XCTAssertNil(controller.focusRequest, "granted once")
        XCTAssertEqual(search.stringValue, "Same")

        // Exits after the choice, before its view attaches: nothing moves the keyboard.
        hideAndFocusSearch()
        XCTAssertTrue(controller.choose(.shell(id)))
        XCTAssertEqual(controller.focusRequest, id)
        XCTAssertTrue(window.firstResponder is NSTextView, "Freehand never takes it on the way")
        shell.send(txt: "exit\r")
        await waitFor("shell ended") { controller.shells[id]?.live == false }
        XCTAssertTrue(window.firstResponder is NSTextView)
        let ended = try XCTUnwrap(controller.shells[id])
        XCTAssertNil(SessionTerminalDetail.focusTarget(freehand: entry.view, shell: ended, toShell: false,
                                                       pendingRequest: controller.focusRequest),
                     "the deferred focus step never redirects the shell request to Freehand")
        window.contentView?.addSubview(shell)
        XCTAssertFalse(window.firstResponder === shell, "an ended shell refuses the keyboard")
        XCTAssertFalse(window.firstResponder === entry.view)
        XCTAssertTrue(window.firstResponder is NSTextView, "search keeps the keyboard")
        XCTAssertEqual(search.stringValue, "Same")

        // Ordinary reselection of the shown conversation still gives Freehand the keyboard.
        XCTAssertTrue(controller.select(entry.id))
        XCTAssertTrue(window.firstResponder === entry.view)
        entry.view.send(txt: "quit\r")
        await waitFor("all exited") { !controller.hasChild }
    }

    /// B is displayed and sidebar search has the keyboard. Activity chooses A's hidden running shell, and A's Freehand
    /// exits before that shell view attaches. The choice survives: no History return, the same shell stays in front on
    /// its own and takes the keyboard from search once attached. Hiding it, navigating away or the shell ending first
    /// withdraws the choice (History returns as before); a background exit leaves a pending choice alone.
    @MainActor func testOwnerExitBeforeChosenShellAttachesKeepsTheShell() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (controller, store, _) = try await shellFixture(box)
        controller.probeTurn = { _ in .unknown }
        let next = Sandbox.ids[1]
        controller.start(.init(session: try box.session(next), home: box.home, destination: .embedded), box.plan(next))
        let other = try XCTUnwrap(controller.entry(next))
        await waitFor("B started") { !box.contents(next, "started").isEmpty }
        let window = makeWindow()
        defer { window.close() }
        let search = NSTextField(frame: .init(x: 0, y: 270, width: 200, height: 24))
        search.stringValue = "Same"
        window.contentView?.addSubview(search)
        window.contentView?.addSubview(other.view)

        /// A runs (again) with a hidden, detached shell; B is displayed and search has the keyboard.
        func prepare() async throws -> (EmbeddedTerminal, WorkspaceTerminalView, UInt64) {
            if controller.entry(box.id) == nil {
                try? FileManager.default.removeItem(atPath: box.file(box.id, "started"))
                controller.start(.init(session: try box.session(), home: box.home, destination: .embedded), box.plan(box.id))
                await waitFor("A started") { !box.contents(box.id, "started").isEmpty }
            }
            let owner = try XCTUnwrap(controller.entry(box.id))
            XCTAssertTrue(controller.select(owner.id))
            let shell = try await launchShell(owner, controller, store)
            let id = try XCTUnwrap(controller.shell(for: owner)?.id)
            controller.showShell(owner, visible: false)
            XCTAssertTrue(controller.select(next))
            controller.reportDisplayed(.init(owner: other.serial, freehand: true, shell: nil), owner: other.serial)
            XCTAssertNil(shell.window, "the hidden shell is detached")
            XCTAssertTrue(window.makeFirstResponder(search))
            XCTAssertTrue(window.firstResponder is NSTextView, "the search field editor has the keyboard")
            return (owner, shell, id)
        }
        func choose(_ owner: EmbeddedTerminal, _ id: UInt64) {
            XCTAssertTrue(controller.choose(.shell(id)))
            XCTAssertEqual(controller.selectedID, owner.id)
            XCTAssertEqual(controller.shellInput, id)
            XCTAssertEqual(controller.focusRequest, id, "pending until the shell attaches")
            XCTAssertTrue(window.firstResponder is NSTextView, "Freehand never takes it on the way")
        }
        func exitOwner(_ owner: EmbeddedTerminal) async {
            owner.view.send(txt: "quit\r")
            await waitFor("A exits") { controller.entry(owner.id) == nil }
        }
        func endShell(_ shell: WorkspaceTerminalView, _ id: UInt64) async {
            shell.removeFromSuperview()
            shell.send(txt: "exit\r")
            await waitFor("shell removed") { controller.shells[id] == nil }
        }

        // Owner exit between the choice and attachment: the chosen shell stays in front, with the request.
        var (owner, shell, id) = try await prepare()
        let pid = shell.process.shellPid
        choose(owner, id)
        await exitOwner(owner)
        XCTAssertNil(controller.selectedID)
        XCTAssertNil(controller.exitReturn, "no History return")
        XCTAssertEqual(controller.shownShell, id)
        XCTAssertEqual(controller.shellInput, id)
        XCTAssertEqual(controller.focusRequest, id, "the one-time request survives for the standalone shell")
        XCTAssertNil(controller.shells[id]?.owner)
        XCTAssertTrue(window.firstResponder is NSTextView, "nothing took the keyboard meanwhile")
        let host = TerminalContainer(frame: .init(x: 0, y: 0, width: 400, height: 260))
        window.contentView?.addSubview(host)
        host.show(shell)
        XCTAssertTrue(window.firstResponder === shell, "the attached standalone shell takes the keyboard from search")
        XCTAssertNil(controller.focusRequest, "granted once")
        XCTAssertEqual(search.stringValue, "Same")
        XCTAssertTrue(controller.shells[id]?.view === shell)
        XCTAssertEqual(shell.process.shellPid, pid, "the same PTY")
        XCTAssertTrue(shell.process.running)
        XCTAssertTrue(other.view.process.running)
        host.detach()
        host.removeFromSuperview()
        await endShell(shell, id)
        XCTAssertNil(controller.shownShell)

        // Hidden again before attaching: the choice is withdrawn and History returns.
        (owner, shell, id) = try await prepare()
        choose(owner, id)
        controller.showShell(owner, visible: false)
        XCTAssertNil(controller.shellInput)
        XCTAssertNil(controller.focusRequest, "hiding withdraws the pending request")
        await exitOwner(owner)
        XCTAssertNil(controller.shownShell)
        XCTAssertEqual(controller.exitReturn?.session?.id, owner.id, "History returns")
        XCTAssertNil(controller.focusRequest)
        XCTAssertTrue(shell.process.running, "the shell keeps running on its own")
        window.contentView?.addSubview(shell)
        XCTAssertTrue(window.firstResponder is NSTextView, "a passive attachment never takes it from search")
        await endShell(shell, id)

        // B is still mounted. An explicit choice of B supersedes the shell immediately, without a reattachment.
        (owner, shell, id) = try await prepare()
        choose(owner, id)
        XCTAssertTrue(controller.choose(.conversation(next)))
        XCTAssertTrue(window.firstResponder === other.view)
        XCTAssertNil(controller.focusRequest)
        XCTAssertEqual(search.stringValue, "Same")

        // A passive switch also cancels the request but leaves search focused. A's exit is a background exit.
        XCTAssertTrue(window.makeFirstResponder(search))
        choose(owner, id)
        XCTAssertTrue(controller.select(next))
        XCTAssertTrue(window.firstResponder is NSTextView)
        XCTAssertNil(controller.focusRequest)
        await exitOwner(owner)
        XCTAssertEqual(controller.selectedID, next)
        XCTAssertNil(controller.shownShell)
        XCTAssertNil(controller.exitReturn)
        XCTAssertNil(controller.shellInput)
        XCTAssertTrue(window.firstResponder is NSTextView)
        await endShell(shell, id)

        // The chosen shell ends before its owner: nothing is kept, History returns.
        (owner, shell, id) = try await prepare()
        choose(owner, id)
        shell.send(txt: "exit\r")
        await waitFor("shell ended") { controller.shells[id]?.live == false }
        await exitOwner(owner)
        XCTAssertNil(controller.shownShell)
        XCTAssertNil(controller.focusRequest)
        XCTAssertEqual(controller.exitReturn?.session?.id, owner.id)
        XCTAssertNil(controller.shells[id], "an ended shell goes with its Freehand")
        XCTAssertTrue(window.firstResponder is NSTextView)

        // A background exit leaves a pending choice alone; the shell still takes the keyboard beside its Freehand.
        (owner, shell, id) = try await prepare()
        choose(owner, id)
        other.view.send(txt: "quit\r")
        await waitFor("B exits") { controller.entry(next) == nil }
        XCTAssertEqual(controller.selectedID, owner.id)
        XCTAssertEqual(controller.shellInput, id)
        XCTAssertEqual(controller.focusRequest, id)
        window.contentView?.addSubview(shell)
        XCTAssertTrue(window.firstResponder === shell)
        XCTAssertNil(controller.focusRequest)
        XCTAssertEqual(search.stringValue, "Same")
        shell.removeFromSuperview()
        owner.view.send(txt: "quit\r")
        shell.send(txt: "exit\r")
        await waitFor("all exited") { !controller.hasChild }
    }

    func testProjectTerminalLayoutAndShellValidation() throws {
        XCTAssertNil(ProjectSplit.width(available: 746, requested: nil))
        XCTAssertEqual(ProjectSplit.width(available: 1000, requested: nil), 400)
        XCTAssertEqual(ProjectSplit.width(available: 1000, requested: 20), 320)
        XCTAssertEqual(ProjectSplit.width(available: 1000, requested: 800), 573)
        XCTAssertNotNil(ProjectShell.loginShell())
        XCTAssertThrowsError(try ProjectShell.check(cwd: "/", expected: nil, shell: "/bin/zsh"))
        XCTAssertThrowsError(try ProjectShell.check(cwd: "/", expected: FolderIdentity(path: "/"), shell: "fake"))
    }
}

extension EmbeddedTerminalTests {
    @MainActor func testForegroundJobStopsOnEndAndQuitWithoutSignalingAnotherTerminal() async throws {
        for quit in [false, true] {
            let box = try Sandbox(script: echoingCLI)
            defer { box.remove() }
            let (controller, store, entry) = try await shellFixture(box)
            controller.killDelay = 0.25
            let view = try await launchShell(entry, controller, store)
            let pid = view.process.shellPid
            // The disposable child has a fixed lifetime even if cleanup fails.
            view.send(txt: "/bin/sh -c 'trap \"\" HUP TERM; echo $$ > \"$OUT_DIR/\(entry.id).job\"; exec /bin/sleep 10'\r")
            await waitFor("foreground job") { !box.contents(entry.id, "job").isEmpty }
            let job = try XCTUnwrap(pid_t(box.contents(entry.id, "job").trimmingCharacters(in: .whitespacesAndNewlines)))
            XCTAssertNotEqual(getpgid(job), getpgrp())
            XCTAssertEqual(getsid(job), pid)
            XCTAssertNil(ShellJob.foreground(shell: entry.view.process.shellPid, descriptor: view.process.childfd))
            XCTAssertEqual(ShellJob.foreground(shell: pid, descriptor: view.process.childfd), job)
            controller.showShell(entry, visible: false)
            var replies: [Bool] = []
            controller.replyToQuit = { replies.append($0) }
            if quit {
                XCTAssertEqual(controller.prepareToQuit { _ in true }, .terminateLater)
                await waitFor("quit drains") { replies == [true] }
            } else {
                let shellID = try XCTUnwrap(controller.shell(for: entry)?.id)
                controller.requestShellStop(shellID)
                controller.confirmShellStop(shellID)
                await waitFor("shell ended") { !view.process.running }
                XCTAssertTrue(entry.view.process.running)
                entry.view.send(txt: "quit\r")
            }
            await waitFor("job exited", timeout: 1) { kill(job, 0) == -1 && errno == ESRCH }
            await waitFor("reaped") { !controller.hasChild }
        }
    }
}

extension EmbeddedTerminalTests {
    @MainActor func testOutgoingPaneCannotReclaimStandaloneShellDuringTeardown() {
        let window = makeWindow()
        defer { window.close() }
        let outgoing = TerminalContainer(frame: window.contentLayoutRect)
        let standalone = TerminalContainer(frame: window.contentLayoutRect)
        window.contentView?.addSubview(outgoing)
        window.contentView?.addSubview(standalone)
        let shell = WorkspaceTerminalView(frame: window.contentLayoutRect)
        outgoing.show(shell)
        standalone.show(shell)
        window.makeFirstResponder(shell)
        // SwiftUI may update the old compact pane after mounting the new one.
        outgoing.show(shell)
        outgoing.detach()
        XCTAssertTrue(shell.superview === standalone)
        XCTAssertTrue(window.firstResponder === shell)
    }

    @MainActor func testFileDropTargetsOnlySelectedChatAndDoesNotSubmit() async throws {
        let box = try Sandbox(script: "printf '\\033[?2004h'\n" + echoingCLI)
        defer { box.remove() }
        let (owner, store, tab) = try await shellFixture(box)
        let shell = try await launchShell(tab, owner, store)
        let board = NSPasteboard.withUniqueName()
        let window = makeWindow()
        defer { board.releaseGlobally(); window.close() }
        let view = tab.view
        await waitFor("paste enabled") { view.terminalInputStateSnapshot()?.bracketedPasteMode == true }
        XCTAssertTrue(view.registeredDraggedTypes.contains(.fileURL))
        XCTAssertFalse(shell.registeredDraggedTypes.contains(.fileURL))
        XCTAssertTrue(board.writeObjects([NSURL(fileURLWithPath: "/tmp/a b.md"), NSURL(fileURLWithPath: "/tmp/pic.png")]))
        let drag = FileDrag(board, window: window)
        XCTAssertFalse(view.performDragOperation(drag), "detached view")
        window.contentView?.addSubview(view)
        window.contentView?.addSubview(shell)
        window.makeFirstResponder(shell)
        owner.select(nil)
        XCTAssertFalse(view.performDragOperation(drag), "stale target")
        XCTAssertTrue(owner.select(tab.id))
        drag.draggingSourceOperationMask = .move
        XCTAssertEqual(view.draggingEntered(drag), [])
        XCTAssertFalse(view.performDragOperation(drag))
        drag.draggingSourceOperationMask = .copy
        XCTAssertEqual(view.draggingEntered(drag), .copy)
        owner.requestStop(tab.id)
        XCTAssertFalse(view.performDragOperation(drag), "Stop confirmation started during the drag")
        owner.cancelStop()
        XCTAssertTrue(view.performDragOperation(drag))
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertNil(owner.shellInput)
        await waitFor("draft echo") { view.visibleRowsText(0..<8).joined().contains("pic.png") }
        XCTAssertEqual(box.contents(tab.id, "input"), "", "no Return sent")
        view.send(txt: "\r")
        await waitFor("submitted by test") { !box.contents(tab.id, "input").isEmpty }
        XCTAssertEqual(box.contents(tab.id, "input"), "\u{1b}[200~'/tmp/a b.md' \u{1b}[201~\u{1b}[200~'/tmp/pic.png' \u{1b}[201~\n")
        view.feed(text: "\u{1b}[?2004l")
        XCTAssertFalse(view.performDragOperation(drag), "do not type raw keys while paste is disabled")
        view.send(txt: "quit\r")
        shell.send(txt: "exit\r")
        await waitFor("both exit") { !owner.hasChild }
        XCTAssertFalse(view.performDragOperation(drag))
    }

    @MainActor func testShellMountCannotCaptureConversationPaste() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (owner, store, tab) = try await shellFixture(box)
        let shell = try await launchShell(tab, owner, store)
        XCTAssertTrue(owner.select(tab.id))
        let window = makeWindow()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); window.close() }
        let side = TerminalContainer(frame: .zero)
        window.contentView?.addSubview(tab.view)
        window.makeFirstResponder(tab.view)
        window.contentView?.addSubview(side)
        side.show(shell)
        XCTAssertTrue(window.firstResponder === tab.view)
        XCTAssertFalse(shell.bounds.isEmpty)
        shell.pasteboardOverride = board
        tab.view.pasteboardOverride = board
        board.clearContents()
        XCTAssertTrue(board.setString("only-prompt", forType: .string))
        shell.paste(self)
        tab.view.paste(self)
        await waitFor("prompt echo", timeout: 2) { tab.view.visibleRowsText(0..<8).joined().contains("only-prompt") }
        tab.view.send(txt: "\r")
        await waitFor("paste delivered") { !box.contents(tab.id, "input").isEmpty }
        XCTAssertEqual(box.contents(tab.id, "input"), "only-prompt\n")
        window.makeFirstResponder(shell)
        board.clearContents()
        XCTAssertTrue(board.setString("echo only-shell", forType: .string))
        tab.view.paste(self)
        shell.paste(self)
        await waitFor("shell echo", timeout: 2) { shell.visibleRowsText(0..<8).joined().contains("only-shell") }
        shell.send(txt: " > \"$OUT_DIR/\(tab.id).shell\"\r")
        await waitFor("shell paste", timeout: 2) { !box.contents(tab.id, "shell").isEmpty }
        XCTAssertEqual(box.contents(tab.id, "shell"), "only-shell\n")
        tab.view.send(txt: "quit\r")
        shell.send(txt: "exit\r")
        await waitFor("both exit") { !owner.hasChild }
    }
}

// MARK: Terminal comfort (FW-010)

extension EmbeddedTerminalTests {
    /// Both real PTYs as the controller creates them: a steady beam and no bell; SwiftTerm's default scrollback for
    /// Freehand and 5,000 lines for the shell; and one text size that resizes both running views in place. A
    /// throwaway defaults suite receives every size change, leaving app preferences untouched.
    @MainActor func testBothPTYsShareComfortDefaultsAndResizeInPlace() async throws {
        let box = try Sandbox(script: echoingCLI)
        defer { box.remove() }
        let (controller, store, entry) = try await shellFixture(box)
        let shell = try await launchShell(entry, controller, store)
        let name = "FreehandWorkspaceTests.TextSize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let size = ConversationTextSize(defaults: defaults)
        let views: [WorkspaceTerminalView] = [entry.view, shell]
        for view in views {
            XCTAssertEqual(view.terminalStateSnapshot().cursorStyle, .steadyBar)
            XCTAssertEqual(view.bellStyle, BellStyle.none)
            view.follow(size)
        }
        let pids = views.map(\.process.shellPid)
        let columns = views.map { $0.terminalStateSnapshot().dimensions.cols }

        entry.view.send(txt: "draft")
        for _ in 0..<4 { size.increase() }
        for (index, view) in views.enumerated() {
            XCTAssertEqual(view.font.pointSize, 18)
            XCTAssertTrue(view.process.running)
            XCTAssertEqual(view.process.shellPid, pids[index], "resizing never restarts the PTY")
            XCTAssertLessThan(view.terminalStateSnapshot().dimensions.cols, columns[index])
        }
        XCTAssertTrue(controller.selected?.view === entry.view)
        XCTAssertTrue(controller.shell(for: entry)?.view === shell)
        let grid = shell.terminalStateSnapshot().dimensions
        shell.send(txt: "stty size > \"$OUT_DIR/\(entry.id).size\"\r")
        await waitFor("shell size") { !box.contents(entry.id, "size").isEmpty }
        XCTAssertEqual(box.contents(entry.id, "size"), "\(grid.rows) \(grid.cols)\n", "the child sees the new grid")
        entry.view.send(txt: " kept\r")
        await waitFor("prompt draft") { !box.contents(entry.id, "input").isEmpty }
        XCTAssertEqual(box.contents(entry.id, "input"), "draft kept\n")
        size.reset()
        XCTAssertEqual(views.map(\.font.pointSize), [14, 14])
        XCTAssertEqual(views.map { $0.terminalStateSnapshot().dimensions.cols }, columns)

        // Draw 6,000 lines into each emulator (nothing is sent to the programs) and count what is kept.
        let lines = (1...6_000).map { "line \($0)" }.joined(separator: "\r\n") + "\r\n"
        for view in views { view.feed(text: lines) }
        func scrollback(_ view: WorkspaceTerminalView) -> Int {
            view.getBufferAsData(kind: .normal).filter { $0 == 10 }.count - view.terminalStateSnapshot().dimensions.rows
        }
        await waitFor("scrollback filled") { scrollback(entry.view) >= TerminalOptions.default.scrollback && scrollback(shell) >= 5_000 }
        XCTAssertEqual(scrollback(entry.view), TerminalOptions.default.scrollback, "Freehand keeps SwiftTerm's default")
        XCTAssertEqual(scrollback(shell), 5_000)

        entry.view.send(txt: "quit\r")
        shell.send(txt: "exit\r")
        await waitFor("both exit") { !controller.hasChild }
    }
}
