import AppKit
import XCTest
@testable import FreehandCore
@testable import FreehandWorkspace

/// Synthetic FREEHAND_HOME, two project folders (one also reachable through a symlink alias) and a `freehand` script.
private final class ProjectBox {
    let root: URL
    let home: FreehandHome
    /// Canonical project folder, as the sidebar passes it.
    let project: String
    /// A symbolic link to `project`.
    let alias: String
    let other: String
    let executable: String

    init(script: String) throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("freehand-new-session-tests-\(UUID().uuidString)")
        home = FreehandHome(path: root.appendingPathComponent("Freehand Home").path)
        let rawProject = root.appendingPathComponent("Client's Project").path
        let rawOther = root.appendingPathComponent("Other Project").path
        executable = root.appendingPathComponent("bin dir/freehand").path
        for folder in [home.sessionsPath, rawProject, rawOther, (executable as NSString).deletingLastPathComponent] {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        project = FolderPath.resolved(rawProject)!
        other = FolderPath.resolved(rawOther)!
        alias = root.appendingPathComponent("Project Alias").path
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: project)
        try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: URL(fileURLWithPath: executable))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
    }

    @discardableResult
    func session(_ id: String, cwd: String, interactive: Bool? = nil) throws -> LocalSession {
        try FileManager.default.createDirectory(atPath: home.sessionDirectory(id), withIntermediateDirectories: true)
        var fields: [String: Any] = ["id": id, "cwd": cwd, "title": "Synthetic \(id.suffix(6))"]
        if let interactive { fields["interactive"] = interactive }
        try JSONSerialization.data(withJSONObject: fields)
            .write(to: URL(fileURLWithPath: home.sessionDirectory(id) + "/session.json"))
        return try SessionDiscovery.load(home: home, id: id)
    }

    func newPlan(_ folder: String) throws -> NewSessionPlan {
        try NewSessionLauncher.prepare(folder: folder, home: home, executable: executable)
    }

    func file(_ name: String) -> String { root.appendingPathComponent(name).path }
    func contents(_ name: String) -> String { (try? String(contentsOfFile: file(name), encoding: .utf8)) ?? "" }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

private final class Log<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    func append(_ value: Value) { lock.lock(); stored.append(value); lock.unlock() }
    var values: [Value] { lock.lock(); defer { lock.unlock() }; return stored }
}

/// Tag is the session ID for a resume and "new" for a bare launch. Records input, echoes it, exits 7 on `quit`.
private let interactiveCLI = """
tag="${2:-new}"
printf 'started %s\\n' "$$" > "$OUT_DIR/$tag.started"
while IFS= read -r line; do
  printf '%s\\n' "$line" >> "$OUT_DIR/$tag.input"
  printf 'got %s\\n' "$line"
  [ "$line" = quit ] && exit 7
done
exit 0
"""

final class NewSessionTests: XCTestCase {
    private let ids = ["20261216-150000-aaaaaa", "20261216-150001-bbbbbb", "20261216-150002-cccccc", "20261216-150003-dddddd"]

    @MainActor private func waitFor(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    /// A hidden project's live new session, reached from Activity: the Stop and Quit confirmations name it by project,
    /// title and the distinction Activity shows, never by folder, and two such sessions are still told apart.
    @MainActor func testStopAndQuitConfirmationsNameNewSessionsWithoutPaths() async throws {
        let box = try ProjectBox(script: interactiveCLI)
        defer { box.remove() }
        _ = NSApplication.shared
        let config = URL(fileURLWithPath: box.home.path + "/config.json")
        try JSONSerialization.data(withJSONObject: ["web_projects": ["hidden": [box.project]]]).write(to: config)
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], storage: MemoryPinStorage())
        store.refresh()
        await waitFor("catalog") { store.phase == .ready }
        let controller = ResumeController()
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        controller.startNew(.init(folder: box.project, name: "Same", home: box.home), try box.newPlan(box.project))
        controller.startNew(.init(folder: box.other, name: "Same", home: box.home), try box.newPlan(box.other))
        await waitFor("both started") { controller.terminals.allSatisfy { $0.view.process.shellPid > 0 } }
        let hidden = try XCTUnwrap(controller.entry("new-1"))
        XCTAssertFalse(store.permitsShell(hidden), "its project is hidden")
        XCTAssertTrue(controller.choose(.conversation("new-1")))

        let names = controller.terminals.map(controller.confirmationName)
        XCTAssertEqual(names, ["the new session Same / New session (#1)", "the new session Same / New session (#2)"])
        controller.requestStop("new-1")
        let stop = controller.stopMessage(try XCTUnwrap(controller.stopConfirmation))
        XCTAssertTrue(stop.contains(names[0]), stop)
        controller.cancelStop()
        var quit = ""
        XCTAssertEqual(controller.prepareToQuit { entries in
            quit = controller.quitMessage(entries).title + "\n" + controller.quitMessage(entries).message
            return false
        }, .terminateCancel)
        XCTAssertTrue(quit.contains(names[0]) && quit.contains(names[1]), quit)
        XCTAssertFalse(quit.contains("tabs"), quit)
        for text in [stop, quit] {
            for path in [box.root.path, box.project, box.other, "Client's Project", "Other Project"] {
                XCTAssertFalse(text.contains(path), "\(path) in \(text)")
            }
        }

