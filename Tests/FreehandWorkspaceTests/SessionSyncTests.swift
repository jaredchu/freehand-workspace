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

private let old = "20261216-200000-aaaaaa"
private let created = "20261216-200001-bbbbbb"
private let second = "20261216-200002-cccccc"

/// A synthetic bare `freehand`: like Freehand 0.1.5 it creates its session only when told (after its "trust prompt"),
/// first the folder, then `session.json` without a title, and writes the title later. `final` sets a title and exits.
private let syncingCLI = #"""
[ "$#" -eq 0 ] || exit 2
s="$FREEHAND_HOME/sessions"
put() { mkdir -p "$s/$1"; printf '%s' "$2" > "$s/$1/tmp"; mv "$s/$1/tmp" "$s/$1/session.json"; }
meta() { printf '{"id":"%s","cwd":"%s","interactive":true%s}' "$1" "$PWD" "$2"; }
printf 'ready\n' > "$OUT_DIR/step"
while IFS= read -r line; do
  case "$line" in
    folder) mkdir -p "$s/\#(created)" ;;
    create) put \#(created) "$(meta \#(created) '')" ;;
    title) put \#(created) "$(meta \#(created) ',"title":"Synthetic title"')" ;;
    second) put \#(second) "$(meta \#(second) '')" ;;
    final) put \#(created) "$(meta \#(created) ',"title":"Final title"')"; exit 0 ;;
    quit) exit 0 ;;
  esac
  printf '%s\n' "$line" > "$OUT_DIR/step"
