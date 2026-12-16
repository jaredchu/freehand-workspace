import XCTest
@testable import FreehandCore
@testable import FreehandWorkspace

/// Synthetic FREEHAND_HOME with a synthetic `config.json` and project folders, in a temporary folder.
private final class ConfigBox {
    let root: URL
    let home: FreehandHome
    var configPath: String { home.path + "/config.json" }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("freehand-web-projects-tests-\(UUID().uuidString)")
        home = FreehandHome(path: root.appendingPathComponent("Freehand Home").path)
        try FileManager.default.createDirectory(atPath: home.sessionsPath, withIntermediateDirectories: true)
    }

    /// Creates a folder and returns its canonical path, as the sidebar shows it.
    func folder(_ name: String) throws -> String {
        let path = root.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return try XCTUnwrap(FolderPath.resolved(path))
    }

    func writeConfig(_ object: Any) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: URL(fileURLWithPath: configPath))
    }

    func writeConfig(raw: String) throws { try Data(raw.utf8).write(to: URL(fileURLWithPath: configPath)) }

    func session(_ id: String, cwd: String, project: String? = nil) throws {
        let directory = home.sessionDirectory(id)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        var fields: [String: Any] = ["id": id, "cwd": cwd]
        if let project { fields["project"] = project }
        try JSONSerialization.data(withJSONObject: fields).write(to: URL(fileURLWithPath: directory + "/session.json"))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

final class WebProjectsTests: XCTestCase {
    private let ids = ["20261216-160000-aaaaaa", "20261216-160001-bbbbbb", "20261216-160002-cccccc"]

    @MainActor private func waitFor(_ what: String, timeout: TimeInterval = 15, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("Timed out waiting for \(what)") }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @MainActor private func refresh(_ store: SessionStore) async {
        store.refresh()
        await waitFor("refresh") { store.phase == .ready }
    }

    func testParseReadsOnlyWebProjectsAndSkipsInvalidEntries() {
        func parse(_ text: String) -> WebProjects? { WebProjectsConfig.parse(Data(text.utf8)) }
        XCTAssertEqual(parse("{}"), .empty)
        XCTAssertEqual(parse(#"{"web_projects": null, "model": "x", "projects": {"/trusted": {"trusted": true}}}"#), .empty,
                       "the projects trust map is not a project list")
        XCTAssertEqual(parse(#"{"web_projects": {"added": null}}"#), .empty)
        XCTAssertEqual(parse(#"{"web_projects": {"added": ["/a//b/", "rel", 5, null, "/a/b", "/c\nd", "/e"], "hidden": ["/h"], "future": 1}}"#),
                       WebProjects(added: ["/a/b", "/e"], hidden: ["/h"]))
        for invalid in ["", "not json", "[]", #"{"web_projects": []}"#, #"{"web_projects": {"added": "/a"}}"#,
                        #"{"web_projects": {"hidden": {}}}"#] {
            XCTAssertNil(parse(invalid), invalid)
        }
    }

    func testLoadIsBoundedAndRefusesLinksAndNonRegularFiles() throws {
        let box = try ConfigBox()
        defer { box.remove() }
        func load() -> WebProjectsConfig.Loaded { WebProjectsConfig.load(home: box.home) }
        XCTAssertEqual(load(), .absent)
        XCTAssertEqual(WebProjectsConfig.load(home: FreehandHome(path: box.root.path + "/no home")), .absent)

        try box.writeConfig(["web_projects": ["added": ["/x"]]])
        XCTAssertEqual(load(), .loaded(WebProjects(added: ["/x"])))

        try box.writeConfig(raw: "{\"pad\": \"" + String(repeating: "x", count: 1 << 20) + "\"}")
        XCTAssertEqual(load(), .invalid, "larger than 1 MB")

        let elsewhere = box.root.path + "/elsewhere.json"
        try Data(#"{"web_projects": {"hidden": ["/x"]}}"#.utf8).write(to: URL(fileURLWithPath: elsewhere))
        try FileManager.default.removeItem(atPath: box.configPath)
        try FileManager.default.createSymbolicLink(atPath: box.configPath, withDestinationPath: elsewhere)
        XCTAssertEqual(load(), .invalid, "a symbolic link is refused")

        try FileManager.default.removeItem(atPath: box.configPath)
        try FileManager.default.createDirectory(atPath: box.configPath, withIntermediateDirectories: false)
        XCTAssertEqual(load(), .invalid, "not a regular file")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: box.home.path)), ["sessions", "config.json"],
                       "nothing is created")
    }

    func testLastAdditionWinsAndWorktreeDoesNotDuplicateItsProject() throws {
        let data = Data(#"{"web_projects":{"added":["/a","/b","/a/","/project"]}}"#.utf8)
        let lists = try XCTUnwrap(WebProjectsConfig.parse(data))
        let tree = LocalSession(id: ids[0], cwd: "/worktree", project: "/project", title: nil,
                                interactive: true, lastActivity: nil, directory: "/sessions/" + ids[0])
        let rows = ProjectCatalog.entries(sessions: [tree], pinned: [], canonical: [:], missing: [],
                                          matching: "", added: lists.added)
        XCTAssertEqual(rows.map(\.folder), ["/worktree", "/a", "/b"])
        XCTAssertEqual(rows.first?.sessions.first?.cwd, "/worktree")
    }

    func testCatalogOrdersDeduplicatesHidesAndSearchesAddedFolders() {
        func session(_ id: String, _ cwd: String, project: String? = nil, age: TimeInterval) -> LocalSession {
            LocalSession(id: id, cwd: cwd, project: project, title: "t", interactive: true,
                         lastActivity: Date(timeIntervalSince1970: 10_000 - age), directory: "/x/" + id)
        }
        let worktree = session("20261201-100000-bbbbbb", "/w/tree-1", project: "/w/secret", age: 2)
        let sessions = [session("20261201-100000-aaaaaa", "/w/recent", age: 1), worktree,
                        session("20261201-100000-cccccc", "/w/older", age: 3),
                        session("20261201-100000-dddddd", "/w/secret", age: 4)]
        let canonical = ["/w/alias-recent": "/w/recent"]
        let pinned = ["/w/pinned", "/w/secret"]
        let added = ["/w/first-added", "/w/alias-recent", "/w/pinned", "/w/second-added", "/w/secret"]
        func entries(_ query: String, hidden: [String] = ["/w/secret/"]) -> [ProjectEntry] {
            ProjectCatalog.entries(sessions: sessions, pinned: pinned, canonical: canonical, missing: [], matching: query,
                                   added: added, hidden: hidden)
        }

        let all = entries("")
        XCTAssertEqual(all.map(\.folder), ["/w/pinned", "/w/recent", "/w/older", "/w/second-added", "/w/first-added"],
                       "pins, then sessions by recency, then unrepresented added folders newest first; hidden wins")
        XCTAssertEqual(all.map(\.fromConfig), [false, false, false, true, true])
        XCTAssertEqual(all.map(\.isPinned), [true, false, false, false, false], "added folders are not pins")
        XCTAssertEqual(all.flatMap(\.sessions).map(\.id), ["20261201-100000-aaaaaa", "20261201-100000-cccccc"])
        XCTAssertTrue(ProjectCatalog.isHidden(worktree, hiddenFolders: ["/w/secret"], canonical: canonical),
                      "a worktree whose project is hidden is hidden")
        XCTAssertEqual(worktree.cwd, "/w/tree-1", "its cwd is kept for resume")

        XCTAssertEqual(entries("second").map(\.folder), ["/w/second-added"])
        XCTAssertEqual(entries("added").map(\.folder), ["/w/second-added", "/w/first-added"])
        XCTAssertTrue(entries("secret").isEmpty, "hidden folders and sessions never match a search")
        XCTAssertTrue(entries("bbbbbb").isEmpty)

        XCTAssertEqual(entries("", hidden: []).map(\.folder),
                       ["/w/pinned", "/w/secret", "/w/recent", "/w/tree-1", "/w/older", "/w/second-added", "/w/first-added"],
                       "without hidden folders, an added folder already pinned is not listed twice")
    }

    /// Refresh reads config.json each time: added folders appear (existing, sessionless, unless already listed), hidden
    /// folders and worktree sessions disappear from the list, search, preview lookup and count, a hidden pin is kept
    /// and explained, a broken file shows a generic warning and keeps the last good lists, and removing the file
    /// shows everything again. The file is never written.
    @MainActor func testStoreAppliesConfigOnRefreshAndKeepsLastGoodListsOnFailure() async throws {
        let box = try ConfigBox()
        defer { box.remove() }
        let visible = try box.folder("visible")
        let secret = try box.folder("secret")
        let worktree = try box.folder("secret-worktree")
        let empty = try box.folder("empty added")
        let alias = box.root.path + "/visible alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: visible)
        let gone = box.root.path + "/gone"
        try box.session(ids[0], cwd: visible)
        try box.session(ids[1], cwd: secret)
        try box.session(ids[2], cwd: worktree, project: secret)
        let storage = MemoryPinStorage()
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent", storage: storage)

        await refresh(store)
        XCTAssertNil(store.configWarning)
        XCTAssertEqual(store.visibleSessions.count, 3, "no config.json: nothing hidden")

        let web: [String: Any] = ["added": [empty, alias, gone, secret], "hidden": [secret + "/"], "future": true]
        let config: [String: Any] = ["model": "synthetic", "projects": [secret: ["trusted": true]], "web_projects": web]
        try box.writeConfig(config)
        await refresh(store)
        XCTAssertNil(store.configWarning)
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible, empty])
        XCTAssertEqual(store.projects(matching: "").map(\.fromConfig), [false, true])
        XCTAssertEqual(store.visibleSessions.map(\.id), [ids[0]])
        XCTAssertEqual(store.sessions.count, 3, "hidden sessions are filtered, not dropped")
        let hiddenWorktree = try XCTUnwrap(store.sessions.first { $0.id == ids[2] })
        XCTAssertTrue(store.isHidden(hiddenWorktree))
        XCTAssertEqual(hiddenWorktree.cwd, worktree)
        XCTAssertEqual(store.projects(matching: "empty").map(\.folder), [empty])
        XCTAssertTrue(store.projects(matching: "secret").isEmpty)

        // Pinning a hidden folder stores the pin, keeps it hidden and says so.
        await store.pin(secret).value
        XCTAssertEqual(store.pinned, [secret])
        XCTAssertEqual(store.notice, SessionStore.hiddenPinNotice)
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible, empty])
        store.notice = nil

        // A broken file: generic warning, last good lists kept (hidden stays hidden), nothing written.
        try box.writeConfig(raw: "{ not json")
        await refresh(store)
        XCTAssertEqual(store.configWarning, SessionStore.configWarningText)
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible, empty])
        XCTAssertEqual(store.visibleSessions.map(\.id), [ids[0]])
        XCTAssertEqual(try String(contentsOfFile: box.configPath, encoding: .utf8), "{ not json")
        XCTAssertEqual(storage.values, [ProjectPins.keyPrefix + box.home.path: [secret]])

        // No file: nothing hidden or added; the stored pin reappears first.
        try FileManager.default.removeItem(atPath: box.configPath)
        await refresh(store)
        XCTAssertNil(store.configWarning)
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [secret, worktree, visible])
        XCTAssertEqual(store.visibleSessions.count, 3)
    }

    /// With no sessions and no pins, an added folder alone fills the sidebar (so no empty-state overlay).
    @MainActor func testAddedFolderAloneIsListed() async throws {
        let box = try ConfigBox()
        defer { box.remove() }
        let added = try box.folder("only added")
        try box.writeConfig(["web_projects": ["added": [added, box.root.path + "/gone"]]])
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        await refresh(store)
        XCTAssertTrue(store.sessions.isEmpty && store.pinned.isEmpty)
        let projects = store.projects(matching: "")
        XCTAssertEqual(projects.map(\.folder), [added], "a missing added folder is not listed")
        XCTAssertTrue(projects[0].sessions.isEmpty && projects[0].fromConfig && !projects[0].missing)
    }

    /// Regression (review-0/F2): an added folder merged with a session group recorded through an alias is found by its
    /// canonical folder and by its configured path, in either alias direction, without becoming a pin, a config-only
    /// row or a duplicate, and hidden still wins.
    func testAddedFolderMergedWithAliasSessionsIsSearchable() {
        func session(_ id: String, _ cwd: String, age: TimeInterval) -> LocalSession {
            LocalSession(id: id, cwd: cwd, project: nil, title: "t", interactive: true,
                         lastActivity: Date(timeIntervalSince1970: 10_000 - age), directory: "/x/" + id)
        }
        // Session cwd is an alias of the added folder; and an added alias of a session's real folder.
        let sessions = [session("20261201-100000-aaaaaa", "/w/alias", age: 1),
                        session("20261201-100000-bbbbbb", "/w/other-real", age: 2)]
        let canonical = ["/w/alias": "/w/real", "/w/other-link": "/w/other-real"]
        let added = ["/w/real", "/w/other-link"]
        func entries(_ query: String, pinned: [String] = [], hidden: [String] = []) -> [ProjectEntry] {
            ProjectCatalog.entries(sessions: sessions, pinned: pinned, canonical: canonical, missing: [], matching: query,
                                   added: added, hidden: hidden)
        }

        let all = entries("")
        XCTAssertEqual(all.map(\.folder), ["/w/real", "/w/other-real"], "merged by canonical folder, no added-only rows")
        XCTAssertEqual(all.map(\.fromConfig), [false, false])
        XCTAssertEqual(all.map(\.isPinned), [false, false], "added folders are not pins")

        let real = entries("/w/real")
        XCTAssertEqual(real.map(\.folder), ["/w/real"], "the configured canonical folder finds the alias-cwd group")
        XCTAssertEqual(real.first.map { $0.fromConfig || $0.isPinned }, false)
        XCTAssertEqual(entries("other-link").map(\.folder), ["/w/other-real"], "the configured alias path finds it too")
        XCTAssertEqual(entries("other-real").map(\.folder), ["/w/other-real"])
        XCTAssertTrue(entries("no such folder").isEmpty)

        // Hidden wins, by either path.
        XCTAssertTrue(entries("/w/real", hidden: ["/w/alias"]).isEmpty)
        XCTAssertTrue(entries("other-link", hidden: ["/w/other-real"]).isEmpty)

        // Also pinned: one row, still pinned through its own path, not marked as config-only.
        let pinned = entries("/w/real", pinned: ["/w/real"])
        XCTAssertEqual(pinned.map(\.folder), ["/w/real"])
        XCTAssertEqual(pinned.map(\.isPinned), [true])
        XCTAssertEqual(pinned.map(\.fromConfig), [false])
    }

    /// Regression (review-0/F1): a stored pin that config.json hides is never listed, searched or actionable while the
    /// first config-aware snapshot is pending (here its folder capture is held, as on a slow volume). Later refreshes
    /// keep the last committed catalog until they commit.
    @MainActor func testHiddenStoredPinIsNotListedBeforeTheFirstSnapshot() async throws {
        let box = try ConfigBox()
        defer { box.remove() }
        let visible = try box.folder("visible")
        let secret = try box.folder("secret")
        try box.session(ids[0], cwd: visible)
        try box.writeConfig(["web_projects": ["hidden": [secret]]])
        let storage = MemoryPinStorage()
        let key = ProjectPins.keyPrefix + box.home.path
        storage.setStrings([secret, visible], forKey: key)
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent", storage: storage)
        let gate = DispatchSemaphore(value: 0)
        let entered = Log<Int>()
        store.captureFolders = { paths, stamp in
            entered.append(1)
            gate.wait()
            return FolderSnapshot.capture(paths, stamp: stamp)
        }

        XCTAssertEqual(store.pinned, [secret, visible], "stored pins are loaded at launch")
        XCTAssertFalse(store.configured)
        XCTAssertTrue(store.projects(matching: "").isEmpty, "nothing is listed before the first refresh")
        XCTAssertTrue(store.projects(matching: "secret").isEmpty)

        store.refresh()
        await waitFor("first capture") { entered.values.count == 1 }
        XCTAssertEqual(store.phase, .loading)
        XCTAssertFalse(store.configured)
        XCTAssertTrue(store.projects(matching: "").isEmpty, "the hidden pin is not shown while the first snapshot is pending")
        XCTAssertTrue(store.projects(matching: "secret").isEmpty)

        gate.signal()
        await waitFor("first refresh") { store.phase == .ready }
        XCTAssertTrue(store.configured)
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible])
        XCTAssertTrue(store.projects(matching: "secret").isEmpty)
        XCTAssertEqual(store.pinned, [secret, visible], "the hidden pin is kept")
        XCTAssertEqual(storage.values, [key: [secret, visible]])

        // A later refresh keeps the committed catalog while it is pending.
        store.refresh()
        await waitFor("second capture") { entered.values.count == 2 }
        XCTAssertEqual(store.phase, .loading)
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible], "the previous catalog stays listed")
        gate.signal()
        await waitFor("second refresh") { store.phase == .ready }
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible])
    }
}

private final class Log<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    func append(_ value: Value) { lock.lock(); stored.append(value); lock.unlock() }
    var values: [Value] { lock.lock(); defer { lock.unlock() }; return stored }
}
