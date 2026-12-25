import AppKit
import XCTest
@testable import FreehandCore
@testable import FreehandWorkspace

/// Disposable FREEHAND_HOME, project folder and synthetic `freehand` script. Never the user's sessions or settings.
/// Every session has the same title, so Activity must tell them apart without showing a path.
private final class ActivityBox {
    static let ids = ["20261217-090000-aaa111", "20261217-090001-bbb222", "20261217-090002-ccc333"]
    let root: URL
    let home: FreehandHome
    let project: String
    let executable: String

    init(ids: [String] = ActivityBox.ids) throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("freehand-activity-tests-\(UUID().uuidString)")
        home = FreehandHome(path: root.appendingPathComponent("Freehand Home").path)
        project = root.appendingPathComponent("Project").path
        executable = root.appendingPathComponent("bin dir/freehand").path
        for folder in ids.map(home.sessionDirectory) + [project, (executable as NSString).deletingLastPathComponent] {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        for id in ids {
            try JSONSerialization.data(withJSONObject: ["id": id, "cwd": project, "title": "Same title"])
                .write(to: URL(fileURLWithPath: home.sessionDirectory(id) + "/session.json"))
        }
        // Counts its runs per session; `quit` exits 0 and `fail` exits 4.
        let script = """
        #!/bin/sh
        printf 'x' >> "$OUT_DIR/$2.runs"
        while IFS= read -r line; do
          [ "$line" = quit ] && exit 0
          [ "$line" = fail ] && exit 4
        done
        """
        try Data((script + "\n").utf8).write(to: URL(fileURLWithPath: executable))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
    }

    /// Appends `count` alternating prompts and answers to a synthetic journal and moves its modification time forward.
    func appendJournal(_ id: String, count: Int, from start: Int = 0, at date: Date) throws {
        let log = home.sessionDirectory(id) + "/log"
        try FileManager.default.createDirectory(atPath: log, withIntermediateDirectories: true)
        let path = log + "/journal.jsonl"
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        for n in start..<(start + count) {
            let line = try JSONSerialization.data(withJSONObject: ["kind": n % 2 == 0 ? "user" : "assistant",
                                                                    "text": "message \(n)"])
            try handle.write(contentsOf: line + Data("\n".utf8))
        }
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
    }

    func runs(_ id: String) -> Int {
        ((try? String(contentsOfFile: root.appendingPathComponent("\(id).runs").path, encoding: .utf8)) ?? "").count
    }

