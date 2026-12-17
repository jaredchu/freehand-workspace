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

        // The tab goes at exit; a title written as it exits is still picked up by the final looks, then syncing stops
        // and the shown tab returns to its saved conversation with that title.
        view.send(txt: "final\r")
        await waitFor("ended") { controller.entry("new-1") == nil }
        XCTAssertTrue(controller.terminals.isEmpty, "no ended tab is kept")
        await waitFor("sync stopped") { !controller.isSyncingSessions }
        XCTAssertNil(controller.finishing("new-1"), "the final looks are over")
        XCTAssertEqual(controller.exitReturn?.pending, false)
        XCTAssertEqual(controller.exitReturn?.session?.id, created)
        XCTAssertEqual(controller.exitReturn?.session?.title, "Final title")
        XCTAssertNil(controller.tab(forSession: created))
        XCTAssertNil(controller.reservation(matching: .capture(box.project)))
        XCTAssertEqual(controller.newSessionsEnded, 1)
        store.refresh()
        await waitFor("store") { !store.refreshing && store.phase == .ready }
        XCTAssertEqual(controller.exitReturn?.selection(in: store.listing), store.visibleSessions.first { $0.id == created }?.ref,
                       "listed and visible, so its History is shown")
        XCTAssertNotNil(controller.exitReturn?.selection(in: store.listing))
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

        // A late result for another run, or after the final looks ended, is ignored.
        let serial = try XCTUnwrap(controller.entry("new-1")?.serial)
        let request = NewSessionSync.Request(home: box.home, folder: box.project, known: [], unrelated: [])
        var unique = NewSessionSync.Result()
        unique.matches = [LocalSession(id: created, cwd: box.project, project: nil, title: "Stale", interactive: true,
                                       lastActivity: nil, directory: box.home.sessionDirectory(created))]
        controller.applySync(unique, to: .init(id: "new-1", serial: serial &+ 1000, request: request, final: false))
        XCTAssertNil(controller.entry("new-1")?.discovered)

        // Ambiguous at exit: the return gives the choice to the user, never the newest session.
        view.send(txt: "quit\r")
        await waitFor("ended") { controller.entry("new-1") == nil }
        await waitFor("sync stopped") { !controller.isSyncingSessions }
        XCTAssertNil(controller.finishing("new-1"))
        XCTAssertEqual(controller.exitReturn?.pending, false)
        XCTAssertNil(controller.exitReturn?.session)
        controller.applySync(unique, to: .init(id: "new-1", serial: serial, request: request, final: true))
        XCTAssertTrue(controller.terminals.isEmpty)
        XCTAssertNil(controller.exitReturn?.session, "a late result changes nothing")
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
        await waitFor("ended") { controller.terminals.isEmpty }
        XCTAssertTrue(controller.finishing.isEmpty, "no final looks without a baseline")
        XCTAssertEqual(controller.exitReturn?.pending, false)
        XCTAssertNil(controller.exitReturn?.session, "nothing to show: the user chooses")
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
        XCTAssertEqual(controller.activityItems.map(\.target), [.conversation("new-1")], "the terminal stays reachable")
        await waitFor("ready") { box.step == "ready\n" }
        try XCTUnwrap(controller.entry("new-1")).view.send(txt: "quit\r")
        await waitFor("ended") { controller.terminals.isEmpty }
        await waitFor("sync stopped") { !controller.isSyncingSessions }
        XCTAssertEqual(controller.exitReturn?.session?.id, created, "uniquely matched")
        XCTAssertNil(controller.exitReturn?.selection(in: store.listing), "but hidden: no row is restored or shown")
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
            id: "new-1", serial: try XCTUnwrap(controller.entry("new-1")?.serial),
            request: .init(home: box.home, folder: box.project, known: [], unrelated: []), final: false)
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
        await waitFor("ended") { controller.terminals.isEmpty }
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
        let serialA = try XCTUnwrap(controller.entry("new-1")?.serial)
        await waitFor("ready") { box.step == "ready\n" }
        viewA.send(txt: "quit\r")
        await waitFor("A ended") { controller.entry("new-1") == nil }
        XCTAssertEqual(controller.finishing("new-1")?.needsSessionSync, true, "A's final look is still due")
        XCTAssertEqual(controller.exitReturn?.pending, true, "the shown tab's return waits for it")

        controller.startNew(target, try box.plan(box.project), known: [])
        XCTAssertNil(controller.exitReturn, "B's launch is the user's navigation; A's return is dropped")
        XCTAssertEqual(controller.finishing("new-1")?.sync.limit, [], "fenced to the names B listed before launch")
        let viewB = try XCTUnwrap(controller.entry("new-2")?.view)
        let serialB = try XCTUnwrap(controller.entry("new-2")?.serial)
        try box.session(created, cwd: box.project)
        let request = NewSessionSync.Request(home: box.home, folder: box.project, known: [], unrelated: [])
        let result = NewSessionSync.Result(matches: [box.match(created)])
        controller.applySync(result, to: .init(id: "new-1", serial: serialA, request: request, final: true))
        XCTAssertNil(controller.finishing("new-1"), "A's last look is done")
        XCTAssertTrue(controller.syncedSessions.isEmpty, "A claimed nothing")
        XCTAssertEqual(controller.selectedID, "new-2", "A's late result never changes the selection")
        controller.applySync(result, to: .init(id: "new-2", serial: serialB, request: request, final: false))
        XCTAssertEqual(controller.tab(forSession: created)?.id, "new-2")
        let fenced = NewSessionSync.Request(home: box.home, folder: box.project, known: [], unrelated: [], limit: [])
        XCTAssertEqual(NewSessionSync.scan(fenced, list: { try SessionDiscovery.sessionIDs(home: $0) },
                                           load: { try SessionDiscovery.load(home: $0, id: $1) }), NewSessionSync.Result())
        viewB.send(txt: "quit\r")
        await waitFor("B ended") { controller.terminals.isEmpty }
    }

    /// Round 2, F1: A runs in one folder; B is launched in another. After B has listed its baseline and while its final
    /// validation is held, A creates its session and exits before any look succeeded. B's launch fences only ended tabs
    /// whose launch folder B's session could match, so A's final look still claims A's own session, and B never does.
    @MainActor func testLaunchInAnotherFolderDoesNotFenceAnEndedTabsFinalLook() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let rounds = Log<Int>()
        let controller = controller(box, rounds: rounds)
        controller.sessionSyncInterval = 60  // no round runs by itself; looks are delivered by hand below
        controller.startNew(.init(folder: box.project, name: "Project", home: box.home), try box.plan(box.project), known: [])
        let viewA = try XCTUnwrap(controller.entry("new-1")?.view)
        await waitFor("A ready") { box.step == "ready\n" }

        let executable = box.executable
        let gate = DispatchSemaphore(value: 0)
        let checks = Log<String>()
        controller.prepareNew = { folder, home in
            checks.append(folder)
            if checks.values.count == 2 { gate.wait() }  // B's final validation, after its baseline was listed
            return try NewSessionLauncher.prepare(folder: folder, home: home, executable: executable)
        }
        controller.launchNew(folder: box.other, name: "Other", home: box.home)
        await waitFor("B's final validation") { checks.values.count == 2 }
        XCTAssertEqual(checks.values, [box.other, box.other])
        XCTAssertEqual(rounds.values.count, 1, "only B's baseline was listed, before A created anything")

        viewA.send(txt: "create\r")
        await waitFor("A created its session") { box.step == "create\n" }
        let serialA = try XCTUnwrap(controller.entry("new-1")?.serial)
        viewA.send(txt: "quit\r")
        await waitFor("A ended") { controller.entry("new-1") == nil }
        XCTAssertNil(controller.finishing("new-1")?.discovered, "no look succeeded before A exited")
        XCTAssertEqual(controller.finishing("new-1")?.needsSessionSync, true, "A's final look is due")

        gate.signal()
        await settle(controller)
        XCTAssertNil(controller.error)
        XCTAssertEqual(controller.terminals.map(\.id), ["new-2"])
        XCTAssertEqual(controller.entry("new-2")?.knownSessions, [], "B's baseline predates A's session")
        XCTAssertEqual(controller.finishing("new-1")?.needsSessionSync, true, "B's launch in another folder kept A's final look")
        XCTAssertNil(controller.finishing("new-1")?.sync.limit, "and did not fence it")
        let viewB = try XCTUnwrap(controller.entry("new-2")?.view)
        let serialB = try XCTUnwrap(controller.entry("new-2")?.serial)

        // Each tab's look as a round takes it.
        let list: (FreehandHome) throws -> Set<String> = { try SessionDiscovery.sessionIDs(home: $0) }
        let load: (FreehandHome, String) throws -> LocalSession = { try SessionDiscovery.load(home: $0, id: $1) }
        let requestA = NewSessionSync.Request(home: box.home, folder: box.project, known: [], unrelated: [])
        let lookA = NewSessionSync.scan(requestA, list: list, load: load)
        XCTAssertEqual(lookA?.unique?.id, created)
        let changes = controller.newSessionsChanged
        controller.applySync(lookA, to: .init(id: "new-1", serial: serialA, request: requestA, final: true))
        XCTAssertEqual(controller.newSessionsChanged, changes + 1, "A's own session is matched and the list reloads")
        XCTAssertNil(controller.finishing("new-1"), "the final look is done")

        let requestB = NewSessionSync.Request(home: box.home, folder: box.other, known: [], unrelated: [])
        let lookB = NewSessionSync.scan(requestB, list: list, load: load)
        XCTAssertEqual(lookB?.matches, [])
        XCTAssertEqual(lookB?.unrelated, [created], "recorded in A's folder, so never B's")
        controller.applySync(lookB, to: .init(id: "new-2", serial: serialB, request: requestB, final: false))
        XCTAssertNil(controller.entry("new-2")?.discovered)
        XCTAssertNil(controller.tab(forSession: created), "B never claims it")

        await waitFor("B ready") { box.step == "ready\n" }
        viewB.send(txt: "quit\r")
        await waitFor("B ended") { controller.terminals.isEmpty }
    }

    /// Round 2, F2: the shown new tab of a pinned worktree finds a session whose parent project is hidden. Showing the
    /// parent again, and hiding it again, changes only visibility (the metadata stays the same, so the session list is
    /// equal). The computed visible match follows both transitions: the selection follows the found session, then the
    /// selection taken from it is cleared.
    @MainActor func testShownMatchFollowsVisibilityOnlyChanges() async throws {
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
        let controller = controller(box, rounds: Log<Int>())
        controller.startNew(.init(folder: box.project, name: "Project", home: box.home), try box.plan(box.project), known: [])
        XCTAssertEqual(controller.selectedID, "new-1", "the launched tab is shown")
        func shown() -> NewSessionSelection.Shown { NewSessionSelection.shown(controller.selected, in: store.listing) }
        func follow(_ state: NewSessionSelection.State) -> NewSessionSelection.State {
            let now = shown()
            return NewSessionSelection.update(state, shownFresh: now.tab, found: now.found)
        }
        XCTAssertEqual(shown(), NewSessionSelection.Shown(tab: "new-1"))

        try box.session(created, cwd: box.project, project: box.other)
        await waitFor("found") { controller.entry("new-1")?.discovered?.id == created }
        store.refresh()
        await waitFor("store") { store.phase == .ready }
        let sessions = store.sessions
        XCTAssertEqual(sessions.map(\.id), [created])
        XCTAssertEqual(shown(), NewSessionSelection.Shown(tab: "new-1"), "hidden: not a visible match")
        let history = LocalSession.Ref(id: old, cwd: box.project)
        var state = follow(NewSessionSelection.State(selection: history))
        XCTAssertEqual(state, NewSessionSelection.State(selection: history))

        // Show the hidden parent again: same metadata, same session list, now visible.
        await store.add(box.other).value
        await waitFor("refresh after adding") { store.phase == .ready }
        XCTAssertNil(store.settingsError)
        XCTAssertEqual(store.sessions, sessions, "only visibility changed")
        XCTAssertEqual(controller.selectedID, "new-1", "the tab stays shown")
        let ref = try XCTUnwrap(controller.entry("new-1")?.discovered?.ref)
        XCTAssertEqual(shown(), NewSessionSelection.Shown(tab: "new-1", found: ref))
        state = follow(state)
        XCTAssertEqual(state, NewSessionSelection.State(selection: ref, followed: .init(tab: "new-1", ref: ref)))

        // Hide it again: the match is no longer visible, and the selection taken from it is cleared.
        await store.hide(box.other).value
        await waitFor("refresh after hiding") { store.phase == .ready }
        XCTAssertNil(store.settingsError)
        XCTAssertEqual(store.sessions, sessions, "only visibility changed")
        XCTAssertEqual(controller.entry("new-1")?.discovered?.ref, ref)
        XCTAssertEqual(shown(), NewSessionSelection.Shown(tab: "new-1"))
        state = follow(state)
        XCTAssertEqual(state, NewSessionSelection.State())

        // History shown: nothing to follow.
        XCTAssertTrue(controller.select(nil))
        XCTAssertEqual(shown(), NewSessionSelection.Shown())
        await waitFor("ready") { box.step == "ready\n" }
        try XCTUnwrap(controller.entry("new-1")).view.send(txt: "quit\r")
        await waitFor("ended") { controller.terminals.isEmpty }
        XCTAssertNil(controller.exitReturn, "History was shown: a background exit never navigates")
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

    // MARK: Round 3

    /// One look as a round takes it, against the synthetic home.
    private func look(_ request: NewSessionSync.Request) -> NewSessionSync.Result? {
        NewSessionSync.scan(request, list: { try SessionDiscovery.sessionIDs(home: $0) },
                            load: { try SessionDiscovery.load(home: $0, id: $1) })
    }

    /// Round 3, F1: A creates its session and exits before any look succeeded. Meanwhile B, in another folder, has created
    /// only its session folder, so A's first look after exit reads A's match but not B's metadata. A keeps looking, at the
    /// names that look listed only: once B's metadata is written (another folder), A claims its own session, while a
    /// session that appeared in A's folder after that look is never a candidate.
    @MainActor func testFinalLookRetriesWhileAnotherFolderStillWritesItsMetadata() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = controller(box, rounds: Log<Int>())
        controller.sessionSyncInterval = 60  // looks are delivered by hand below
        controller.startNew(.init(folder: box.project, name: "Project", home: box.home), try box.plan(box.project), known: [])
        let view = try XCTUnwrap(controller.entry("new-1")?.view)
        await waitFor("ready") { box.step == "ready\n" }
        view.send(txt: "create\r")
        await waitFor("created") { box.step == "create\n" }
        view.send(txt: "quit\r")
        await waitFor("ended") { controller.entry("new-1") == nil }
        XCTAssertNil(controller.finishing("new-1")?.discovered, "no look succeeded before A exited")
        XCTAssertEqual(controller.exitReturn?.pending, true)

        let b = "20261216-200005-ffffff"
        try FileManager.default.createDirectory(atPath: box.home.sessionDirectory(b), withIntermediateDirectories: true)
        let first = try XCTUnwrap(controller.syncTargets().first { $0.id == "new-1" })
        XCTAssertTrue(first.final)
        XCTAssertNil(first.request.limit)
        let lookOne = look(first.request)
        XCTAssertEqual(lookOne?.matches.map(\.id), [created])
        XCTAssertEqual(lookOne?.complete, false, "B's metadata is not written yet")
        XCTAssertEqual(lookOne?.candidates, [created, b])
        controller.applySync(lookOne, to: first)
        XCTAssertNil(controller.finishing("new-1")?.discovered, "not unique while B is unreadable")
        XCTAssertEqual(controller.finishing("new-1")?.needsSessionSync, true, "an incomplete final look is retried")
        XCTAssertEqual(controller.exitReturn?.pending, true, "the return waits; nothing is shown meanwhile")

        // B finishes writing (another folder); a session appears in A's folder after that look.
        try box.session(b, cwd: box.other)
        let late = "20261216-200006-abcdef"
        try box.session(late, cwd: box.project)
        let retry = try XCTUnwrap(controller.syncTargets().first { $0.id == "new-1" })
        XCTAssertTrue(retry.final)
        XCTAssertEqual(retry.request.limit, [created, b], "a retry re-reads only the names the first look listed")
        let lookTwo = look(retry.request)
        XCTAssertEqual(lookTwo?.unique?.id, created)
        XCTAssertEqual(lookTwo?.unrelated, [b])
        controller.applySync(lookTwo, to: retry)
        XCTAssertEqual(controller.exitReturn?.session?.id, created, "the shown tab returns to its own saved session")
        XCTAssertEqual(controller.exitReturn?.pending, false)
        XCTAssertNil(controller.finishing("new-1"), "a complete look ends the final looks")
        XCTAssertNil(controller.tab(forSession: late))
        XCTAssertTrue(controller.finishing.isEmpty && controller.terminals.isEmpty, "nothing is kept once they end")
    }

    /// Round 3, F1: a name that stays unreadable cannot keep an ended tab looking; the looks end after `finalSyncLooks`.
    /// A later launch in the same folder that races the first look after exit (listed before the launch, delivered after
    /// it) narrows the fence too, so the session that launch creates is never a candidate.
    @MainActor func testFinalLooksAreBoundedAndFencedAgainstARacingLaunch() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = controller(box, rounds: Log<Int>())
        controller.sessionSyncInterval = 60  // looks are delivered by hand below
        controller.finalSyncLooks = 3
        let target = ResumeController.NewTarget(folder: box.project, name: "Project", home: box.home)
        controller.startNew(target, try box.plan(box.project), known: [])
        let viewA = try XCTUnwrap(controller.entry("new-1")?.view)
        await waitFor("ready") { box.step == "ready\n" }
        viewA.send(txt: "create\r")
        await waitFor("created") { box.step == "create\n" }
        viewA.send(txt: "quit\r")
        await waitFor("A ended") { controller.entry("new-1") == nil }

        let stuck = "20261216-200005-ffffff"  // never gets its metadata
        try FileManager.default.createDirectory(atPath: box.home.sessionDirectory(stuck), withIntermediateDirectories: true)
        let first = try XCTUnwrap(controller.syncTargets().first { $0.id == "new-1" })
        let lookOne = look(first.request)
        XCTAssertEqual(lookOne?.candidates, [created, stuck])

        // C launches in A's folder before that look is delivered, then creates its own session.
        controller.startNew(target, try box.plan(box.project), known: try SessionDiscovery.sessionIDs(home: box.home))
        let viewC = try XCTUnwrap(controller.entry("new-2")?.view)
        let fromC = "20261216-200007-abcdef"
        try box.session(fromC, cwd: box.project)
        controller.applySync(lookOne, to: first)

        var looks = 1
        while let retry = controller.syncTargets().first(where: { $0.id == "new-1" }), looks < 10 {
            XCTAssertEqual(retry.request.limit, [created, stuck])
            let result = look(retry.request)
            XCTAssertEqual(result?.complete, false)
            XCTAssertEqual(result?.candidates.contains(fromC), false)
            controller.applySync(result, to: retry)
            XCTAssertNil(controller.finishing("new-1")?.discovered, "never unique while a candidate is unreadable")
            looks += 1
        }
        XCTAssertEqual(looks, 3, "bounded although a name stays unreadable")
        XCTAssertNil(controller.finishing("new-1"), "the looks ended and nothing of the tab is kept")
        XCTAssertNil(controller.tab(forSession: fromC))
        XCTAssertNil(controller.exitReturn, "C's launch superseded A's return")
        XCTAssertEqual(controller.selectedID, "new-2")

        await waitFor("C ready") { box.step == "ready\n" }
        viewC.send(txt: "quit\r")
        await waitFor("C ended") { controller.terminals.isEmpty }
    }

    /// Round 3, F2: a confirmed session's metadata cannot be read during the Refresh its discovery asked for, and reads fine
    /// again with unchanged metadata. With no further sync change or user input, the store retries after a pause until the
    /// committed catalog lists it, then stops. A session that never becomes readable is retried a bounded number of times.
    /// A sync change while a slow Refresh runs does not cancel it; one more Refresh follows its commit and picks up the
    /// title that Refresh missed.
    @MainActor func testSessionListRecoversAConfirmedSessionWithoutAMetadataChange() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        try box.session(created, cwd: box.project)
        let match = box.match(created)
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        store.recoveryDelays = [0.05, 0.1, 0.2]
        let reads = Flaky()
        store.discoverSessions = { home in
            var found = try SessionDiscovery.discover(home: home)
            let (fails, holds) = reads.read()  // counted once the metadata has been read
            if fails {
                found.sessions.removeAll { $0.id == created }
                found.skipped.append("\(created): synthetic transient read failure")
            }
            if holds { reads.waitForRelease() }
            return found
        }
        func listed() -> LocalSession? { store.sessions.first { $0.id == created } }
        func settled(_ count: Int) -> Bool { reads.count == count && !store.refreshing }

        store.refresh()
        await waitFor("first refresh") { settled(1) }
        XCTAssertNotNil(listed())

        // A transient failure, then the same metadata again: recovered without user input, then quiet.
        reads.fail(next: 1)
        store.syncChanged([match])
        XCTAssertTrue(store.refreshing)
        await waitFor("recovered") { settled(3) }
        XCTAssertEqual(store.phase, .ready)
        XCTAssertNotNil(listed(), "listed again by a recovery Refresh")
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(reads.count, 3, "no Refresh while the committed list matches")

        // Never readable: one Refresh for the change, then one per recovery delay, then nothing.
        reads.fail(next: 100)
        store.syncChanged([match])
        await waitFor("bounded recovery") { settled(7) }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(reads.count, 7, "recovery is bounded")
        XCTAssertNil(listed())
        reads.fail(next: 0)

        // A slow Refresh reads before the title is written. Sync changes meanwhile do not cancel it; its commit is
        // followed by exactly one more Refresh, which lists the title.
        reads.hold(next: 1)
        store.refresh()
        await waitFor("slow refresh read") { reads.count == 8 }
        try JSONSerialization.data(withJSONObject: ["id": created, "cwd": box.project, "interactive": true, "title": "Later"])
            .write(to: URL(fileURLWithPath: box.home.sessionDirectory(created) + "/session.json"))
        let titled = LocalSession(id: created, cwd: box.project, project: nil, title: "Later", interactive: true,
                                  lastActivity: nil, directory: box.home.sessionDirectory(created))
        store.syncChanged([match])
        store.syncChanged([titled])
        XCTAssertEqual(reads.count, 8, "the running Refresh is not replaced")
        XCTAssertEqual(store.phase, .loading)
        reads.release()
        await waitFor("title") { listed()?.title == "Later" && settled(9) }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(reads.count, 9)
        XCTAssertEqual(store.phase, .ready)
    }

    // MARK: Round 4

    /// Folder captures for the store that capture at once but can be held before they are returned (a slow volume).
    @MainActor private func heldCaptures(_ store: SessionStore) -> Flaky {
        let captures = Flaky()
        store.captureFolders = { paths, stamp in
            let snapshot = FolderSnapshot.capture(paths, stamp: stamp)
            if captures.read().holds { captures.waitForRelease() }
            return snapshot
        }
        return captures
    }

    /// Round 4, F1: a pinned worktree's tab finds a session whose `project` is a symlink alias of the hidden parent. Its
    /// title and count stay out of the sidebar before the first capture, while that capture is pending, through a metadata
    /// rewrite whose poll drops the match and whose Refresh skips the session, and after recovery. Showing the parent
    /// again lists the tab; hiding it again hides it. Mirrors the workspace's observers by hand.
    @MainActor func testHiddenParentAliasStaysHiddenThroughMetadataFailureAndRecovery() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let alias = box.root.appendingPathComponent("Other Alias").path
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: box.other)
        try JSONSerialization.data(withJSONObject: ["web_projects": ["hidden": [box.other]]])
            .write(to: URL(fileURLWithPath: box.home.path + "/config.json"))
        let storage = MemoryPinStorage()
        storage.setStrings([box.project], forKey: ProjectPins.keyPrefix + box.home.path)
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent", storage: storage)
        let captures = heldCaptures(store)
        store.refresh()
        await waitFor("store") { store.phase == .ready }
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [box.project], "the pinned worktree is listed")
        let controller = controller(box, rounds: Log<Int>())
        controller.startNew(.init(folder: box.project, name: "Project", home: box.home), try box.plan(box.project), known: [])
        func listed() -> [String] {
            NewSessionRows.tabs(controller.terminals, in: store.info(box.project), isHidden: { store.hides($0) }).map(\.id)
        }
        func found() -> [LocalSession] { controller.terminals.compactMap(\.discovered) }
        func reload() async {
            store.syncChanged(controller.syncedSessions)
            await waitFor("refresh") { !store.refreshing && store.phase == .ready }
        }
        XCTAssertEqual(listed(), ["new-1"], "listed while nothing is found")

        // Found before any capture of the alias: hidden at once.
        try box.session(created, cwd: box.project, project: alias)
        await waitFor("found") { found().map(\.id) == [created] }
        XCTAssertFalse(store.folders.contains(alias))
        XCTAssertTrue(listed().isEmpty, "not resolved yet: no row titled after it, no count")

        // Its folders are captured off the main actor; hidden while that capture is pending and once it lands.
        captures.hold(next: 1)
        let before = captures.count
        let tracking = store.track(found())
        await waitFor("track capture") { captures.count == before + 1 }
        XCTAssertEqual(store.tracked, [box.project, alias])
        XCTAssertNotNil(store.pendingTracked[alias])
        XCTAssertTrue(listed().isEmpty)
        captures.release()
        await tracking.value
        XCTAssertTrue(store.pendingTracked.isEmpty)
        XCTAssertEqual(store.folder(alias), box.other)
        XCTAssertTrue(listed().isEmpty)

        // Metadata rewrite: the poll drops the match but keeps the found session; the Refresh it asks for skips it.
        try Data("{".utf8).write(to: URL(fileURLWithPath: box.home.sessionDirectory(created) + "/session.json"))
        await waitFor("match dropped") { controller.syncedSessions.isEmpty }
        XCTAssertEqual(found().map(\.id), [created], "the found session is retained")
        await reload()
        XCTAssertFalse(store.sessions.contains { $0.id == created }, "the Refresh could not read it")
        XCTAssertTrue(store.skipped.contains { $0.hasPrefix(created) })
        XCTAssertEqual(store.folder(alias), box.other, "captured although discovery skipped it")
        XCTAssertTrue(store.hides(try XCTUnwrap(found().first)))
        XCTAssertTrue(listed().isEmpty, "the cached title and count stay hidden on reloading")

        // Recovery with the same metadata: listed in the catalog, still hidden.
        try box.session(created, cwd: box.project, project: alias)
        await waitFor("match again") { controller.syncedSessions.map(\.id) == [created] }
        await reload()
        let row = try XCTUnwrap(store.sessions.first { $0.id == created })
        XCTAssertTrue(store.isHidden(row))
        XCTAssertFalse(store.visibleSessions.contains { $0.id == created })
        XCTAssertTrue(listed().isEmpty, "still hidden after recovery")

        // Showing the parent again lists the tab; hiding it again hides it.
        await store.add(box.other).value
        await waitFor("refresh after adding") { store.phase == .ready }
        XCTAssertNil(store.settingsError)
        XCTAssertEqual(listed(), ["new-1"], "a legitimate unhide shows it")
        await store.hide(box.other).value
        XCTAssertTrue(listed().isEmpty, "hidden as soon as it is saved")
        await waitFor("refresh after hiding") { store.phase == .ready }
        XCTAssertNil(store.settingsError)
        XCTAssertTrue(listed().isEmpty)
        XCTAssertEqual(controller.activityItems.map(\.target), [.conversation("new-1")], "the terminal stays reachable")
        XCTAssertFalse(controller.activityItems.contains { $0.label.contains(box.other) || $0.label.contains(alias) },
                       "no hidden path in Activity")

        await waitFor("ready") { box.step == "ready\n" }
        try XCTUnwrap(controller.entry("new-1")).view.send(txt: "quit\r")
        await waitFor("ended") { controller.terminals.isEmpty }
    }

    /// Round 4, F1: a found session's alias is captured afresh whenever it is tracked again: an older capture (the alias
    /// has been retargeted since) is not trusted while that capture is pending, every Refresh captures it again, and a
    /// tracking capture that a newer Refresh superseded does not replace the Refresh's result. A non-hidden alias is
    /// shown once resolved. Synthetic session; nothing is launched.
    @MainActor func testTrackedAliasIsCapturedAfreshAndNotTrustedUntilThen() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        let fm = FileManager.default
        let rawThird = box.root.appendingPathComponent("Third").path
        try fm.createDirectory(atPath: rawThird, withIntermediateDirectories: true)
        let third = try XCTUnwrap(FolderPath.resolved(rawThird))
        let alias = box.root.appendingPathComponent("Moving Alias").path
        func point(to target: String) throws {
            if (try? fm.destinationOfSymbolicLink(atPath: alias)) != nil { try fm.removeItem(atPath: alias) }
            try fm.createSymbolicLink(atPath: alias, withDestinationPath: target)
        }
        try point(to: third)
        try JSONSerialization.data(withJSONObject: ["web_projects": ["hidden": [box.other]]])
            .write(to: URL(fileURLWithPath: box.home.path + "/config.json"))
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        let captures = heldCaptures(store)
        store.refresh()
        await waitFor("store") { store.phase == .ready }
        let session = LocalSession(id: created, cwd: box.project, project: alias, title: "Hidden title", interactive: true,
                                   lastActivity: nil, directory: box.home.sessionDirectory(created))
        func refresh() async {
            store.refresh()
            await waitFor("refresh") { !store.refreshing && store.phase == .ready }
        }

        XCTAssertTrue(store.hides(session), "never captured: hidden until resolved")
        await store.track([session]).value
        XCTAssertEqual(store.folder(alias), third)
        XCTAssertFalse(store.hides(session), "an alias of a visible folder is shown once resolved")

        // Untracked, retargeted to the hidden folder, tracked again: the older capture is not trusted meanwhile.
        store.track([])
        XCTAssertTrue(store.tracked.isEmpty && store.pendingTracked.isEmpty)
        XCTAssertTrue(store.hides(session))
        try point(to: box.other)
        captures.hold(next: 1)
        var before = captures.count
        var tracking = store.track([session])
        await waitFor("track capture") { captures.count == before + 1 }
        XCTAssertEqual(store.folder(alias), third, "the older capture is still there")
        XCTAssertTrue(store.hides(session), "but not trusted while the fresh one is pending")
        captures.release()
        await tracking.value
        XCTAssertEqual(store.folder(alias), box.other)
        XCTAssertTrue(store.hides(session))

        // Every Refresh captures tracked paths again, though no session lists them.
        try point(to: third)
        await refresh()
        XCTAssertEqual(store.folder(alias), third)
        XCTAssertFalse(store.hides(session))

        // A tracking capture taken before a newer Refresh, returned after it committed, does not replace its result.
        store.track([])
        captures.hold(next: 1)
        before = captures.count
        tracking = store.track([session])  // captures `third`, then is held
        await waitFor("track capture") { captures.count == before + 1 }
        try point(to: box.other)
        await refresh()
        XCTAssertTrue(store.pendingTracked.isEmpty, "the newer Refresh captured it")
        XCTAssertEqual(store.folder(alias), box.other)
        XCTAssertTrue(store.hides(session))
        captures.release()
        await tracking.value
        XCTAssertEqual(store.folder(alias), box.other, "the stale capture was dropped")
        XCTAssertTrue(store.hides(session))
    }

    // MARK: Round 5

    /// Review 4, F1: a project lists saved A and a new tab's found live B. Searching for A's full ID filters B's row out.
    /// While B's metadata is rewritten, the poll drops the match (keeping the found session) and a Refresh skips B, so no
    /// catalog row lists it; its retained title still stays out of that search, as its saved row would. Clearing the
    /// search shows its placeholder, and a search it matches shows it; after recovery the listed row is used again. A tab
    /// with nothing found keeps its placeholder whatever the search, and header tabs never depend on the search.
    /// Synthetic home and CLI; looks are delivered by hand.
    @MainActor func testUnlistedFoundSessionFollowsTheSearchThroughMetadataFailureAndRecovery() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        try box.session(old, cwd: box.project)  // saved A
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        func refresh() async {
            store.refresh()
            await waitFor("refresh") { !store.refreshing && store.phase == .ready }
        }
        await refresh()
        let controller = controller(box, rounds: Log<Int>())
        controller.sessionSyncInterval = 60  // looks are delivered by hand below
        controller.startNew(.init(folder: box.project, name: "Project", home: box.home), try box.plan(box.project),
                            known: [old])
        func deliverLook() throws {
            let target = try XCTUnwrap(controller.syncTargets().first { $0.id == "new-1" })
            controller.applySync(look(target.request), to: target)
        }
        /// The project's rows for a search as the sidebar builds them; a top row is a session ID or "placeholder <title>".
        func assertRows(_ query: String, top: [String], rest: [String], _ message: String) throws {
            let project = try XCTUnwrap(store.projects(matching: query).first { $0.folder == box.project },
                                        "listed for \(query); \(message)")
            let tabs = NewSessionRows.tabs(controller.terminals, in: store.info(project.folder), isHidden: { store.hides($0) })
            let split = NewSessionRows.split(tabs: tabs, sessions: project.sessions, listing: store.listing, query: query)
            XCTAssertEqual(split.top.map { $0.session?.id ?? "placeholder \($0.tab.title)" }, top, message)
            XCTAssertEqual(split.rest.map(\.id), rest, message)
            XCTAssertEqual(tabs.map(\.id), ["new-1"], "header tabs do not depend on the search; \(message)")
        }
        let searchA = old, shared = "20261216-20000"  // A's full ID; an ID prefix A and B share

        // Nothing found yet: the placeholder stays whatever the search.
        try assertRows(searchA, top: ["placeholder New session"], rest: [old], "unidentified placeholder")

        // B is found and listed: its saved row is used, and filtered like any other.
        let directory = box.home.sessionDirectory(created)
        let metadata = URL(fileURLWithPath: directory + "/session.json")
        let readable = try JSONSerialization.data(withJSONObject: ["id": created, "cwd": box.project, "interactive": true,
                                                                   "title": "Live title"])
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try readable.write(to: metadata)
        try deliverLook()
        XCTAssertEqual(controller.entry("new-1")?.discovered?.id, created)
        XCTAssertEqual(controller.entry("new-1")?.title, "Live title")
        await refresh()
        XCTAssertNotNil(store.listing.visible[created])
        try assertRows(searchA, top: [], rest: [old], "listed and filtered out by the search")
        try assertRows("", top: [created], rest: [old], "listed: its saved row in the tab's place")
        try assertRows(shared, top: [created], rest: [old], "listed and matching the search")
        try assertRows("Live title", top: [created], rest: [], "listed and matching by title")

        // Metadata rewrite: the poll drops the match but keeps the found session; the Refresh skips B.
        try Data("{".utf8).write(to: metadata)
        try deliverLook()
        XCTAssertTrue(controller.syncedSessions.isEmpty, "the poll dropped the match")
        XCTAssertEqual(controller.entry("new-1")?.discovered?.id, created, "the found session is retained")
        await refresh()
        XCTAssertFalse(store.sessions.contains { $0.id == created }, "the Refresh could not read it")
        XCTAssertNil(store.listing.visible[created])
        try assertRows(searchA, top: [], rest: [old], "the retained title does not match the search")
        try assertRows("", top: ["placeholder Live title"], rest: [old], "clearing the search shows its placeholder")
        try assertRows(shared, top: ["placeholder Live title"], rest: [old], "a search it matches shows its placeholder")

        // Recovery with the same metadata: listed again, and its saved row is used.
        try readable.write(to: metadata)
        try deliverLook()
        XCTAssertEqual(controller.syncedSessions.map(\.id), [created])
        await refresh()
        XCTAssertNotNil(store.listing.visible[created])
        try assertRows(searchA, top: [], rest: [old], "recovered and filtered out by the search")
        try assertRows("", top: [created], rest: [old], "recovered: its saved row")
        try assertRows(shared, top: [created], rest: [old], "recovered and matching the search")

        await waitFor("ready") { box.step == "ready\n" }
        try XCTUnwrap(controller.entry("new-1")).view.send(txt: "quit\r")
        await waitFor("ended") { controller.terminals.isEmpty }
    }
}

