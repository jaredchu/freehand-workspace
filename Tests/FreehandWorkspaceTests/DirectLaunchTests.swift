import AppKit
import XCTest
@testable import FreehandCore
@testable import FreehandWorkspace

private final class Log<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    func append(_ value: Value) { lock.lock(); stored.append(value); lock.unlock() }
    var values: [Value] { lock.lock(); defer { lock.unlock() }; return stored }
}

/// Disposable FREEHAND_HOME, project folder and a synthetic `freehand` that records its argument count, then waits
/// for one input line. Never the user's settings or sessions.
private final class LaunchBox {
    let root: URL
    let home: FreehandHome
    /// Canonical project folder, as the sidebar passes it.
    let project: String
    let executable: String

    init() throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("freehand-direct-launch-tests-\(UUID().uuidString)")
        home = FreehandHome(path: root.appendingPathComponent("Freehand Home").path)
        let raw = root.appendingPathComponent("Project").path
        executable = root.appendingPathComponent("bin dir/freehand").path
        for folder in [home.sessionsPath, raw, (executable as NSString).deletingLastPathComponent] {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        project = try XCTUnwrap(FolderPath.resolved(raw))
        let script = "#!/bin/sh\nprintf '%s\\n' \"$#\" >> \"$OUT_DIR/ran\"\nIFS= read -r line\nexit 0\n"
        try Data(script.utf8).write(to: URL(fileURLWithPath: executable))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
    }