    @MainActor func start(_ id: String, in controller: ResumeController) throws {
        let session = try SessionDiscovery.load(home: home, id: id)
        let plan = ResumePlan(sessionID: id, cwd: project, executable: executable, freehandHome: home.path)
        controller.start(.init(session: session, home: home, destination: .embedded), plan, folder: .capture(project))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

final class ActivityTests: XCTestCase {
    @MainActor private func waitFor(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor private func controller(_ box: ActivityBox) -> ResumeController {
        _ = NSApplication.shared
        let controller = ResumeController()
        controller.probeTurn = { _ in .unknown }  // only the samples applied below change turns
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        return controller
    }

    @MainActor private func sample(_ id: String, _ values: [TurnSample], in controller: ResumeController,
                                   box: ActivityBox) throws {
        let view = try XCTUnwrap(controller.entry(id)?.view)
        let target = ResumeController.TurnTarget(id: id, view: view, pid: view.process.shellPid,
                                                  freehandHome: box.home.path, seen: false, visits: view.turnVisits)
        for value in values { controller.applyTurn(value, to: target) }
    }

    @MainActor func testScheduledAndTerminalUnreadShareOrderButNotAlerts() async throws {
        let box = try ActivityBox()
        defer { box.remove() }
        let controller = controller(box)
        let live = ActivityBox.ids[0]
        try box.start(live, in: controller)
        await waitFor("ready") { box.runs(live) == 1 }
        XCTAssertTrue(controller.select(nil))
        try sample(live, [.held, .released, .released], in: controller, box: box)
        let time = try XCTUnwrap(controller.unreadOrder.since[live])
        let saved = try ActivityBox.ids.dropFirst().enumerated().map { i, id in
            let session = try SessionDiscovery.load(home: box.home, id: id)
            let run = ScheduledRun(jobID: "report", outcome: .completed, started: time.addingTimeInterval(-10),
                                   finished: time.addingTimeInterval(i == 0 ? -1 : 1))
            return ScheduledActivity(id: .init(ref: session.ref, run: run), project: session.projectName, title: session.displayTitle)
        }
        controller.scheduledActivity = saved
        let terminal = try XCTUnwrap(controller.activityItems.first)
        XCTAssertEqual(controller.activityRows.map(\.id), [.scheduled(saved[0].id), .terminal(terminal.id), .scheduled(saved[1].id)])
        XCTAssertEqual(controller.activitySummary.label, "1 live · 3 unread")
        XCTAssertEqual(controller.unreadIDs, [live])
        controller.scheduledActivity.removeFirst()
        XCTAssertEqual(controller.firstUnreadActivity?.id, .terminal(terminal.id))
        XCTAssertTrue(controller.choose(terminal.target))
        XCTAssertEqual(controller.firstUnreadActivity?.id, .scheduled(saved[1].id))
        XCTAssertTrue(controller.unreadIDs.isEmpty)
        XCTAssertTrue(controller.select(nil))
        let view = try XCTUnwrap(controller.entry(live)?.view)
        controller.noteOutput(view, generation: view.activity.generation)
        XCTAssertEqual(controller.activitySummary.label, "1 live · 1 unread · 1 new output")
        view.send(txt: "quit\r")
        await waitFor("exit") { controller.entry(live) == nil }
        XCTAssertEqual(controller.activitySummary.label, "1 unread")
    }

    /// Activity lists only running work: unread first (oldest first), then working, idle and stopping. Identical titles
    /// get short session IDs, no label holds a path, looking changes nothing, and exits leave no entries behind.
    @MainActor func testActivityOrdersUnreadFirstAndKeepsNoEndedEntries() async throws {
        let box = try ActivityBox()
        defer { box.remove() }
        let controller = controller(box)
        let (a, b, c) = (ActivityBox.ids[0], ActivityBox.ids[1], ActivityBox.ids[2])
        XCTAssertTrue(controller.activitySummary.isEmpty)
        for id in [a, b, c] {
            try box.start(id, in: controller)
            await waitFor("\(id) ready") { box.runs(id) == 1 }
        }
        XCTAssertTrue(controller.select(nil))
        try sample(c, [.held, .released, .released], in: controller, box: box)
        try sample(a, [.held, .released, .released], in: controller, box: box)
        try sample(b, [.held], in: controller, box: box)
        XCTAssertEqual(controller.unreadIDs, [c, a])

        let items = controller.activityItems
        XCTAssertEqual(items.map(\.target), [.conversation(c), .conversation(a), .conversation(b)])
        XCTAssertEqual(items.map(\.category), [.unread, .unread, .working])
        XCTAssertEqual(items.map(\.distinction), [c, a, b].map { String($0.suffix(6)) })
        XCTAssertEqual(Set(items.map(\.label)).count, 3, "identical titles are told apart")
        for item in items {
            XCTAssertFalse(item.label.contains(box.root.path) || item.label.contains(box.project), item.label)
            XCTAssertFalse(item.shown)
        }
        let summary = controller.activitySummary
        XCTAssertEqual([summary.conversations.open, summary.conversations.unread, summary.conversations.running,
                        summary.shells], [3, 2, 1, 0])
        XCTAssertFalse(summary.label.contains("/"))
        XCTAssertEqual(controller.activityItems, items, "listing marks nothing read")
        XCTAssertEqual(controller.oldestUnread?.id, c)

        // Showing one marks only it read; it moves to idle and is marked shown.
        XCTAssertTrue(controller.select(c))
        XCTAssertEqual(controller.activityItems.map(\.target), [.conversation(a), .conversation(b), .conversation(c)])
        XCTAssertEqual(controller.activityItems.last?.category, .idle)
        XCTAssertEqual(controller.activityItems.last?.shown, true)

        // Stopping is listed until the child is reaped, then nothing remains of it.
        controller.requestStop(b)
        controller.confirmStop(b)
        XCTAssertEqual(controller.activityItems.map(\.category), [.unread, .idle, .stopping])
        await waitFor("B stopped") { controller.entry(b) == nil }
        XCTAssertEqual(controller.activityItems.map(\.target), [.conversation(a), .conversation(c)])
        XCTAssertNil(controller.exitFailure, "a confirmed Stop is not a failure")
        XCTAssertNil(controller.exitReturn, "a background stop never changes the detail column")
        XCTAssertEqual(controller.selectedID, c)

        // The shown one exits: its History is next. A later background exit leaves that return alone.
        controller.entry(c)?.view.send(txt: "quit\r")
        await waitFor("C exited") { controller.entry(c) == nil }
        XCTAssertNil(controller.selectedID)
        XCTAssertEqual(controller.exitReturn?.tab, c)
        XCTAssertEqual(controller.exitReturn?.session?.id, c)
        XCTAssertEqual(controller.activityItems.map(\.target), [.conversation(a)])
        controller.entry(a)?.view.send(txt: "fail\r")
        await waitFor("A exited") { controller.entry(a) == nil }
        XCTAssertEqual(controller.exitReturn?.tab, c, "a background exit steals nothing")
        XCTAssertEqual(controller.exitFailure?.tab, a, "an unexpected background exit is still reported")
        XCTAssertTrue(controller.unreadIDs.isEmpty)
        XCTAssertTrue(controller.activityItems.isEmpty && controller.activitySummary.isEmpty)
        XCTAssertNil(controller.oldestUnread)
        XCTAssertFalse(controller.hasChild)
    }

    /// Resume Here right after an exit starts a new run under the same tab ID. The ended view is released, and late
    /// callbacks from an earlier run (exit or failure) never end, fail or return the new one.
    @MainActor func testFastSameIDRelaunchIgnoresTheEndedRunAndReleasesItsView() async throws {
        let box = try ActivityBox()
        defer { box.remove() }
        let controller = controller(box)
        let id = ActivityBox.ids[0]
        try box.start(id, in: controller)
        await waitFor("first run") { box.runs(id) == 1 }
        weak var first: FreehandTerminalView?
        first = controller.entry(id)?.view
        XCTAssertNotNil(first)
        controller.entry(id)?.view.send(txt: "fail\r")
        await waitFor("first exit") { controller.entry(id) == nil }
        XCTAssertEqual(controller.exitFailure?.tab, id)
        XCTAssertEqual(controller.exitFailure?.message, "Freehand exited with code 4.")
        XCTAssertEqual(controller.exitReturn?.session?.id, id)
        XCTAssertFalse(controller.exitReturn?.pending ?? true)
        await waitFor("ended view released") { first == nil }

        // Resume Here at once: the failure for the earlier run and the return are dropped.
        try box.start(id, in: controller)
        let second = try XCTUnwrap(controller.entry(id)?.view)
        XCTAssertNil(controller.exitFailure)
        XCTAssertNil(controller.exitReturn)
        XCTAssertEqual(controller.selectedID, id)
        await waitFor("second run") { box.runs(id) == 2 }
        let oldChoice = try XCTUnwrap(controller.activityItems.first)
        let serial = try XCTUnwrap(controller.entry(id)?.serial)
        second.send(txt: "fail\r")
        await waitFor("second exit") { controller.entry(id) == nil }
        try box.start(id, in: controller)
        let third = try XCTUnwrap(controller.entry(id))
        XCTAssertNotEqual(third.serial, serial, "a run is never identified by its session ID")
        XCTAssertFalse(third.view === second)
        await waitFor("third run") { box.runs(id) == 3 }

        // A stale menu action must not navigate to or acknowledge the replacement run.
        let currentChoice = try XCTUnwrap(controller.activityItems.first)
        XCTAssertNotEqual(oldChoice.id, currentChoice.id)
        var choices: [ActivityItem.Target] = []
        oldChoice.perform(in: controller) { choices.append($0) }
        XCTAssertTrue(choices.isEmpty)
        currentChoice.perform(in: controller) { choices.append($0) }
        XCTAssertEqual(choices, [.conversation(id)])

        // The second run's callbacks arrive late, after the third has started.
        let exits = controller.exits
        second.onExit?(4)
        second.onExit?(nil)
        XCTAssertEqual(controller.exits, exits)
        XCTAssertTrue(controller.entry(id)?.view === third.view)
        XCTAssertEqual(controller.entry(id)?.state, .running)
        XCTAssertNil(controller.exitFailure)
        XCTAssertNil(controller.exitReturn)
        XCTAssertEqual(controller.selectedID, id)

        // A clean exit (Ctrl+D or /exit) returns to History without an error.
        third.view.send(txt: "quit\r")
        await waitFor("third exit") { controller.entry(id) == nil }
        XCTAssertNil(controller.exitFailure)
        XCTAssertEqual(controller.exitReturn?.session?.id, id)
        XCTAssertFalse(controller.hasChild)
    }

    /// Shell entries: identical names get ordinals in opening order, a lone shell is marked, an ended one is never listed,
    /// and nothing shows a path.
    @MainActor func testShellEntriesAreDistinctWithoutPaths() {
        let cwd = "/private/tmp/Hidden Folder/Project"
        func shell(_ id: UInt64, owner: UInt64?, state: ProjectShell.State = .running) -> ProjectShell {
            ProjectShell(id: id, view: WorkspaceTerminalView(frame: .zero), executable: "/bin/zsh", cwd: cwd,
                         owner: owner, projectName: "Project", title: "Same title", state: state)
        }
        let shells = [shell(9, owner: nil), shell(4, owner: nil, state: .stopping), shell(7, owner: 3),
                      shell(5, owner: nil, state: .ended("Terminal stopped."))]
        let items = Activity.items(terminals: [], unreadOrder: [], shells: shells) { $0 == .shell(9) }
        XCTAssertEqual(items.map(\.target), [.shell(4), .shell(7), .shell(9)])
        XCTAssertEqual(items.map(\.distinction), ["#1", "#2", "#3"])
        XCTAssertEqual(items.map(\.alone), [true, false, true])
        XCTAssertEqual(items.map(\.status), [.stopping, .live, .live])
        XCTAssertEqual(items.map(\.shown), [false, false, true])
        XCTAssertTrue(items.allSatisfy { $0.category == .shells })
        for item in items {
            XCTAssertFalse(item.label.contains("/private") || item.label.contains("Hidden Folder"), item.label)
        }
        XCTAssertTrue(items[0].label.contains("Freehand exited") && items[0].label.contains("STOPPING"))
        let summary = Activity.summary(terminals: [], shells: shells)
        XCTAssertEqual(summary.shells, 3)
        XCTAssertEqual(summary.label, "3 shells")
        XCTAssertFalse(summary.isEmpty)
        XCTAssertTrue(Activity.summary(terminals: [], shells: [shells[3]]).isEmpty, "an ended shell is not activity")
    }

    /// FW-009 duplicate titles: two idle, unshown sessions whose IDs share the last six characters still get different,
    /// stable labels, and so do the Stop and Quit confirmations naming them.
    @MainActor func testCollidingIDSuffixesStillGetDistinctLabels() async throws {
        let ids = ["20261217-090000-aaa111", "20261217-090001-aaa111"]
        let box = try ActivityBox(ids: ids)
        defer { box.remove() }
        let controller = controller(box)
        for id in ids {
            try box.start(id, in: controller)
            await waitFor("\(id) ready") { box.runs(id) == 1 }
        }
        XCTAssertTrue(controller.select(nil))
        let items = controller.activityItems
        XCTAssertEqual(items.map(\.category), [.idle, .idle])
        XCTAssertEqual(items.map(\.shown), [false, false])
        XCTAssertEqual(items.map(\.distinction), ["090000-aaa111", "090001-aaa111"])
        XCTAssertEqual(Set(items.map(\.label)).count, 2, items.map(\.label).joined(separator: " | "))
        XCTAssertEqual(controller.activityItems, items, "deterministic")

        // The pure rule: unique suffixes stay short, a full collision falls back to the ID, the same ID twice to its place.
        XCTAssertEqual(Activity.distinctions([("k", "20261217-090000-aaa111"), ("k", "20261217-090000-bbb222")]),
                       ["aaa111", "bbb222"])
        XCTAssertEqual(Activity.distinctions([("k", "20261217-090000-aaa111"), ("k", "20261218-090000-aaa111")]),
                       ["20261217-090000-aaa111", "20261218-090000-aaa111"])
        XCTAssertEqual(Activity.distinctions([("k", "20261217-090000-aaa111"), ("k", "20261217-090000-aaa111"),
                                              ("k", nil), ("other", nil)]),
                       ["20261217-090000-aaa111 #1", "20261217-090000-aaa111 #2", "#1", nil])

        var replies: [Bool] = []
        controller.replyToQuit = { replies.append($0) }
        XCTAssertEqual(controller.prepareToQuit { $0.count == 2 }, .terminateLater)
        await waitFor("both reaped") { replies == [true] }
    }

    /// Sidebar search keeps the keyboard when the shown conversation merely changes, but Activity and Jump to Oldest
    /// Unread give it to the chosen terminal once, keeping the search text. Typing then reaches that PTY only.
    @MainActor func testExplicitChoiceTakesFocusFromSearchOncePassiveSwitchDoesNot() async throws {
        let box = try ActivityBox()
        defer { box.remove() }
        let controller = controller(box)
        let (a, b, c) = (ActivityBox.ids[0], ActivityBox.ids[1], ActivityBox.ids[2])
        for id in [a, b, c] {
            try box.start(id, in: controller)
            await waitFor("\(id) ready") { box.runs(id) == 1 }
        }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let search = NSTextField(frame: .init(x: 0, y: 360, width: 200, height: 24))
        search.stringValue = "Same"
        let pane = TerminalContainer(frame: .init(x: 0, y: 0, width: 600, height: 340))
        window.contentView?.addSubview(search)
        window.contentView?.addSubview(pane)
        func attach() throws { pane.show(try XCTUnwrap(controller.terminal)) }
        func focusSearch() {
            XCTAssertTrue(window.makeFirstResponder(search))
            XCTAssertTrue(window.firstResponder is NSTextView, "the search field editor has the keyboard")
        }

        XCTAssertTrue(controller.select(a))
        try attach()
        focusSearch()
        XCTAssertTrue(controller.select(b))
        try attach()
        XCTAssertTrue(window.firstResponder is NSTextView, "a passive switch leaves typing in search")

        XCTAssertTrue(controller.choose(.conversation(c)))
        XCTAssertNotNil(controller.focusRequest)
        try attach()
        let target = try XCTUnwrap(controller.entry(c)?.view)
        XCTAssertTrue(window.firstResponder === target, "Activity gives the chosen terminal the keyboard")
        XCTAssertNil(controller.focusRequest, "granted once")
        XCTAssertEqual(search.stringValue, "Same", "the query is kept")

        focusSearch()
        pane.detach()
        pane.show(target)
        XCTAssertTrue(window.firstResponder is NSTextView, "a later re-attachment does not take it back")

        // The unread jump makes the same one-time request; a request never outlives the navigation that made it.
        XCTAssertTrue(controller.select(a, focus: true))
        XCTAssertTrue(controller.select(b))
        XCTAssertNil(controller.focusRequest)
        try attach()
        XCTAssertTrue(window.firstResponder is NSTextView)
        XCTAssertTrue(controller.select(a, focus: true))
        try attach()
        let first = try XCTUnwrap(controller.entry(a)?.view)
        XCTAssertTrue(window.firstResponder === first)
        first.insertText("quit\r", replacementRange: NSRange(location: NSNotFound, length: 0))
        await waitFor("A exited from typed input") { controller.entry(a) == nil }
        XCTAssertNotNil(controller.entry(b))
        XCTAssertNotNil(controller.entry(c))

        var replies: [Bool] = []
        controller.replyToQuit = { replies.append($0) }
        XCTAssertEqual(controller.prepareToQuit { _ in true }, .terminateLater)
        await waitFor("reaped") { replies == [true] }
    }

    /// Another terminal's exit reloads the catalog while an older History page of A is open and A's journal keeps
    /// growing. The History keeps its identity (so its page and Find stay); a Refresh the user asks for, or changed
    /// metadata other than the title, loads it again.
    @MainActor func testBackgroundReloadKeepsAnOlderHistoryPageWhileItsJournalGrows() async throws {
        let box = try ActivityBox()
        defer { box.remove() }
        let a = ActivityBox.ids[0]
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        try box.appendJournal(a, count: 70, at: start)
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], storage: MemoryPinStorage())
        store.refresh(explicit: true)
        await waitFor("catalog") { store.phase == .ready }
        let session = try XCTUnwrap(store.sessions.first { $0.id == a })
        let identity = store.historyIdentity(session)

        let model = PreviewModel(session: session, home: box.home)
        model.load()
        await waitFor("indexed") { if case .ready = model.phase { return !model.messages.isEmpty } else { return false } }
        model.show(page: 1)
        await waitFor("older page") { model.messages.first?.text == "message 10" }
        model.findQuery = "message 12"

        // A keeps writing; B exits elsewhere, which reloads the list automatically.
        try box.appendJournal(a, count: 2, from: 70, at: start.addingTimeInterval(60))
        var commits = store.commits
        store.syncChanged([])
        await waitFor("automatic reload") { store.commits > commits && !store.refreshing }
        let reloaded = try XCTUnwrap(store.sessions.first { $0.id == a })
        XCTAssertNotEqual(reloaded.lastActivity, session.lastActivity, "the catalog saw the newer journal")
        XCTAssertEqual(store.historyIdentity(reloaded), identity, "the open History is kept")
        XCTAssertEqual(store.historyIdentity(reloaded.withTitle("Renamed")), identity, "a rename keeps it too")
        XCTAssertEqual(model.page, 1)
        XCTAssertEqual(model.findQuery, "message 12")
        let moved = LocalSession(id: a, cwd: box.root.path, project: reloaded.project, title: reloaded.title,
                                 interactive: reloaded.interactive, lastActivity: reloaded.lastActivity,
                                 directory: reloaded.directory)
        XCTAssertNotEqual(store.historyIdentity(moved), identity, "a changed folder loads it again")

        // The user's own Refresh reloads it with the newer journal.
        commits = store.commits
        store.refresh(explicit: true)
        await waitFor("explicit reload") { store.commits > commits && !store.refreshing }
        XCTAssertNotEqual(store.historyIdentity(reloaded), identity)
        let current = store.historyIdentity(reloaded)
        commits = store.commits
        store.refresh(explicit: true)
        await waitFor("unchanged reload") { store.commits > commits && !store.refreshing }
        XCTAssertEqual(store.historyIdentity(reloaded), current, "an unchanged journal is not reloaded")
    }

    /// Resumed A's older History page is displayed with Find open while A runs. B exits in the background while A's
    /// session.json is mid-rewrite, so the automatic reload omits A (a resumed session is not among `syncedSessions`).
    /// The detail keeps A's History mounted but not shown (same identity, so its page and Find survive), retries on its
    /// own and shows it again once listed. Holding is bounded, never applies to a History not displayed, and ends on
    /// navigation, an explicit Refresh or hiding.
    @MainActor func testDisplayedHistorySurvivesATransientOmissionAndIsRetried() async throws {
        let box = try ActivityBox()
        defer { box.remove() }
        let (a, b) = (ActivityBox.ids[0], ActivityBox.ids[1])
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        try box.appendJournal(a, count: 70, at: start)
        let metadata = URL(fileURLWithPath: box.home.sessionDirectory(a) + "/session.json")
        let original = try Data(contentsOf: metadata)
        func rewriting() throws { try Data(#"{"id": "#.utf8).write(to: metadata) }  // a partial write: unreadable
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], storage: MemoryPinStorage())
        @MainActor func commit(_ what: String, _ action: () -> Void) async {
            let commits = store.commits
            action()
            await waitFor(what) { store.commits > commits && !store.refreshing }
        }
        await commit("catalog") { store.refresh(explicit: true) }
        let session = try XCTUnwrap(store.sessions.first { $0.id == a })
        let identity = store.historyIdentity(session)

        let controller = controller(box)
        try box.start(a, in: controller)
        try box.start(b, in: controller)
        await waitFor("both running") { box.runs(a) == 1 && box.runs(b) == 1 }
        // A's History side while it runs (the window reports the History it displays).
        XCTAssertTrue(controller.select(nil))
        store.showPreview(session.ref)
        XCTAssertEqual(store.preview(for: session.ref)?.held, false)
        let model = PreviewModel(session: session, home: box.home)
        model.load()
        await waitFor("indexed") { if case .ready = model.phase { return !model.messages.isEmpty } else { return false } }
        model.show(page: 1)
        await waitFor("older page") { model.messages.first?.text == "message 10" }
        model.findQuery = "message 12"

        // The first retry also misses A; a later one finds it rewritten.
        store.recoveryDelays = [0.05, 1, 1]
        try rewriting()
        let exits = controller.exits
        controller.entry(b)?.view.send(txt: "quit\r")
        await waitFor("B exited") { controller.exits > exits && controller.entry(b) == nil }
        XCTAssertNil(controller.exitReturn, "a background exit")
        XCTAssertTrue(controller.syncedSessions.isEmpty, "nothing asks for A specifically")
        let before = store.commits
        await commit("automatic reload") { store.syncChanged(controller.syncedSessions) }
        XCTAssertFalse(store.sessions.contains { $0.id == a }, "the reload omitted A")
        var shown = try XCTUnwrap(store.preview(for: session.ref), "the History is not removed")
        XCTAssertTrue(shown.held, "nor shown while unconfirmed")
        XCTAssertEqual(store.historyIdentity(shown.session), identity, "same identity: page and Find are kept")
        let listed = store.sessions.first { $0.id == ActivityBox.ids[2] }
        XCTAssertEqual(store.preview(for: listed?.ref)?.held, false, "other rows are unaffected")
        await waitFor("first retry") { store.commits > before + 1 && !store.refreshing }
        XCTAssertEqual(store.preview(for: session.ref)?.held, true, "still omitted: held while retries remain")
        try original.write(to: metadata)
        await waitFor("listed again", timeout: 5) { store.preview(for: session.ref)?.held == false }
        shown = try XCTUnwrap(store.preview(for: session.ref))
        XCTAssertNil(store.heldPreview)
        XCTAssertEqual(store.historyIdentity(shown.session), identity, "shown again without reloading")
        XCTAssertEqual(model.page, 1)
        XCTAssertEqual(model.findQuery, "message 12")
        XCTAssertNil(controller.selectedID, "no background selection change")

        // Bounded: A stays unreadable, so the History is dropped after the last retry.
        store.recoveryDelays = [0.02, 0.02, 0.02]
        try rewriting()
        await commit("omitted again") { store.syncChanged([]) }
        XCTAssertEqual(store.preview(for: session.ref)?.held, true)
        await waitFor("given up") { store.heldPreview == nil && !store.refreshing }
        XCTAssertNil(store.preview(for: session.ref))
        let settled = store.commits
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(store.commits, settled, "no retries after giving up")

        // Navigation away drops it; so does the user's own Refresh.
        for drop in ["navigation", "explicit Refresh"] {
            try original.write(to: metadata)
            await commit("relisted") { store.refresh(explicit: true) }
            store.showPreview(session.ref)
            try rewriting()
            await commit("omitted") { store.syncChanged([]) }
            XCTAssertEqual(store.preview(for: session.ref)?.held, true, drop)
            if drop == "navigation" {
                store.showPreview(nil)  // Live, another conversation or a shell is shown
            } else {
                await commit("explicit") { store.refresh(explicit: true) }
            }
            XCTAssertNil(store.heldPreview, drop)
            XCTAssertNil(store.preview(for: session.ref), drop)
        }

        // A valid entry with the same ID in another folder is a different selection, not a transient omission.
        try original.write(to: metadata)
        await commit("original restored") { store.refresh(explicit: true) }
        store.showPreview(session.ref)
        try JSONSerialization.data(withJSONObject: ["id": a, "cwd": box.root.path]).write(to: metadata)
        await commit("moved") { store.syncChanged([]) }
        XCTAssertNil(store.heldPreview)
        XCTAssertNil(store.preview(for: session.ref))

        // Never held when it was not displayed, or when the omitting commit hides its project.
        try original.write(to: metadata)
        await commit("relisted") { store.refresh(explicit: true) }
        store.showPreview(nil)
        try rewriting()
        await commit("not displayed") { store.syncChanged([]) }
        store.showPreview(session.ref)
        XCTAssertNil(store.preview(for: session.ref))
        try original.write(to: metadata)
        await commit("relisted") { store.refresh(explicit: true) }
        store.showPreview(session.ref)
        try rewriting()
        try JSONSerialization.data(withJSONObject: ["web_projects": ["hidden": [box.project]]])
            .write(to: URL(fileURLWithPath: box.home.path + "/config.json"))
        await commit("hidden") { store.syncChanged([]) }
        XCTAssertNil(store.heldPreview)
        XCTAssertNil(store.preview(for: session.ref), "a hidden project's History is never kept")

        var replies: [Bool] = []
        controller.replyToQuit = { replies.append($0) }
        XCTAssertEqual(controller.prepareToQuit { _ in true }, .terminateLater)
        await waitFor("reaped") { replies == [true] }
    }

    /// A resumed conversation that a Refresh skipped (its metadata was being rewritten) is not given up on at once: the
    /// return waits for a catalog committed after the exit, shows it if it is listed then, and otherwise (hidden, still
    /// unreadable) lets the user choose. A new session always waits.
    @MainActor func testResumedReturnWaitsForAPostExitCatalogBeforeGivingUp() async throws {
        let box = try ActivityBox()
        defer { box.remove() }
        let controller = controller(box)
        let a = ActivityBox.ids[0]
        try box.start(a, in: controller)
        await waitFor("ready") { box.runs(a) == 1 }
        controller.entry(a)?.view.send(txt: "quit\r")
        await waitFor("exit") { controller.entry(a) == nil }
        let target = try XCTUnwrap(controller.exitReturn)
        let session = try XCTUnwrap(target.session)
        let missing = SessionListing(visible: [], folders: FolderSnapshot())
        let listed = SessionListing(visible: [session], folders: FolderSnapshot())

        XCTAssertEqual(target.step(in: listed, asked: nil, commits: 3, refreshing: false), .apply(session.ref),
                       "listed now: shown at once")
        XCTAssertEqual(target.step(in: missing, asked: nil, commits: 3, refreshing: true), .reload,
                       "omitted: ask for a catalog read after the exit")
        XCTAssertEqual(target.step(in: missing, asked: 3, commits: 3, refreshing: true), .wait)
        XCTAssertEqual(target.step(in: listed, asked: 3, commits: 4, refreshing: true), .wait,
                       "a queued reload is still running")
        XCTAssertEqual(target.step(in: listed, asked: 3, commits: 5, refreshing: false), .apply(session.ref),
                       "readable again after the exit: its History")
        XCTAssertEqual(target.step(in: missing, asked: 3, commits: 5, refreshing: false), .apply(nil),
                       "still hidden or unreadable: the user chooses")

        // Navigation meanwhile drops the return, so a later commit has nothing to apply.
        try box.start(ActivityBox.ids[1], in: controller)
        XCTAssertNil(controller.exitReturn)
        XCTAssertEqual(controller.selectedID, ActivityBox.ids[1])

        var replies: [Bool] = []
        controller.replyToQuit = { replies.append($0) }
        XCTAssertEqual(controller.prepareToQuit { _ in true }, .terminateLater)
        await waitFor("reaped") { replies == [true] }
    }
}