/// Synthetic session reads for the store: counts them, makes the next ones miss `created` (as a transient read failure
/// does) or wait until released (a slow Refresh).
private final class Flaky: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var reads = 0
    private var failures = 0
    private var holds = 0

    func fail(next count: Int) { lock.lock(); failures = count; lock.unlock() }
    func hold(next count: Int) { lock.lock(); holds = count; lock.unlock() }
    func release() { gate.signal() }
    func waitForRelease() { gate.wait() }

    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }

    /// Counts one read: whether it misses `created`, and whether it waits for `release`.
    func read() -> (fails: Bool, holds: Bool) {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        let fails = failures > 0, held = holds > 0
        if fails { failures -= 1 }
        if held { holds -= 1 }
        return (fails, held)
    }
}

extension SessionSyncTests {
    @MainActor func testRenameUpdatesOnlySelectedRecordAndProtectsConcurrentTitle() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        for id in [old, created] {
            try box.session(id, cwd: box.project)
            _ = try SessionRename.save("Shared", for: SessionDiscovery.load(home: box.home, id: id), home: box.home)
        }
        let saves = SettingsSaveGuard()
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], storage: MemoryPinStorage(), saveGuard: saves)
        store.refresh()
        await waitFor("initial load") { store.phase == .ready }
        let chosen = try XCTUnwrap(store.sessions.first { $0.id == old })
        var published: [LocalSession] = []
        let save = store.rename(chosen, to: "Specific") { published.append($0) }
        XCTAssertTrue(saves.isHolding)
        XCTAssertFalse(store.canChangeSettings)
        await save.value
        await waitFor("new catalog") { store.phase == .ready }
        XCTAssertFalse(saves.isHolding)
        XCTAssertEqual(published, [chosen.withTitle("Specific")])
        XCTAssertEqual(store.projects(matching: "specific").flatMap(\.sessions).map(\.id), [old])
        XCTAssertEqual(store.projects(matching: "shared").flatMap(\.sessions).map(\.id), [created])
        let updated = try XCTUnwrap(published.first)
        _ = try SessionRename.save("CLI title", for: updated, home: box.home)
        await store.rename(updated, to: "Stale") { _ in XCTFail("No publication on a failed save") }.value
        XCTAssertNotNil(store.settingsError)
        XCTAssertTrue(saves.failurePending)
        XCTAssertEqual(try SessionDiscovery.load(home: box.home, id: old).title, "CLI title")
        store.settingsError = nil
        XCTAssertFalse(saves.isHolding)
    }

    @MainActor func testRenameNewTabKeepsReservationAndRefusesLateScan() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = controller(box, rounds: Log<Int>())
        controller.sessionSyncInterval = 60
        controller.startNew(.init(folder: box.project, name: "Project", home: box.home), try box.plan(box.project), known: [])
        await waitFor("ready") { box.step == "ready\n" }
        let target = try XCTUnwrap(controller.syncTargets().first)
        let view = try XCTUnwrap(controller.terminal)
        view.send(txt: "create\r")
        await waitFor("created") { box.step == "create\n" }
        let session = try SessionDiscovery.load(home: box.home, id: created)
        let stale = NewSessionSync.Result(matches: [session], complete: true)
        controller.applySync(stale, to: target)
        let saved = try SessionRename.save("Manual title", for: session, home: box.home)
        controller.didRename(saved)
        controller.applySync(stale, to: target)
        XCTAssertEqual(controller.selected?.title, "Manual title")
        XCTAssertEqual(controller.syncedSessions, [saved])
        XCTAssertEqual(controller.reservation(matching: .capture(box.project))?.id, "new-1")
        XCTAssertNil(controller.selected?.sessionID)
        XCTAssertEqual(controller.selected?.serial, target.serial)
        let next = try XCTUnwrap(controller.syncTargets().first)
        controller.applySync(.init(matches: [saved.withTitle("Later title")], complete: true), to: next)
        XCTAssertEqual(controller.selected?.title, "Later title")
        view.send(txt: "quit\r")
        await waitFor("exit") { !controller.hasChild }

        // A rename during the first post-exit look must invalidate the old title, not the fence.
        let last = try XCTUnwrap(controller.syncTargets().first)
        XCTAssertTrue(last.final)
        XCTAssertEqual(last.serial, target.serial, "the same run, after its terminal was released")
        let final = try SessionRename.save("After exit", for: saved, home: box.home)
        controller.didRename(final)
        controller.applySync(.init(matches: [saved], candidates: [created]), to: last)
        XCTAssertEqual(controller.syncedSessions, [final], "the rename reached the ended tab's match")
        let retry = try XCTUnwrap(controller.syncTargets().first)
        XCTAssertEqual(retry.request.limit, [created])
        controller.applySync(.init(matches: [final, box.match(second)], candidates: [created, second]), to: retry)
        XCTAssertNil(controller.finishing("new-1"))
        XCTAssertEqual(controller.exitReturn?.session?.title, "After exit")
    }
}

extension SessionSyncTests {
    @MainActor func testPreviousSessionsNeverStoresInferredNewTabID() async throws {
        let box = try SyncBox()
        defer { box.remove() }
        _ = NSApplication.shared
        let controller = controller(box, rounds: Log<Int>())
        controller.launchNew(folder: box.project, name: "Project", home: box.home)
        await settle(controller)
        let view = try XCTUnwrap(controller.terminal)
        await waitFor("ready") { box.step == "ready\n" }
        view.send(txt: "create\r")
        await waitFor("discovered") { controller.selected?.shownSessionID == created }
        let name = "FreehandWorkspaceTests.NewTab.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { prefs.removePersistentDomain(forName: name) }
        var previous = PreviousSessions(home: box.home, defaults: prefs)
        previous.remember(controller.terminals)
        XCTAssertTrue(PreviousSessions(home: box.home, defaults: prefs).references.isEmpty)
        view.send(txt: "quit\r")
        await waitFor("exit") { !controller.hasChild }
    }
}