        var replies: [Bool] = []
        controller.replyToQuit = { replies.append($0) }
        XCTAssertEqual(controller.prepareToQuit { _ in true }, .terminateLater)
        await waitFor("both reaped") { replies == [true] }
    }

    /// Real PTY, real `/usr/bin/env -C`: bare `freehand` with no arguments in the confirmed folder, fresh environment,
    /// no input, a local tab ID that is not a session ID, and a refresh signal when it exits.
    @MainActor func testNewSessionRunsBareFreehandInTheConfirmedFolder() async throws {
        let box = try ProjectBox(script: """
        {
          printf 'pwd=%s\\n' "$PWD"
          printf 'phys=%s\\n' "$(pwd -P)"
          printf 'home=%s\\n' "$FREEHAND_HOME"
          printf 'term=%s\\n' "$TERM"
          printf 'program=%s\\n' "${TERM_PROGRAM-unset}"
          printf 'args=%s\\n' "$#"
          if [ -t 0 ] && [ -t 2 ]; then echo tty=yes; else echo tty=no; fi
          if read -t 1 line; then echo input=yes; else echo input=no; fi
        } > "$OUT_FILE"
        exit 0
        """)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        let checks = Log<String>()
        let executable = box.executable
        controller.prepareNew = { folder, home in
            checks.append(folder)
            return try NewSessionLauncher.prepare(folder: folder, home: home, executable: executable)
        }
        controller.prepare = { _, _ in XCTFail("no resume check"); throw CancellationError() }
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_FILE": box.file("out.txt"), "TERM": "dumb",
                                    "TERM_PROGRAM": "Apple_Terminal", "PWD": "/elsewhere"] }
        let window = makeWindow()
        controller.window = window
        let target = ResumeController.NewTarget(folder: box.project, name: "Client's Project", home: box.home)

        controller.requestNew(folder: box.project, name: "Client's Project", home: box.home)
        XCTAssertEqual(controller.phase, .checkingNew(target))
        XCTAssertFalse(controller.canSwitch)
        await controller.work?.value
        let pending = try XCTUnwrap(controller.newConfirmation, controller.error ?? "")
        XCTAssertEqual(pending.plan.embeddedArguments, ["-C", box.project, box.executable])
        XCTAssertTrue(controller.terminals.isEmpty, "nothing runs before confirmation")
        controller.cancelConfirmation()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertTrue(controller.terminals.isEmpty)

        controller.requestNew(folder: box.project, name: "Client's Project", home: box.home)
        await controller.work?.value
        controller.confirm()
        XCTAssertEqual(controller.phase, .launchingNew(target, pending.plan))
        XCTAssertFalse(window.styleMask.contains(.closable), "the window cannot close while a new session is launching")
        await controller.work?.value
        XCTAssertEqual(checks.values, [box.project, box.project, box.project], "checked, then checked again after confirmation")
        let entry = try XCTUnwrap(controller.selected)
        XCTAssertEqual(entry.id, "new-1")
        XCTAssertFalse(SessionID.isValid(entry.id), "the local tab ID can never be taken for a session ID")
        XCTAssertNil(entry.sessionID)
        XCTAssertTrue(entry.isNew)
        XCTAssertEqual(entry.cwd, box.project)
        XCTAssertEqual(controller.confirmationName(entry), "the new session Client's Project / New session")

        await waitFor("exit") { controller.terminals.isEmpty }
        XCTAssertNil(controller.exitFailure, "a clean exit is not an error")
        XCTAssertEqual(controller.exits, 1)
        XCTAssertEqual(controller.newSessionsEnded, 1, "the session list is refreshed when a new session ends")
        XCTAssertTrue(window.styleMask.contains(.closable))
        let lines = box.contents("out.txt").split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, ["pwd=\(box.project)", "phys=\(box.project)", "home=\(box.home.path)", "term=xterm-256color",
                               "program=unset", "args=0", "tty=yes", "input=no"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: box.project), [], "the app wrote nothing there")

        // Once it has exited, the folder is free again: a second new session gets its own tab and local ID.
        controller.requestNew(folder: box.project, name: "Client's Project", home: box.home)
        await controller.work?.value
        controller.confirm()
        await controller.work?.value
        XCTAssertEqual(controller.terminals.map(\.id), ["new-2"], "no ended tab is kept beside it")
        await waitFor("second exit") { controller.terminals.isEmpty }
    }

    /// A live new session reserves its folder (and aliases): no second new session and no embedded resume there,
    /// while existing tabs stay reachable and other folders are unaffected. Covers background-output marks,
    /// a pinned stop, release on exit and late callbacks after close.
    @MainActor func testNewSessionReservesItsFolderUntilExit() async throws {
        let box = try ProjectBox(script: interactiveCLI)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        let executable = box.executable
        let resumeChecks = Log<String>()
        let newChecks = Log<String>()
        controller.prepare = { session, home in
            resumeChecks.append(session.id)
            return try ResumeLauncher.prepare(session: session, home: home, executable: executable)
        }
        controller.prepareNew = { folder, home in
            newChecks.append(folder)
            return try NewSessionLauncher.prepare(folder: folder, home: home, executable: executable)
        }
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let window = makeWindow()
        controller.window = window

        let retained = try box.session(ids[0], cwd: box.project)
        let sameFolder = try box.session(ids[1], cwd: box.project)
        let viaAlias = try box.session(ids[2], cwd: box.alias)
        let elsewhere = try box.session(ids[3], cwd: box.other)

        // An existing resumed tab in the folder, opened before the new session.
        controller.start(.init(session: retained, home: box.home, destination: .embedded),
                         ResumePlan(sessionID: retained.id, cwd: box.project, executable: executable, freehandHome: box.home.path))
        await waitFor("resumed child") { box.contents(retained.id + ".started").hasPrefix("started") }
        let retainedView = try XCTUnwrap(controller.entry(retained.id)?.view)

        controller.requestNew(folder: box.project, name: "Client's Project", home: box.home)
        await controller.work?.value
        controller.confirm()
        await controller.work?.value
        let fresh = try XCTUnwrap(controller.entry("new-1"))
        let freshView = fresh.view
        await waitFor("new child") { box.contents("new.started").hasPrefix("started") }
        let freshPID = freshView.process.shellPid
        XCTAssertEqual(controller.selectedID, "new-1")
        XCTAssertEqual(newChecks.values.count, 2)
        XCTAssertTrue(controller.reservation(matching: .capture(box.alias))?.view === freshView,
                      "aliases resolve to the reserved folder")
        XCTAssertNil(controller.reservation(matching: .capture(box.other)))
        XCTAssertNil(controller.reservation(matching: .unresolved(box.alias)), "an alias needs its captured identity")

        // Duplicate new session, by path (at once) or alias (after the off-main capture): shows the live one, no
        // check, no second child.
        XCTAssertTrue(controller.select(retained.id))
        controller.requestNew(folder: box.project, name: "Client's Project", home: box.home)
        XCTAssertEqual(controller.selectedID, "new-1")
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertTrue(controller.select(retained.id))
        controller.requestNew(folder: box.alias, name: "Alias", home: box.home)
        await controller.work?.value
        XCTAssertEqual(controller.selectedID, "new-1")
        controller.startNew(.init(folder: box.project, name: "Direct", home: box.home), try box.newPlan(box.project))
        XCTAssertEqual(controller.terminals.map(\.id), [retained.id, "new-1"])
        XCTAssertEqual(newChecks.values.count, 2)
        XCTAssertEqual(controller.phase, .idle)

        // Other sessions in the folder (recorded by path or alias) cannot be resumed here meanwhile, not even directly.
        for session in [sameFolder, viaAlias] {
            controller.error = nil
            controller.request(session, home: box.home, destination: .embedded)
            await controller.work?.value
            XCTAssertEqual(controller.error, ResumeController.reservedRefusal(box.project), session.cwd)
            XCTAssertEqual(controller.phase, .idle)
            controller.start(.init(session: session, home: box.home, destination: .embedded),
                             ResumePlan(sessionID: session.id, cwd: session.cwd, executable: executable, freehandHome: box.home.path))
            XCTAssertNil(controller.entry(session.id), "no child for a session that may be the new one")
        }
        controller.error = nil
        XCTAssertTrue(resumeChecks.values.isEmpty, "refused before any check")

        // The retained tab is still shown on request; other folders are unaffected.
        controller.request(retained, home: box.home, destination: .embedded)
        XCTAssertEqual(controller.selectedID, retained.id)
        XCTAssertNil(controller.error)
        controller.request(elsewhere, home: box.home, destination: .embedded)
        await controller.work?.value
        XCTAssertNotNil(controller.confirmation, controller.error ?? "")
        controller.cancelConfirmation()
        XCTAssertEqual(resumeChecks.values, [elsewhere.id])

        // Background output marks the new tab; showing it clears the mark; output while shown never marks it.
        XCTAssertEqual(controller.selectedID, retained.id)
        XCTAssertFalse(controller.entry("new-1")!.unseenOutput)
        XCTAssertTrue(freshView.activity.isArmed)
        XCTAssertFalse(retainedView.activity.isArmed, "the shown tab is not watched")
        freshView.send(txt: "hello\r")
        await waitFor("background output mark") { controller.entry("new-1")?.unseenOutput == true }
        XCTAssertFalse(freshView.activity.isArmed, "one notification per arming")
        XCTAssertFalse(controller.entry(retained.id)!.unseenOutput)
        XCTAssertEqual(controller.selectedID, retained.id, "output never changes the selection")
        XCTAssertTrue(controller.select("new-1"))
        XCTAssertFalse(controller.entry("new-1")!.unseenOutput, "showing the tab clears its mark")
        XCTAssertFalse(freshView.activity.isArmed)
        XCTAssertTrue(retainedView.activity.isArmed)
        freshView.send(txt: "while shown\r")
        await waitFor("input") { box.contents("new.input") == "hello\nwhile shown\n" }
        // Even a late notification of the current generation for the shown tab does nothing.
        controller.noteOutput(freshView, generation: freshView.activity.generation)
        XCTAssertFalse(controller.entry("new-1")!.unseenOutput)

        // Stop… is pinned to the new tab; the resumed child keeps running.
        controller.requestStop("new-1")
        XCTAssertEqual(controller.stopConfirmation, "new-1")
        controller.confirmStop("new-1")
        await waitFor("new session stopped") { controller.entry("new-1") == nil }
        XCTAssertNil(controller.exitFailure, "a confirmed stop is not an error")
        XCTAssertEqual(kill(freshPID, 0), -1, "the stopped child was reaped")
        XCTAssertEqual(controller.newSessionsEnded, 1)
        XCTAssertEqual(controller.entry(retained.id)?.state, .running)
        XCTAssertEqual(controller.terminals.map(\.id), [retained.id], "the ended tab is removed at once")
        XCTAssertNil(controller.selectedID, "the shown tab returns to History")
        XCTAssertEqual(controller.exitReturn?.tab, "new-1")

        // Its callbacks were dropped with it; late ones change nothing.
        freshView.onExit?(0)
        controller.noteOutput(freshView, generation: freshView.activity.generation)
        XCTAssertFalse(freshView.activity.isArmed)
        XCTAssertEqual(controller.terminals.map(\.id), [retained.id])
        XCTAssertEqual(controller.newSessionsEnded, 1)

        // The reservation ends with the child: the other sessions can be resumed now.
        XCTAssertNil(controller.reservation(matching: .capture(box.project)))
        XCTAssertTrue(controller.select(retained.id))
        controller.request(viaAlias, home: box.home, destination: .embedded)
        await controller.work?.value
        XCTAssertNotNil(controller.confirmation, controller.error ?? "")
        controller.cancelConfirmation()

        retainedView.send(txt: "quit\r")
        await waitFor("resumed exit") { controller.terminals.isEmpty }
        XCTAssertTrue(window.styleMask.contains(.closable))
    }

    /// The store keeps pins in the injected storage under its FREEHAND_HOME, merges a pinned alias with the
    /// sessions recorded there, and keeps a missing pin visible until it is unpinned.
    @MainActor func testSessionStorePinsWithInjectedStorage() async throws {
        let box = try ProjectBox(script: "exit 0")
        defer { box.remove() }
        let storage = MemoryPinStorage()
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent", storage: storage)
        try box.session(ids[0], cwd: box.alias)
        let gone = box.root.path + "/gone"
        await store.pin(box.alias).value
        await store.pin(gone).value
        await store.pin(box.project).value
        XCTAssertEqual(store.pinned, [box.project, gone])
        XCTAssertEqual(store.missingPins, [gone])

        store.refresh()
        await waitFor("sessions") { store.phase == .ready }
        let entries = ProjectCatalog.entries(sessions: store.sessions, pinned: store.pinned, canonical: store.canonical,
                                             missing: store.missingPins, matching: "")
        XCTAssertEqual(entries.map(\.folder), [box.project, gone])
        XCTAssertEqual(entries[0].sessions.map(\.id), [ids[0]], "a session recorded through the alias joins the pinned folder")
        XCTAssertTrue(entries[1].missing)

        store.unpin(gone)
        XCTAssertTrue(store.missingPins.isEmpty)
        XCTAssertEqual(storage.values, [ProjectPins.keyPrefix + box.home.path: [box.project]])
        XCTAssertEqual(SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent", storage: storage).pinned,
                       [box.project])
        XCTAssertTrue(SessionStore(environment: ["FREEHAND_HOME": box.root.path], userHome: "/nonexistent", storage: storage)
            .pinned.isEmpty, "another FREEHAND_HOME has its own pins")
    }

    /// A discovered project whose folder no longer exists, pinned after the Refresh that listed it, is flagged missing
    /// at once (no New Session…), and the flag clears once the folder exists again and the list is refreshed.
    @MainActor func testPinningAMissingDiscoveredFolderAfterRefreshFlagsItAtOnce() async throws {
        let box = try ProjectBox(script: "exit 0")
        defer { box.remove() }
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        let gone = box.root.path + "/deleted project"
        try box.session(ids[0], cwd: gone + "/")
        store.refresh()
        await waitFor("sessions") { store.phase == .ready }
        let discovered = try XCTUnwrap(store.projects(matching: "").first)
        XCTAssertEqual(discovered.folder, gone)
        XCTAssertFalse(discovered.isPinned || discovered.missing)
        XCTAssertTrue(store.folders.contains(gone), "the refresh captured the session's folder")

        await store.pin(discovered.folder).value
        XCTAssertEqual(store.pinned, [gone])
        XCTAssertEqual(store.missingPins, [gone], "flagged without another Refresh")
        let pinned = store.projects(matching: "")
        XCTAssertEqual(pinned.count, 1)
        XCTAssertTrue(pinned[0].isPinned && pinned[0].missing)
        XCTAssertEqual(pinned[0].sessions.map(\.id), [ids[0]])

        try FileManager.default.createDirectory(atPath: gone, withIntermediateDirectories: false)
        store.refresh()
        await waitFor("refresh") { store.phase == .ready }
        XCTAssertTrue(store.missingPins.isEmpty)
        XCTAssertEqual(store.projects(matching: "").map(\.missing), [false])
    }

    /// Folder resolution never runs on the main actor: while a capture is stalled (as on an unresponsive volume), the
    /// app stays responsive, nothing is pinned or launched yet, and a quit drops the pending request. A pin finishing
    /// while an older Refresh is still running keeps its capture when that Refresh lands.
    @MainActor func testStalledFolderCapturesDoNotBlockTheMainActor() async throws {
        let box = try ProjectBox(script: "exit 0")
        defer { box.remove() }
        let gate = DispatchSemaphore(value: 0)

        // Controller: new-session and resume requests capture the folder off the main actor before any check.
        let controller = ResumeController()
        let captures = Log<String>()
        let checks = Log<String>()
        let executable = box.executable
        controller.captureFolder = { path in
            captures.append(path)
            gate.wait()
            return .capture(path)
        }
        controller.prepareNew = { folder, home in
            checks.append(folder)
            return try NewSessionLauncher.prepare(folder: folder, home: home, executable: executable)
        }
        controller.prepare = { session, home in
            checks.append(session.id)
            return try ResumeLauncher.prepare(session: session, home: home, executable: executable)
        }
        let session = try box.session(ids[0], cwd: box.other)
        controller.requestNew(folder: box.project, name: "Client's Project", home: box.home)
        XCTAssertEqual(controller.phase, .checkingNew(.init(folder: box.project, name: "Client's Project", home: box.home)))
        await waitFor("capture") { captures.values.count == 1 }
        XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child"); return false }, .terminateNow,
                       "the main actor answers while the capture is stalled")
        gate.signal()
        await controller.work?.value
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.newConfirmation)

        controller.request(session, home: box.home, destination: .embedded)
        await waitFor("resume capture") { captures.values.count == 2 }
        XCTAssertTrue(checks.values.isEmpty, "no check runs before the folder is captured and compared")
        XCTAssertTrue(controller.isBusy)
        gate.signal()
        await controller.work?.value
        XCTAssertNotNil(controller.confirmation, controller.error ?? "")
        XCTAssertEqual(checks.values, [session.id])
        controller.cancelConfirmation()

        // Store: Refresh and pin captures run off the main actor and merge by start order.
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        let storeCaptures = Log<[String]>()
        store.captureFolders = { paths, stamp in
            storeCaptures.append(paths)
            if storeCaptures.values.count == 1 { gate.wait() }  // only the Refresh stalls
            return FolderSnapshot.capture(paths, stamp: stamp)
        }
        store.refresh()
        await waitFor("refresh capture") { storeCaptures.values.count == 1 }
        let gone = box.root.path + "/gone"
        await store.pin(gone).value
        XCTAssertEqual(store.pinned, [gone])
        XCTAssertEqual(store.missingPins, [gone])
        XCTAssertEqual(store.phase, .loading, "the Refresh is still stalled")
        gate.signal()
        await waitFor("refresh") { store.phase == .ready }
        XCTAssertEqual(store.sessions.map(\.id), [session.id])
        XCTAssertEqual(store.missingPins, [gone], "the newer pin capture survives the older Refresh")
        XCTAssertEqual(store.folder(box.other), box.other)
    }

    /// Regression: pins start first, a Refresh starts second and waits, the pins commit first and the Refresh commits
    /// last. The Refresh snapshot has neither pin, yet each keeps its own capture (folder identity, missing state) and
    /// pin order, while a capture of an unpinned path (the alias the first pin was made through) is not kept.
    @MainActor func testPinsCommittedDuringAnOlderRefreshKeepTheirCaptures() async throws {
        let box = try ProjectBox(script: "exit 0")
        defer { box.remove() }
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        // Stamps are taken synchronously in call order: pin alias 1, pin gone 2, refresh 3.
        let gates: [UInt64: DispatchSemaphore] = [1: DispatchSemaphore(value: 0), 2: DispatchSemaphore(value: 0),
                                                  3: DispatchSemaphore(value: 0)]
        let entered = Log<UInt64>()
        store.captureFolders = { paths, stamp in
            entered.append(stamp)
            gates[stamp]?.wait()
            return FolderSnapshot.capture(paths, stamp: stamp)
        }
        let gone = box.root.path + "/gone"
        let pinAlias = store.pin(box.alias)
        let pinGone = store.pin(gone)
        store.refresh()
        await waitFor("all captures waiting") { Set(entered.values) == [1, 2, 3] }

        gates[1]!.signal()
        await pinAlias.value
        gates[2]!.signal()
        await pinGone.value
        XCTAssertEqual(store.pinned, [box.project, gone])
        XCTAssertEqual(store.phase, .loading, "the Refresh is still waiting")
        let identity = try XCTUnwrap(FolderIdentity(path: box.project))
        XCTAssertEqual(store.info(box.project).identity, identity)
        XCTAssertEqual(store.missingPins, [gone])

        gates[3]!.signal()
        await waitFor("refresh") { store.phase == .ready }
        XCTAssertEqual(store.pinned, [box.project, gone], "pin order is unchanged")
        XCTAssertEqual(store.info(box.project).identity, identity, "the pin's folder identity survives the Refresh")
        XCTAssertEqual(store.folder(box.project), box.project)
        XCTAssertTrue(store.folders.isMissing(gone), "the pin's missing state survives the Refresh")
        XCTAssertEqual(store.missingPins, [gone])
        XCTAssertFalse(store.folders.contains(box.alias), "captures of unpinned paths are not carried over")
        let projects = store.projects(matching: "")
        XCTAssertEqual(projects.map(\.folder), [box.project, gone])
        XCTAssertEqual(projects.map(\.missing), [false, true])
    }

    /// Regression: a new session starts in pinned folder A; A is renamed and its old path replaced by a link to an
    /// unrelated folder B; then the list is refreshed. B must not show A's tab or reservation, B's sessions stay
    /// resumable, and B's New Session… starts a new launch confirmation, exactly as the controller decides. Sessions
    /// recorded at A's launch path, and the renamed folder itself, stay reserved.
    ///
    /// Round 2, F3: the tab has also found the session it created in A. After the move that session is grouped under B,
    /// but launch-folder membership applies to it as to the tab: under B its row shows no terminal status, does not open
    /// the tab, does not replace a placeholder and is not followed as the shown tab's match; in the renamed folder the tab
    /// keeps its placeholder and its own row lookup.
    @MainActor func testRenamedAndRetargetedLaunchFolderDoesNotMoveTheNewSession() async throws {
        let box = try ProjectBox(script: interactiveCLI)
        defer { box.remove() }
        _ = NSApplication.shared
        let fm = FileManager.default
        let controller = ResumeController()
        let executable = box.executable
        let checks = Log<String>()
        controller.prepareNew = { folder, home in
            checks.append(folder)
            return try NewSessionLauncher.prepare(folder: folder, home: home, executable: executable)
        }
        controller.prepare = { session, home in
            checks.append(session.id)
            return try ResumeLauncher.prepare(session: session, home: home, executable: executable)
        }
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        controller.sessionSyncInterval = 0.02
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        await store.pin(box.project).value
        controller.startNew(.init(folder: box.project, name: "Client's Project", home: box.home), try box.newPlan(box.project),
                            known: [])
        await waitFor("new child") { box.contents("new.started").hasPrefix("started") }
        let fresh = try XCTUnwrap(controller.entry("new-1"))
        XCTAssertTrue(fresh.isNewSession(in: store.info(box.project)), "listed under its pinned folder")

        // The session the tab created in A, found while it runs: in A it is the tab's row.
        let created = try box.session(ids[2], cwd: box.project, interactive: true)
        await waitFor("found") { controller.entry("new-1")?.discovered?.id == created.id }
        store.refresh()
        await waitFor("refresh") { store.phase == .ready }
        func newTabs(in info: FolderInfo) -> [EmbeddedTerminal] {
            NewSessionRows.tabs(controller.terminals, in: info, isHidden: { store.hides($0) })
        }
        let infoA = store.info(box.project)
        let projectA = try XCTUnwrap(store.projects(matching: "").first { $0.folder == box.project })
        let rowsA = NewSessionRows.split(tabs: newTabs(in: infoA), sessions: projectA.sessions, listing: store.listing)
        XCTAssertEqual(rowsA.top.map { $0.session?.id }, [created.id], "promoted over the placeholder in A")
        XCTAssertEqual(controller.tab(forSession: created.id, in: infoA)?.id, "new-1")
        let foundTab = try XCTUnwrap(controller.entry("new-1"))
        XCTAssertEqual(NewSessionSelection.shown(foundTab, in: store.listing),
                       NewSessionSelection.Shown(tab: "new-1", found: created.ref))

        let renamed = box.project + " (renamed)"
        try fm.moveItem(atPath: box.project, toPath: renamed)
        try fm.createSymbolicLink(atPath: box.project, withDestinationPath: box.other)
        let inOther = try box.session(ids[0], cwd: box.other)
        let atLaunchPath = try box.session(ids[1], cwd: box.project)
        store.refresh()
        await waitFor("refresh") { store.phase == .ready }

        // The old path now groups with B in the catalog, but the tab and its reservation do not follow it there.
        XCTAssertEqual(store.folder(box.project), box.other)
        let projectB = try XCTUnwrap(store.projects(matching: "").first { $0.folder == box.other })
        XCTAssertEqual(Set(projectB.sessions.map(\.id)), [inOther.id, atLaunchPath.id, created.id])
        let infoB = store.info(projectB.folder)
        XCTAssertFalse(fresh.isNewSession(in: infoB), "no New session row under the unrelated folder")

        // Nor does its found session's row: under B it is a plain saved row (no status, opens its history, not the tab),
        // it is not promoted, and the shown tab's match is not followed into B.
        let tab = try XCTUnwrap(controller.entry("new-1"))
        XCTAssertEqual(tab.discovered?.id, created.id, "still the tab's found session")
        XCTAssertNil(controller.tab(forSession: created.id, in: infoB))
        XCTAssertNil(controller.tab(forSession: created.id, in: store.projectInfo(created.cwd)), "as a selection looks it up")
        let listing = store.listing
        XCTAssertFalse(listing.lists(created.id, under: tab))
        let rowsB = NewSessionRows.split(tabs: newTabs(in: infoB), sessions: projectB.sessions, listing: listing)
        XCTAssertTrue(rowsB.top.isEmpty)
        XCTAssertEqual(Set(rowsB.rest.map(\.id)), [inOther.id, atLaunchPath.id, created.id])
        XCTAssertEqual(NewSessionSelection.shown(tab, in: listing), NewSessionSelection.Shown(tab: "new-1"))
        // In the renamed launch folder (same device and inode) the tab keeps its placeholder and its row lookup.
        let infoRenamed = FolderInfo.capture(renamed)
        let rowsRenamed = NewSessionRows.split(tabs: newTabs(in: infoRenamed), sessions: [], listing: listing)
        XCTAssertEqual(rowsRenamed.top.map(\.tab.id), ["new-1"])
        XCTAssertNil(rowsRenamed.top.first?.session, "a placeholder, since B's row is not this tab's")
        XCTAssertEqual(controller.tab(forSession: created.id, in: infoRenamed)?.id, "new-1")
        XCTAssertNil(controller.reservation(matching: infoB), "B's header offers New Session…, not Show New Session")
        XCTAssertNil(controller.reservation(matching: store.info(inOther.cwd)), "Resume Here stays available in B")
        XCTAssertTrue(controller.reservation(matching: store.info(atLaunchPath.cwd))?.id == "new-1",
                      "a session recorded at the launch path may be the new one")
        XCTAssertTrue(controller.reservation(matching: .capture(renamed))?.id == "new-1",
                      "the renamed folder is still the launch folder by device and inode")

        // The controller agrees: B gets a new launch confirmation and a resume confirmation; the launch path is refused.
        controller.requestNew(folder: projectB.folder, name: projectB.name, home: box.home)
        await controller.work?.value
        XCTAssertEqual(controller.newConfirmation?.plan.cwd, box.other, controller.error ?? "")
        controller.cancelConfirmation()
        controller.request(inOther, home: box.home, destination: .embedded)
        await controller.work?.value
        XCTAssertNotNil(controller.confirmation, controller.error ?? "")
        controller.cancelConfirmation()
        controller.request(atLaunchPath, home: box.home, destination: .embedded)
        await controller.work?.value
        XCTAssertEqual(controller.error, ResumeController.reservedRefusal(box.project))
        controller.error = nil
        XCTAssertEqual(checks.values, [box.other, inOther.id], "the reserved session was refused before any check")
        XCTAssertEqual(controller.terminals.map(\.id), ["new-1"])

        fresh.view.send(txt: "quit\r")
        await waitFor("exit") { controller.terminals.isEmpty }
    }

    /// Background output from tab A whose notification is still queued when A is shown and hidden again (without
    /// further output) is discarded; a notification pending across an unrelated tab update still marks A.
    @MainActor func testOutputNotificationFromBeforeTheTabWasShownIsDiscarded() async throws {
        let box = try ProjectBox(script: interactiveCLI)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        controller.killDelay = 0.5
        controller.startNew(.init(folder: box.project, name: "A", home: box.home), try box.newPlan(box.project))
        controller.startNew(.init(folder: box.other, name: "B", home: box.home), try box.newPlan(box.other))
        XCTAssertEqual(controller.terminals.map(\.id), ["new-1", "new-2"])
        XCTAssertEqual(controller.selectedID, "new-2")
        let viewA = try XCTUnwrap(controller.entry("new-1")?.view)
        func markedA() -> Bool { controller.entry("new-1")?.unseenOutput == true }

        // Output arrives in A; its main-thread notification is queued (simulated by firing directly).
        let stale = try XCTUnwrap(viewA.activity.fire(), "a background tab is armed")
        XCTAssertTrue(controller.select("new-1"))
        XCTAssertTrue(controller.select("new-2"))
        XCTAssertTrue(viewA.activity.isArmed, "hidden again, A is watched again")
        controller.noteOutput(viewA, generation: stale)
        XCTAssertFalse(markedA(), "output from before A was shown does not mark it")

        // Re-arming by unrelated tab updates (B stopping) keeps the generation, so a pending notification still counts.
        let pending = try XCTUnwrap(viewA.activity.fire())
        controller.requestStop("new-2")
        controller.confirmStop("new-2")
        XCTAssertEqual(controller.entry("new-2")?.state, .stopping)
        await waitFor("B ended") { controller.entry("new-2") == nil }
        controller.noteOutput(viewA, generation: pending)
        XCTAssertTrue(markedA(), "an unrelated tab update does not discard A's notification")

        // Showing A clears the mark; its lifetime ending invalidates anything still queued.
        XCTAssertTrue(controller.select("new-1"))
        XCTAssertFalse(markedA())
        XCTAssertTrue(controller.select(nil))
        let late = try XCTUnwrap(viewA.activity.fire())
        viewA.send(txt: "quit\r")
        await waitFor("A ended") { controller.entry("new-1") == nil }
        controller.noteOutput(viewA, generation: late)
        XCTAssertFalse(markedA())
        XCTAssertTrue(controller.terminals.isEmpty, "a late notification never brings an ended tab back")
    }

    /// The folder is checked again after confirmation: a replaced folder or one turned into a link launches nothing.
    @MainActor func testChangedFolderAfterConfirmationLaunchesNothing() async throws {
        let box = try ProjectBox(script: "touch \"$OUT_DIR/ran\"")
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        let executable = box.executable
        controller.prepareNew = { try NewSessionLauncher.prepare(folder: $0, home: $1, executable: executable) }
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let fm = FileManager.default

        let changes: [(String, () throws -> Void)] = [
            ("changed after confirmation", {
                try fm.moveItem(atPath: box.project, toPath: box.project + " (old)")
                try fm.createDirectory(atPath: box.project, withIntermediateDirectories: false)
            }),
            ("now resolves to", {
                try fm.removeItem(atPath: box.project)
                try fm.createSymbolicLink(atPath: box.project, withDestinationPath: box.other)
            }),
            ("missing or not a folder", { try fm.removeItem(atPath: box.project) })
        ]
        for (expected, change) in changes {
            // Start each case from a real folder at the confirmed path.
            if (try? fm.destinationOfSymbolicLink(atPath: box.project)) != nil { try fm.removeItem(atPath: box.project) }
            if !fm.fileExists(atPath: box.project) { try fm.createDirectory(atPath: box.project, withIntermediateDirectories: false) }
            controller.error = nil
            controller.requestNew(folder: box.project, name: "Client's Project", home: box.home)
            await controller.work?.value
            XCTAssertNotNil(controller.newConfirmation, controller.error ?? "")
            try change()
            controller.confirm()
            await controller.work?.value
            XCTAssertEqual(controller.phase, .idle)
            XCTAssertTrue(controller.error?.contains(expected) == true, controller.error ?? "no error")
            XCTAssertTrue(controller.terminals.isEmpty, expected)
        }
        XCTAssertFalse(fm.fileExists(atPath: box.file("ran")), "freehand never ran")
    }

    /// Quit lists the new session with the resumed one, drops a pending new-session check, starts nothing while
    /// draining, and answers once after both children are reaped.
    @MainActor func testQuitStopsNewSessionsAndDropsPendingRequests() async throws {
        let box = try ProjectBox(script: """
        tag="${2:-new}"
        printf 'started\\n' > "$OUT_DIR/$tag.started"
        exec /bin/sleep 30
        """)
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        let replies = Log<Bool>()
        let gate = DispatchSemaphore(value: 0)
        let checks = Log<String>()
        controller.replyToQuit = { replies.append($0) }
        controller.killDelay = 0.5
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let window = makeWindow()
        controller.window = window

        let resumed = try box.session(ids[0], cwd: box.other)
        controller.start(.init(session: resumed, home: box.home, destination: .embedded),
                         ResumePlan(sessionID: resumed.id, cwd: box.other, executable: box.executable, freehandHome: box.home.path))
        controller.startNew(.init(folder: box.project, name: "Client's Project", home: box.home), try box.newPlan(box.project))
        await waitFor("both started") {
            box.contents(resumed.id + ".started") == "started\n" && box.contents("new.started") == "started\n"
        }
        let pids = controller.terminals.map { $0.view.process.shellPid }
        XCTAssertEqual(controller.terminals.map(\.id), [resumed.id, "new-1"])

        let plan = try box.newPlan(box.other)
        controller.prepareNew = { [plan] folder, _ in
            checks.append(folder)
            gate.wait()
            return plan
        }
        controller.requestNew(folder: box.other, name: "Other", home: box.home)
        XCTAssertTrue(controller.isBusy)
        await waitFor("check") { checks.values.count == 1 }  // held in the check, after the folder capture
        let asked = Log<[String]>()
        XCTAssertEqual(controller.prepareToQuit { entries in
            asked.append(entries.map(controller.confirmationName))
            asked.append([controller.quitMessage(entries).message])
            return entries.map(\.id) == [resumed.id, "new-1"]
        }, .terminateLater)
        XCTAssertEqual(asked.values.first, ["session \(resumed.id)", "the new session Client's Project / New session"])
        XCTAssertFalse(asked.values.joined().contains { $0.contains(box.root.path) }, "no folder in the Quit confirmation")
        XCTAssertEqual(controller.phase, .idle, "the pending new-session check was dropped")
        XCTAssertEqual(controller.terminals.map(\.state), [.stopping, .stopping])

        // Check refusal before yielding: either child can be reaped as soon as the main actor runs again.
        let pendingCheck = controller.work
        XCTAssertTrue(controller.quitPending)
        controller.requestNew(folder: box.other, name: "Other", home: box.home)
        XCTAssertEqual(controller.phase, .idle)
        controller.startNew(.init(folder: box.other, name: "Other", home: box.home), plan)
        controller.confirm()
        XCTAssertEqual(controller.terminals.map(\.id), [resumed.id, "new-1"], "nothing starts while a quit drains")

        gate.signal()
        await pendingCheck?.value
        XCTAssertEqual(controller.phase, .idle, "the late check must not reopen the request")
        XCTAssertNil(controller.newConfirmation)

        await waitFor("both reaped") { !controller.hasChild }
        XCTAssertEqual(replies.values, [true])
        XCTAssertTrue(pids.allSatisfy { kill($0, 0) == -1 })
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertEqual(controller.newSessionsEnded, 1)
    }
}