    /// One line per started child: its argument count.
    var ran: [String] {
        let text = (try? String(contentsOfFile: root.appendingPathComponent("ran").path, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    func session(_ id: String, cwd: String) throws -> LocalSession {
        try FileManager.default.createDirectory(atPath: home.sessionDirectory(id), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["id": id, "cwd": cwd])
            .write(to: URL(fileURLWithPath: home.sessionDirectory(id) + "/session.json"))
        return try SessionDiscovery.load(home: home, id: id)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// Explicit Resume Here, Resume in Terminal and New Session: no confirmation is waited for, yet the preflight and the
/// final re-check both run, failures and quits launch nothing, and duplicates never start a second child.
final class DirectLaunchTests: XCTestCase {
    private let id = "20261216-180000-aaaaaa"
    private let home = FreehandHome(path: "/nonexistent-freehand-direct/home")

    @MainActor private func waitFor(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Awaits the flow's main-actor steps until no further step was started (the re-check replaces `work`).
    @MainActor private func settle(_ controller: ResumeController) async {
        while true {
            let current = controller.work
            await current?.value
            if controller.work == current { return }
        }
    }

    private func synthetic(cwd: String = "/nonexistent-freehand-direct/app") -> LocalSession {
        LocalSession(id: id, cwd: cwd, project: "App", title: "Synthetic", interactive: true, lastActivity: nil,
                     directory: home.sessionDirectory(id))
    }

    private func plan(_ session: LocalSession, executable: String = "/bin/freehand", home: String? = nil) -> ResumePlan {
        ResumePlan(sessionID: session.id, cwd: session.cwd, executable: executable, freehandHome: home ?? self.home.path)
    }

    /// Real PTY: one click checks, re-checks and starts exactly one child; repeated clicks while checking are ignored,
    /// and later ones only show the tab (running or ended) without checking or restarting.
    @MainActor func testDirectEmbeddedResumeChecksTwiceAndStartsOnce() async throws {
        let box = try LaunchBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = ResumeController()
        let session = try box.session(id, cwd: box.project)
        let expected = plan(session, executable: box.executable, home: box.home.path)
        let checks = Log<Int>()
        controller.prepare = { _, _ in checks.append(1); return expected }
        controller.openTerminalApp = { _ in XCTFail("embedded only") }
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let target = ResumeController.Target(session: session, home: box.home, destination: .embedded)

        controller.launch(session, home: box.home, destination: .embedded)
        XCTAssertEqual(controller.phase, .checking(target))
        XCTAssertTrue(controller.terminals.isEmpty, "nothing starts before the checks")
        controller.launch(session, home: box.home, destination: .embedded)  // double click: ignored while checking
        controller.launch(session, home: box.home, destination: .terminalApp)  // ignored while checking
        await settle(controller)
        XCTAssertEqual(checks.values.count, 2, "preflight and final re-check")
        XCTAssertNil(controller.confirmation, "never left waiting for a confirmation")
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.error)
        XCTAssertEqual(controller.terminals.map(\.id), [id])
        XCTAssertEqual(controller.selectedID, id)
        let view = try XCTUnwrap(controller.entry(id)?.view)

        XCTAssertTrue(controller.select(nil))
        controller.launch(session, home: box.home, destination: .embedded)
        XCTAssertEqual(controller.selectedID, id, "an open session only shows its tab")
        XCTAssertEqual(checks.values.count, 2)
        XCTAssertEqual(controller.terminals.count, 1)

        await waitFor("started") { box.ran == ["2"] }  // --resume <id>
        view.send(txt: "done\r")
        await waitFor("exit") { controller.entry(id)?.ended != nil }
        XCTAssertTrue(controller.select(nil))
        controller.launch(session, home: box.home, destination: .embedded)
        XCTAssertEqual(controller.selectedID, id, "an ended tab is shown, not restarted")
        XCTAssertEqual(checks.values.count, 2)
        XCTAssertEqual(box.ran, ["2"], "exactly one child ran")
    }

    @MainActor func testDirectTerminalResumeOpensTerminalOnceAfterTheRecheck() async {
        let controller = ResumeController()
        let session = synthetic()
        let expected = plan(session)
        let checks = Log<Int>()
        let opened = Log<ResumePlan>()
        controller.prepare = { _, _ in checks.append(1); return expected }
        controller.openTerminalApp = { opened.append($0) }

        controller.launch(session, home: home, destination: .terminalApp)
        controller.launch(session, home: home, destination: .terminalApp)  // ignored while checking
        await settle(controller)
        XCTAssertEqual(checks.values.count, 2, "preflight and final re-check")
        XCTAssertEqual(opened.values, [expected], "opened exactly once")
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.confirmation)
        XCTAssertNil(controller.error)
        XCTAssertTrue(controller.terminals.isEmpty)
    }

    /// A preflight failure stops before the re-check; a re-check failure or change stops before launching. Each leaves
    /// an error to show inline and the controller idle and usable.
    @MainActor func testDirectLaunchFailuresLaunchNothing() async {
        let session = synthetic()
        for destination in [ResumeController.Destination.embedded, .terminalApp] {
            let controller = ResumeController()
            let checks = Log<Int>()
            let opened = Log<ResumePlan>()
            controller.openTerminalApp = { opened.append($0) }
            controller.prepare = { _, _ in checks.append(1); throw WorkspaceError.sessionBusy(session.id) }
            controller.launch(session, home: home, destination: destination)
            await settle(controller)
            XCTAssertEqual(checks.values.count, 1, "no re-check after a failed preflight")
            XCTAssertTrue(controller.error?.contains("running a turn") == true, controller.error ?? "")
            XCTAssertEqual(controller.phase, .idle)
            XCTAssertTrue(controller.canSwitch)

            // The re-check sees a different plan.
            controller.error = nil
            let plans = [plan(session), plan(session, executable: "/other/freehand")]
            let calls = Log<Int>()
            controller.prepare = { _, _ in calls.append(1); return plans[min(calls.values.count, 2) - 1] }
            controller.launch(session, home: home, destination: destination)
            await settle(controller)
            XCTAssertEqual(calls.values.count, 2)
            XCTAssertTrue(controller.error?.contains("changed after confirmation") == true, controller.error ?? "")
            XCTAssertEqual(controller.phase, .idle)
            XCTAssertTrue(controller.terminals.isEmpty)
            XCTAssertTrue(opened.values.isEmpty)
        }

        // New session: preflight failure, then a re-check failure.
        let controller = ResumeController()
        let checks = Log<Int>()
        controller.prepareNew = { folder, _ in checks.append(1); throw WorkspaceError.folderUnavailable(folder) }
        controller.launchNew(folder: "/nonexistent-freehand-direct/app", name: "App", home: home)
        await settle(controller)
        XCTAssertEqual(checks.values.count, 1)
        XCTAssertTrue(controller.error?.contains("missing or not a folder") == true, controller.error ?? "")
        XCTAssertTrue(controller.terminals.isEmpty)

        controller.error = nil
        let newPlan = NewSessionPlan(cwd: "/nonexistent-freehand-direct/app", executable: "/bin/freehand",
                                     freehandHome: home.path, folder: FolderIdentity(device: 1, inode: 1))
        let calls = Log<Int>()
        controller.prepareNew = { folder, _ in
            calls.append(1)
            if calls.values.count > 1 { throw WorkspaceError.folderUnavailable(folder) }
            return newPlan
        }
        controller.launchNew(folder: newPlan.cwd, name: "App", home: home)
        await settle(controller)
        XCTAssertEqual(calls.values.count, 2)
        XCTAssertNotNil(controller.error)
        XCTAssertNil(controller.newConfirmation)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertTrue(controller.terminals.isEmpty)
    }

    /// Quitting while the preflight or the final re-check of a direct launch is still running cancels it: nothing is
    /// opened or started afterwards, and no error is shown.
    @MainActor func testQuitCancelsADirectLaunchDuringEitherCheck() async {
        let session = synthetic()
        let cases: [(Int, ResumeController.Destination)] = [(1, .terminalApp), (2, .terminalApp), (1, .embedded), (2, .embedded)]
        for (holdAt, destination) in cases {
            let label = "check \(holdAt), \(destination)"
            let controller = ResumeController()
            let expected = plan(session)
            let calls = Log<Int>()
            let opened = Log<ResumePlan>()
            let replies = Log<Bool>()
            let gate = DispatchSemaphore(value: 0)
            controller.prepare = { _, _ in
                calls.append(1)
                if calls.values.count == holdAt { gate.wait() }
                return expected
            }
            controller.openTerminalApp = { opened.append($0) }
            controller.replyToQuit = { replies.append($0) }

            controller.launch(session, home: home, destination: destination)
            await waitFor("check \(holdAt)") { calls.values.count == holdAt }
            XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child to confirm"); return false }, .terminateNow, label)
            XCTAssertEqual(controller.phase, .idle, label)
            gate.signal()
            await settle(controller)
            XCTAssertEqual(calls.values.count, holdAt, "nothing is checked after the quit; \(label)")
            XCTAssertTrue(opened.values.isEmpty, label)
            XCTAssertTrue(controller.terminals.isEmpty, label)
            XCTAssertNil(controller.error, label)
            XCTAssertTrue(replies.values.isEmpty, label)
        }
    }

    /// Real PTY: one click checks, re-checks and starts a bare Freehand; repeated clicks while checking are ignored,
    /// and while it runs New Session in that folder only shows its tab.
    @MainActor func testDirectNewSessionChecksTwiceAndStartsOnce() async throws {
        let box = try LaunchBox()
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
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        let target = ResumeController.NewTarget(folder: box.project, name: "Project", home: box.home)

        controller.launchNew(folder: box.project, name: "Project", home: box.home)
        XCTAssertEqual(controller.phase, .checkingNew(target))
        controller.launchNew(folder: box.project, name: "Project", home: box.home)  // ignored while checking
        await settle(controller)
        XCTAssertEqual(checks.values, [box.project, box.project], "preflight and final re-check")
        XCTAssertNil(controller.newConfirmation)
        XCTAssertNil(controller.error)
        XCTAssertEqual(controller.terminals.map(\.id), ["new-1"])
        XCTAssertEqual(controller.selectedID, "new-1")

        XCTAssertTrue(controller.select(nil))
        controller.launchNew(folder: box.project, name: "Project", home: box.home)
        XCTAssertEqual(controller.selectedID, "new-1", "the reserved folder shows its live tab")
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertEqual(checks.values.count, 2)

        await waitFor("started") { box.ran == ["0"] }  // no arguments
        try XCTUnwrap(controller.entry("new-1")).view.send(txt: "done\r")
        await waitFor("exit") { controller.entry("new-1")?.ended != nil }
        XCTAssertEqual(box.ran, ["0"], "exactly one child ran")
        XCTAssertEqual(controller.terminals.count, 1)
    }

    /// Hide gives a short notice with how to undo it (and no notice on failure); the wording depends on whether the
    /// folder still exists. Nothing asks for confirmation.
    @MainActor func testHideShowsAShortRestoreNotice() async throws {
        let box = try LaunchBox()
        defer { box.remove() }
        let gone = box.root.path + "/gone"
        _ = try box.session(id, cwd: box.project)
        _ = try box.session("20261216-180001-bbbbbb", cwd: gone)
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        store.refresh()
        await waitFor("refresh") { store.phase == .ready }
        XCTAssertNil(store.notice)

        await store.hide(box.project, name: "Project").value
        XCTAssertEqual(store.notice, SessionStore.hiddenNotice(name: "Project", missing: false))
        XCTAssertTrue(store.notice?.contains("Add Project Folder") == true)
        XCTAssertNil(store.settingsError)
        await waitFor("refresh after hiding") { store.phase == .ready }
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [gone])

        store.notice = nil
        await store.hide(gone).value
        XCTAssertEqual(store.notice, SessionStore.hiddenNotice(name: "gone", missing: true))
        XCTAssertTrue(store.notice?.contains("config.json") == true)
        await waitFor("refresh after hiding") { store.phase == .ready }
        XCTAssertTrue(store.projects(matching: "").isEmpty)

        // Add (the way back) gives no notice; a failure gives an error and no notice.
        store.notice = nil
        await store.add(box.project).value
        XCTAssertNil(store.notice)
        await waitFor("refresh after adding") { store.phase == .ready }
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [box.project])
        try Data("{ broken".utf8).write(to: URL(fileURLWithPath: box.home.path + "/config.json"))
        await store.hide(box.project).value
        XCTAssertNil(store.notice)
        XCTAssertNotNil(store.settingsError)
    }
}