done
"""#

/// Disposable FREEHAND_HOME, project folders and the synthetic CLI. Never the user's sessions or settings.
private final class SyncBox {
    let root: URL
    let home: FreehandHome
    let project: String
    let other: String
    let executable: String

    init() throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("freehand-session-sync-tests-\(UUID().uuidString)")
        home = FreehandHome(path: root.appendingPathComponent("Freehand Home").path)
        executable = root.appendingPathComponent("bin dir/freehand").path
        let rawProject = root.appendingPathComponent("Project").path, rawOther = root.appendingPathComponent("Other").path
        for folder in [home.sessionsPath, rawProject, rawOther, (executable as NSString).deletingLastPathComponent] {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        project = try XCTUnwrap(FolderPath.resolved(rawProject))
        other = try XCTUnwrap(FolderPath.resolved(rawOther))
        try Data(("#!/bin/sh\n" + syncingCLI + "\n").utf8).write(to: URL(fileURLWithPath: executable))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
    }

    func session(_ id: String, cwd: String, interactive: Bool = true, project: String? = nil) throws {
        try FileManager.default.createDirectory(atPath: home.sessionDirectory(id), withIntermediateDirectories: true)
        var fields: [String: Any] = ["id": id, "cwd": cwd, "interactive": interactive]
        if let project { fields["project"] = project }
        try JSONSerialization.data(withJSONObject: fields)
            .write(to: URL(fileURLWithPath: home.sessionDirectory(id) + "/session.json"))
    }

    func plan(_ folder: String) throws -> NewSessionPlan {
        try NewSessionLauncher.prepare(folder: folder, home: home, executable: executable)
    }

    func match(_ id: String, cwd: String? = nil) -> LocalSession {
        LocalSession(id: id, cwd: cwd ?? project, project: nil, title: nil, interactive: true, lastActivity: nil,
                     directory: home.sessionDirectory(id))
    }

    var step: String { (try? String(contentsOfFile: root.appendingPathComponent("step").path, encoding: .utf8)) ?? "" }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

final class SessionSyncTests: XCTestCase {
    @MainActor private func waitFor(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor private func settle(_ controller: ResumeController) async {
        while true {
            let current = controller.work
            await current?.value
            if controller.work == current { return }
        }
    }

    /// A controller whose new sessions run the synthetic CLI, with fast sync rounds counted by `rounds`.
    @MainActor private func controller(_ box: SyncBox, rounds: Log<Int>) -> ResumeController {
        let controller = ResumeController()
        let executable = box.executable
        controller.sessionSyncInterval = 0.02
        controller.listSessions = { rounds.append(1); return try SessionDiscovery.sessionIDs(home: $0) }
        controller.prepareNew = { try NewSessionLauncher.prepare(folder: $0, home: $1, executable: executable) }
        controller.prepare = { _, _ in XCTFail("no resume check"); throw CancellationError() }
        controller.environment = { ["PATH": "/usr/bin:/bin", "OUT_DIR": box.root.path] }
        return controller
    }

    @MainActor private func moreRounds(_ rounds: Log<Int>, _ count: Int = 5) async {
        let start = rounds.values.count
        await waitFor("\(count) rounds") { rounds.values.count >= start + count }
    }

    // MARK: Pure

    func testScanClaimsOnlyNewReadableInteractiveSessionsInTheLaunchFolder() {
        let home = FreehandHome(path: "/nonexistent-freehand-sync/home")
        let folder = "/work/app"
        var names: Set<String> = [old, "notes", "20261216-200009-ABCDEF"]
        var metadata: [String: LocalSession] = [:]
        var loaded: [String] = []
        func make(_ id: String, _ cwd: String, interactive: Bool?, title: String? = nil) -> LocalSession {
            LocalSession(id: id, cwd: cwd, project: nil, title: title, interactive: interactive,
                         lastActivity: Date(), directory: home.sessionDirectory(id))
        }
        metadata[old] = make(old, folder, interactive: true)
        func scan(unrelated: Set<String> = [], failList: Bool = false) -> NewSessionSync.Result? {
            NewSessionSync.scan(.init(home: home, folder: folder, known: [old], unrelated: unrelated),
                                list: { _ in
                                    if failList { throw WorkspaceError.unreadable("sessions", "synthetic") }
                                    return names
                                },
                                load: { _, id in
                                    loaded.append(id)
                                    guard let session = metadata[id] else { throw WorkspaceError.missingFile(id) }
                                    return session
                                })
        }

        XCTAssertEqual(scan(), NewSessionSync.Result(), "a session that existed before launch is never a candidate")
        XCTAssertTrue(loaded.isEmpty, "old and invalid names are not read")
        XCTAssertNil(scan(failList: true))

        // Delayed or incomplete creation: the folder first, then metadata without `interactive`. Retried, never unique.
        names.insert(created)
        XCTAssertEqual(scan()?.complete, false)
        metadata[created] = make(created, folder, interactive: nil)
        XCTAssertEqual(scan()?.complete, false)
        XCTAssertNil(scan()?.unique)

        // Written: matched by its exact folder (lexical form), without its journal time.
        metadata[created] = make(created, folder + "/", interactive: true)
        var result = scan()
        XCTAssertEqual(result?.unique?.id, created)
        XCTAssertNil(result?.unique?.lastActivity, "journal writes are not metadata changes")
        metadata[created] = make(created, folder, interactive: true, title: "Later title")
        XCTAssertEqual(scan()?.unique?.title, "Later title", "re-read every round, so the title follows")

        // Other folders and non-interactive runs are unrelated: noted once, then not read again.
        let elsewhere = "20261216-200003-dddddd", printed = "20261216-200004-eeeeee"
        names.formUnion([elsewhere, printed])
        metadata[elsewhere] = make(elsewhere, "/work/other", interactive: true)
        metadata[printed] = make(printed, folder, interactive: false)
        result = scan()
        XCTAssertEqual(result?.unrelated, [elsewhere, printed])
        XCTAssertEqual(result?.unique?.id, created)
        loaded.removeAll()
        XCTAssertEqual(scan(unrelated: [elsewhere, printed])?.unique?.id, created)
        XCTAssertEqual(loaded, [created])

        // Two matches (such as /new, or another Freehand in this folder): nothing is unique.
        names.insert(second)
        metadata[second] = make(second, folder, interactive: true)
        result = scan(unrelated: [elsewhere, printed])
        XCTAssertEqual(result?.matches.map(\.id), [created, second])
        XCTAssertNil(result?.unique)
    }

    func testSessionIDsListsValidNamesOnly() throws {
        let box = try SyncBox()
        defer { box.remove() }
        XCTAssertEqual(try SessionDiscovery.sessionIDs(home: box.home), [])
        try box.session(old, cwd: box.project)
        try FileManager.default.createDirectory(atPath: box.home.sessionDirectory("not-an-id"), withIntermediateDirectories: true)
        XCTAssertEqual(try SessionDiscovery.sessionIDs(home: box.home), [old])
        XCTAssertEqual(try SessionDiscovery.sessionIDs(home: FreehandHome(path: box.root.path + "/unborn")), [])

        let linked = FreehandHome(path: box.root.appendingPathComponent("Linked Home").path)
        try FileManager.default.createDirectory(atPath: linked.path, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linked.sessionsPath, withDestinationPath: box.home.sessionsPath)
        XCTAssertThrowsError(try SessionDiscovery.sessionIDs(home: linked))
    }

    // MARK: Controller (real PTY, synthetic CLI)

    /// The session is found while Freehand runs, before any turn and even when it is created late; the tab, the sidebar
    /// row and the list follow its title; the tab keeps its local ID and the folder stays reserved; one row, first.
    @MainActor func testNewSessionIsFoundWhileRunningAndFollowsItsTitle() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        try box.session(old, cwd: box.project)  // existed before launch, same folder
        let oldMetadata = try Data(contentsOf: URL(fileURLWithPath: box.home.sessionDirectory(old) + "/session.json"))
        let rounds = Log<Int>()
        let controller = controller(box, rounds: rounds)

        controller.launchNew(folder: box.project, name: "Project", home: box.home)
        await settle(controller)
        let view = try XCTUnwrap(controller.entry("new-1")?.view, controller.error ?? "")
        XCTAssertEqual(controller.entry("new-1")?.knownSessions, [old])
        XCTAssertTrue(controller.isSyncingSessions)
        await waitFor("ready") { box.step == "ready\n" }

        // Nothing created yet (trust prompt), then only the folder: nothing is claimed, the old session least of all.
        await moreRounds(rounds)
        view.send(txt: "folder\r")
        await waitFor("folder") { box.step == "folder\n" }
        await moreRounds(rounds)
        XCTAssertNil(controller.entry("new-1")?.discovered)
        XCTAssertNil(controller.tab(forSession: old))
        XCTAssertEqual(controller.newSessionsChanged, 0)

        view.send(txt: "create\r")
        await waitFor("found") { controller.entry("new-1")?.discovered?.id == created }
        let tab = try XCTUnwrap(controller.entry("new-1"))
        XCTAssertEqual(tab.title, SessionID.fallbackTitle(created))
        XCTAssertNil(tab.sessionID, "the official ID stays unknown")
        XCTAssertEqual(tab.shownSessionID, created)
        XCTAssertEqual(controller.newSessionsChanged, 1, "the list is asked to reload")
        XCTAssertEqual(controller.tab(forSession: created)?.id, "new-1")
        XCTAssertEqual(controller.terminals.map(\.id), ["new-1"])

        // Display only: no tab under the session ID, the folder stays reserved, resuming it here is refused.
        XCTAssertNil(controller.entry(created))
        XCTAssertEqual(controller.reservation(matching: .capture(box.project))?.id, "new-1")
        controller.request(try SessionDiscovery.load(home: box.home, id: created), home: box.home, destination: .embedded)
        XCTAssertEqual(controller.error, ResumeController.reservedRefusal(box.project))
        controller.error = nil

        // The sidebar after the reload: the found session is the first row of its project, once, with no placeholder.
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        store.refresh()
        await waitFor("store") { store.phase == .ready }
        let project = try XCTUnwrap(store.projects(matching: "").first)
        let tabs = controller.terminals.filter { $0.isNewSession(in: store.info(project.folder)) }
        let listed = Set(store.visibleSessions.map(\.id))
        var rows = NewSessionRows.split(tabs: tabs, sessions: project.sessions, listed: listed)
        XCTAssertEqual(rows.top.map { $0.session?.id }, [created])
        XCTAssertEqual(rows.rest.map(\.id), [old])
        rows = NewSessionRows.split(tabs: tabs, sessions: [], listed: listed)
        XCTAssertTrue(rows.top.isEmpty, "filtered out by a search: no placeholder either")
        rows = NewSessionRows.split(tabs: tabs, sessions: [], listed: [])
        XCTAssertEqual(rows.top.map(\.tab.id), ["new-1"], "not listed yet: the placeholder stays")

        // A title written later is followed; unchanged metadata (and journal writes) do not reload again.
        view.send(txt: "title\r")
        await waitFor("title") { controller.entry("new-1")?.title == "Synthetic title" }
        XCTAssertEqual(controller.newSessionsChanged, 2)
        let log = box.home.sessionDirectory(created) + "/log"
        try FileManager.default.createDirectory(atPath: log, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: URL(fileURLWithPath: log + "/journal.jsonl"))
        await moreRounds(rounds)
        XCTAssertEqual(controller.newSessionsChanged, 2)

        // Sessions created meanwhile elsewhere (another folder, a non-interactive run) are not taken for it.
        try box.session("20261216-200003-dddddd", cwd: box.other)
        try box.session("20261216-200004-eeeeee", cwd: box.project, interactive: false)
        await moreRounds(rounds)
        XCTAssertEqual(controller.entry("new-1")?.discovered?.id, created)
        XCTAssertEqual(controller.newSessionsChanged, 2)

        // A title written as it exits is still picked up; then syncing stops and the ended tab stays reachable.
        view.send(txt: "final\r")
        await waitFor("ended") { controller.entry("new-1")?.ended != nil }
        await waitFor("final title") { controller.entry("new-1")?.title == "Final title" }
        await waitFor("sync stopped") { !controller.isSyncingSessions }
        XCTAssertEqual(controller.terminals.map(\.id), ["new-1"], "one tab, kept after exit")
        XCTAssertEqual(controller.tab(forSession: created)?.id, "new-1")
        XCTAssertNil(controller.reservation(matching: .capture(box.project)))
        XCTAssertEqual(controller.newSessionsEnded, 1)
        let settled = rounds.values.count
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(rounds.values.count, settled, "no rounds after the final one")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: box.home.sessionDirectory(old) + "/session.json")),
                       oldMetadata, "Freehand's files are never changed")
    }

    /// A second session in the same folder (such as /new) makes the match ambiguous: nothing is shown as the tab's
    /// session and both are listed as ordinary rows after the reload. Stale results change nothing.
    @MainActor func testAmbiguousOrStaleResultsShowNothing() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let rounds = Log<Int>()
        let controller = controller(box, rounds: rounds)
        controller.launchNew(folder: box.project, name: "Project", home: box.home)
        await settle(controller)
        let view = try XCTUnwrap(controller.entry("new-1")?.view, controller.error ?? "")
        XCTAssertEqual(controller.entry("new-1")?.knownSessions, [])
        await waitFor("ready") { box.step == "ready\n" }

        view.send(txt: "create\r")
        await waitFor("found") { controller.entry("new-1")?.discovered?.id == created }
        view.send(txt: "second\r")
        await waitFor("ambiguous") { controller.entry("new-1")?.discovered == nil }
        XCTAssertEqual(controller.newSessionsChanged, 2)
        XCTAssertNil(controller.tab(forSession: created))
        XCTAssertNil(controller.tab(forSession: second))
        XCTAssertEqual(controller.entry("new-1")?.title, "New session")

        // A late result for another view, or after the tab was closed, is ignored.
        let request = NewSessionSync.Request(home: box.home, folder: box.project, known: [], unrelated: [])
        var unique = NewSessionSync.Result()
        unique.matches = [LocalSession(id: created, cwd: box.project, project: nil, title: "Stale", interactive: true,
                                       lastActivity: nil, directory: box.home.sessionDirectory(created))]
        controller.applySync(unique, to: .init(id: "new-1", view: FreehandTerminalView(frame: .zero), request: request,
                                               final: false))
        XCTAssertNil(controller.entry("new-1")?.discovered)

        view.send(txt: "quit\r")
        await waitFor("ended") { controller.entry("new-1")?.ended != nil }
        await waitFor("sync stopped") { !controller.isSyncingSessions }
        controller.close("new-1")
        controller.applySync(unique, to: .init(id: "new-1", view: view, request: request, final: true))
        XCTAssertTrue(controller.terminals.isEmpty)
    }

    /// Without a list taken before launch (here a direct start), nothing is ever looked for or claimed.
    @MainActor func testNoBaselineMeansNoDiscovery() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let rounds = Log<Int>()
        let controller = controller(box, rounds: rounds)
        controller.startNew(.init(folder: box.project, name: "Project", home: box.home),
                            try NewSessionLauncher.prepare(folder: box.project, home: box.home, executable: box.executable))
        let view = try XCTUnwrap(controller.entry("new-1")?.view)
        await waitFor("ready") { box.step == "ready\n" }
        XCTAssertFalse(controller.isSyncingSessions)
        view.send(txt: "create\r")
        await waitFor("created") { box.step == "create\n" }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(controller.entry("new-1")?.discovered)
        XCTAssertTrue(rounds.values.isEmpty)
        view.send(txt: "quit\r")
        await waitFor("ended") { controller.entry("new-1")?.ended != nil }
    }

    // MARK: Regressions

    /// F1: a pinned worktree stays listed while its tab's found session names a hidden parent project. The tab adds no
    /// row (no placeholder titled after the hidden session) and no header count, but its terminal stays reachable.
    @MainActor func testFoundSessionOfAHiddenProjectAddsNoSidebarRow() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        try JSONSerialization.data(withJSONObject: ["web_projects": ["hidden": [box.other]]])
            .write(to: URL(fileURLWithPath: box.home.path + "/config.json"))
        let storage = MemoryPinStorage()
        storage.setStrings([box.project], forKey: ProjectPins.keyPrefix + box.home.path)
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent", storage: storage)
        store.refresh()
        await waitFor("store") { store.phase == .ready }
        let worktree = try XCTUnwrap(store.projects(matching: "").first)
        XCTAssertEqual(worktree.folder, box.project)
        let controller = controller(box, rounds: Log<Int>())
        controller.startNew(.init(folder: box.project, name: "Project", home: box.home), try box.plan(box.project), known: [])
        func listed() -> [String] {
            NewSessionRows.tabs(controller.terminals, in: store.info(worktree.folder), isHidden: { store.hides($0) }).map(\.id)
        }
        XCTAssertEqual(listed(), ["new-1"], "listed while nothing is found")

        try box.session(created, cwd: box.project, project: box.other)
        await waitFor("found") { controller.entry("new-1")?.discovered?.id == created }
        XCTAssertTrue(listed().isEmpty, "hidden before any Refresh lists it")
        store.refresh()
        await waitFor("store") { store.phase == .ready }
        XCTAssertTrue(listed().isEmpty)
        XCTAssertFalse(store.visibleSessions.contains { $0.id == created })
        XCTAssertEqual(controller.terminals.map(\.id), ["new-1"], "the terminal stays in the tab strip")
        await waitFor("ready") { box.step == "ready\n" }
        try XCTUnwrap(controller.entry("new-1")).view.send(txt: "quit\r")
        await waitFor("ended") { controller.entry("new-1")?.ended != nil }
    }

    /// F2: two confirmed matches are ambiguous even while another new name is unreadable; a different single match is
    /// never shown while a name is unreadable, the shown one is refreshed.
    @MainActor func testTwoMatchesClearTheFoundSessionWhileANameIsUnreadable() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = controller(box, rounds: Log<Int>())
        controller.listSessions = { _ in throw WorkspaceError.unreadable("sessions", "synthetic") }  // only results below
        controller.startNew(.init(folder: box.project, name: "Project", home: box.home), try box.plan(box.project), known: [])
        let view = try XCTUnwrap(controller.entry("new-1")?.view)
        let target = ResumeController.SyncTarget(
            id: "new-1", view: view, request: .init(home: box.home, folder: box.project, known: [], unrelated: []), final: false)
        func apply(_ matches: [LocalSession], complete: Bool) {
            controller.applySync(NewSessionSync.Result(matches: matches, complete: complete), to: target)
        }
        func found() -> String? { controller.entry("new-1")?.discovered?.id }

        apply([box.match(created)], complete: true)
        XCTAssertEqual(found(), created)
        apply([box.match(created), box.match(second)], complete: false)
        XCTAssertNil(found())
        XCTAssertNil(controller.tab(forSession: created), "its saved row no longer leads to this terminal")
        apply([box.match(second)], complete: false)
        XCTAssertNil(found())
        apply([box.match(created)], complete: true)
        let titled = LocalSession(id: created, cwd: box.project, project: nil, title: "Later", interactive: true,
                                  lastActivity: nil, directory: box.home.sessionDirectory(created))
        apply([titled], complete: false)
        XCTAssertEqual(controller.entry("new-1")?.title, "Later")
        await waitFor("ready") { box.step == "ready\n" }
        view.send(txt: "quit\r")
        await waitFor("ended") { controller.entry("new-1")?.ended != nil }
    }

    /// F3: A exits before creating anything; B starts in the same folder at once and creates its session before A's
    /// final look is delivered. That look (taken before B launched) and a fenced scan claim nothing; B claims it.
    @MainActor func testEndedTabCannotClaimTheSessionOfALaterLaunch() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = controller(box, rounds: Log<Int>())
        controller.sessionSyncInterval = 60  // rounds are delivered by hand below
        let target = ResumeController.NewTarget(folder: box.project, name: "Project", home: box.home)
        controller.startNew(target, try box.plan(box.project), known: [])
        let viewA = try XCTUnwrap(controller.entry("new-1")?.view)
        await waitFor("ready") { box.step == "ready\n" }
        viewA.send(txt: "quit\r")
        await waitFor("A ended") { controller.entry("new-1")?.ended != nil }
        XCTAssertEqual(controller.entry("new-1")?.needsSessionSync, true, "A's final look is still due")

        controller.startNew(target, try box.plan(box.project), known: [])
        let viewB = try XCTUnwrap(controller.entry("new-2")?.view)
        try box.session(created, cwd: box.project)
        let request = NewSessionSync.Request(home: box.home, folder: box.project, known: [], unrelated: [])
        let result = NewSessionSync.Result(matches: [box.match(created)])
        controller.applySync(result, to: .init(id: "new-1", view: viewA, request: request, final: true))
        XCTAssertNil(controller.entry("new-1")?.discovered)
        controller.applySync(result, to: .init(id: "new-2", view: viewB, request: request, final: false))
        XCTAssertEqual(controller.tab(forSession: created)?.id, "new-2")
        let fenced = NewSessionSync.Request(home: box.home, folder: box.project, known: [], unrelated: [], limit: [])
        XCTAssertEqual(NewSessionSync.scan(fenced, list: { try SessionDiscovery.sessionIDs(home: $0) },
                                           load: { try SessionDiscovery.load(home: $0, id: $1) }), NewSessionSync.Result())
        viewB.send(txt: "quit\r")
        await waitFor("B ended") { controller.entry("new-2")?.ended != nil }
    }

    /// F4: with history H selected, a launched tab's found session becomes the sidebar selection once listed (so Back to
    /// History shows it), only while that tab is shown; a revoked match clears only the selection taken from it.
    func testSidebarSelectionFollowsOnlyTheShownNewSession() {
        typealias Selection = NewSessionSelection
        let history = LocalSession.Ref(id: old, cwd: "/work/app"), found = LocalSession.Ref(id: created, cwd: "/work/app")
        var state = Selection.update(Selection.State(selection: history), shownFresh: "new-1", found: nil)
        XCTAssertEqual(state.selection, history, "launched, nothing found yet")
        state = Selection.update(state, shownFresh: "new-1", found: found)
        XCTAssertEqual(state, Selection.State(selection: found, followed: Selection.Followed(tab: "new-1", ref: found)))
        XCTAssertEqual(Selection.update(Selection.State(selection: history), shownFresh: nil, found: found).selection, history,
                       "History or a resumed tab shown: no change")
        XCTAssertEqual(Selection.update(state, shownFresh: "new-2", found: nil), state, "another new tab shown")
        XCTAssertEqual(Selection.update(state, shownFresh: "new-1", found: nil), Selection.State(), "match revoked")
        var chosen = state
        chosen.selection = history
        XCTAssertEqual(Selection.update(chosen, shownFresh: "new-1", found: nil).selection, history, "the user's choice stays")
    }

    /// F5: the baseline is listed before the final folder check, so a folder replaced while the listing stalls is refused.
    @MainActor func testFolderReplacedDuringAStalledBaselineLaunchesNothing() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = controller(box, rounds: Log<Int>())
        let gate = DispatchSemaphore(value: 0)
        let listed = Log<Int>()
        controller.listSessions = { home in
            listed.append(1)
            gate.wait()
            return try SessionDiscovery.sessionIDs(home: home)
        }
        controller.launchNew(folder: box.project, name: "Project", home: box.home)
        await waitFor("baseline listing") { listed.values.count == 1 }
        try FileManager.default.moveItem(atPath: box.project, toPath: box.project + " (old)")
        try FileManager.default.createDirectory(atPath: box.project, withIntermediateDirectories: false)
        gate.signal()
        await settle(controller)
        XCTAssertTrue(controller.error?.contains("changed after confirmation") == true, controller.error ?? "no error")
        XCTAssertTrue(controller.terminals.isEmpty)
        XCTAssertEqual(controller.phase, .idle)
    }
}