extension NewSessionTests {
    @MainActor func testFreshTabShellKeepsLaunchFolderAndIgnoresInferredSessionID() async throws {
        _ = NSApplication.shared
        let box = try ProjectBox(script: interactiveCLI)
        defer { box.remove() }
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], storage: MemoryPinStorage())
        store.refresh()
        await waitFor("catalog") { store.phase == .ready }
        let controller = ResumeController()
        controller.sessionSyncInterval = 0.05
        controller.loginShell = { "/bin/zsh" }
        controller.environment = { ["PATH": "/usr/bin:/bin", "HOME": box.root.path, "ZDOTDIR": box.root.path,
                                    "HISTFILE": "/dev/null", "OUT_DIR": box.root.path] }
        controller.startNew(.init(folder: box.project, name: "Disposable", home: box.home), try box.newPlan(box.project), known: [])
        await waitFor("new session started") { !box.contents("new.started").isEmpty }
        let owner = try XCTUnwrap(controller.selected)
        controller.openShell(owner, store: store)
        await waitFor("preflight") { controller.shellCheck == nil }
        let shell = try XCTUnwrap(controller.shell(for: owner)?.view)
        shell.send(txt: "pwd -P > \"$OUT_DIR/shell.cwd\"\r")
        await waitFor("original cwd") { box.contents("shell.cwd") == box.project + "\n" }
        let saved = try box.session(ids[0], cwd: box.project, interactive: true)
        await waitFor("discovered") { controller.selected?.shownSessionID == saved.id }
        let discovered = try XCTUnwrap(controller.selected)
        XCTAssertTrue(controller.shell(for: discovered)?.view === shell)
        XCTAssertEqual(controller.reservation(matching: .capture(box.alias))?.id, owner.id)
        XCTAssertEqual(controller.terminals.count, 1)
        controller.replyToQuit = { XCTAssertTrue($0) }
        XCTAssertEqual(controller.prepareToQuit { $0.count == 1 }, .terminateLater)
        await waitFor("both reaped") { !controller.hasChild }
        XCTAssertFalse(shell.process.running)
    }
}
