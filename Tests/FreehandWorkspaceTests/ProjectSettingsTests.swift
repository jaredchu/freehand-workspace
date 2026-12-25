import AppKit
import XCTest
@testable import FreehandCore
@testable import FreehandWorkspace

/// Disposable FREEHAND_HOME, `config.json` and project folders in a temporary folder. Never the user's settings.
private final class SettingsBox {
    let root: URL
    let home: FreehandHome
    var configPath: String { home.path + "/config.json" }
    var lockPath: String { home.path + "/config.lock" }

    init(createHome: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("freehand-project-settings-tests-\(UUID().uuidString)")
        home = FreehandHome(path: root.appendingPathComponent("Freehand Home").path)
        try FileManager.default.createDirectory(atPath: createHome ? home.sessionsPath : root.path,
                                                withIntermediateDirectories: true)
    }

    /// Creates a folder and returns its canonical path, as the sidebar shows it.
    func folder(_ name: String) throws -> String {
        let path = root.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return try XCTUnwrap(FolderPath.resolved(path))
    }

    func link(_ name: String, to target: String) throws -> String {
        let path = root.appendingPathComponent(name).path
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
        return path
    }

    func write(_ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: configPath)) }

    var config: String? { try? String(contentsOfFile: configPath, encoding: .utf8) }

    var homeContents: Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []) }

    func inode(_ path: String) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    func session(_ id: String, cwd: String) throws {
        let directory = home.sessionDirectory(id)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["id": id, "cwd": cwd])
            .write(to: URL(fileURLWithPath: directory + "/session.json"))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private final class Log<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    func append(_ value: Value) { lock.lock(); stored.append(value); lock.unlock() }
    var values: [Value] { lock.lock(); defer { lock.unlock() }; return stored }
}

/// A JSON string token for a path.
private func q(_ path: String) -> String { "\"\(path)\"" }

final class ProjectSettingsTests: XCTestCase {
    private let ids = ["20261216-170000-aaaaaa", "20261216-170001-bbbbbb"]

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

    @MainActor func testTrashDoesNotRecoverConfirmedSession() async throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let project = try box.folder("project")
        try box.session(ids[0], cwd: project)
        let session = try SessionDiscovery.load(home: box.home, id: ids[0])
        let controller = ResumeController()
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], storage: MemoryPinStorage(),
                                 saveGuard: controller.settingsSaves)
        store.syncChanged([session])
        await waitFor("confirmed session") { store.phase == .ready }
        XCTAssertEqual(store.visibleSessions, [session])
        let request = try SessionTrash.prepare(session, home: box.home)
        await store.delete(request, resume: controller, scheduled: nil) {}.value
        await waitFor("post-trash refresh") { store.phase == .ready }
        XCTAssertTrue(store.visibleSessions.isEmpty)
        XCTAssertEqual(store.recoveryAttempts, 0, "An intentional deletion is not a missing sync result")
    }

    @MainActor func testTrashOnlyConfirmedSessionAndGuardQuitAndResume() async throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let project = try box.folder("project")
        for id in ids { try box.session(id, cwd: project) }
        let controller = ResumeController()
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], storage: MemoryPinStorage(),
                                 saveGuard: controller.settingsSaves)
        await refresh(store)
        let first = try SessionDiscovery.load(home: box.home, id: ids[0])
        let second = try SessionDiscovery.load(home: box.home, id: ids[1])
        store.showPreview(second.ref)
        let request = try SessionTrash.prepare(first, home: box.home)
        let running = ScheduledRun(jobID: "sample", outcome: .running, started: Date(), finished: nil)
        XCTAssertFalse(store.canDelete(first, resume: controller, scheduled: running))
        XCTAssertTrue(store.canDelete(first, resume: controller, scheduled: nil))
        var moved = false
        let task = store.delete(request, resume: controller, scheduled: nil) { moved = true }
        XCTAssertTrue(controller.settingsSaves.refuseQuit())
        XCTAssertTrue(store.settingsBusy)
        XCTAssertFalse(controller.canSwitch)
        controller.launch(first, home: box.home, destination: .embedded)
        XCTAssertFalse(controller.isBusy)
        XCTAssertFalse(store.canDelete(second, resume: controller, scheduled: nil))
        await task.value
        XCTAssertTrue(moved)
        XCTAssertFalse(controller.settingsSaves.isHolding)
        XCTAssertTrue(controller.canSwitch)
        XCTAssertEqual(store.visibleSessions, [second])
        await waitFor("post-trash refresh") { store.phase == .ready }
        XCTAssertEqual(store.preview(for: second.ref)?.session, second)
        XCTAssertTrue(store.notice?.contains(first.id) == true)
        XCTAssertFalse(store.canDelete(first, resume: controller, scheduled: nil))
        let next = try SessionTrash.prepare(second, home: box.home)
        await store.delete(next, resume: controller, scheduled: nil) {}.value
        await waitFor("last session removed") { store.phase == .ready }
        XCTAssertNil(store.previewRef)
        XCTAssertNil(store.heldPreview)
        XCTAssertTrue(store.visibleSessions.isEmpty)
    }

    @MainActor func testTrashRefusesActiveAndRunningSessionsAndReportsFailure() async throws {
        _ = NSApplication.shared
        let box = try SettingsBox()
        defer { box.remove() }
        let project = try box.folder("project")
        for id in ids { try box.session(id, cwd: project) }
        let controller = ResumeController()
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], storage: MemoryPinStorage(),
                                 saveGuard: controller.settingsSaves)
        await refresh(store)
        let first = try SessionDiscovery.load(home: box.home, id: ids[0])
        let second = try SessionDiscovery.load(home: box.home, id: ids[1])
        let request = try SessionTrash.prepare(first, home: box.home)
        let child = box.root.appendingPathComponent("fake-freehand")
        try Data("#!/bin/sh\nexec /bin/cat\n".utf8).write(to: child)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path)
        let plan = ResumePlan(sessionID: first.id, cwd: project, executable: child.path, freehandHome: box.home.path)
        controller.start(.init(session: first, home: box.home, destination: .embedded), plan, folder: .capture(project))
        XCTAssertNotNil(controller.entry(first.id))
        XCTAssertFalse(store.canDelete(first, resume: controller, scheduled: nil))
        XCTAssertFalse(store.canDelete(second, resume: controller, scheduled: nil), "/new can change the active session")
        await store.delete(request, resume: controller, scheduled: nil) { XCTFail("deleted live session") }.value
        XCTAssertNotNil(store.settingsError)
        store.settingsError = nil
        controller.stop(first.id)
        XCTAssertFalse(store.canDelete(first, resume: controller, scheduled: nil))
        await waitFor("terminal exit") { !controller.hasChild }
        if let target = controller.exitReturn {
            XCTAssertFalse(store.canDelete(second, resume: controller, scheduled: nil))
            controller.finishReturn(target.serial)
        }
        XCTAssertTrue(store.canDelete(second, resume: controller, scheduled: nil))
        let running = ScheduledRun(jobID: "sample", outcome: .running, started: Date(), finished: nil)
        let pending = try SessionTrash.prepare(second, home: box.home)
        await store.delete(pending, resume: controller, scheduled: running) { XCTFail("deleted running job") }.value
        XCTAssertNotNil(store.settingsError)
        store.settingsError = nil
        let unguarded = SessionStore(environment: ["FREEHAND_HOME": box.home.path], storage: MemoryPinStorage())
        await refresh(unguarded)
        XCTAssertFalse(unguarded.canDelete(first, resume: controller, scheduled: nil))
        let new = try NewSessionLauncher.prepare(folder: project, home: box.home, executable: child.path)
        controller.startNew(.init(folder: project, name: "Test", home: box.home), new)
        let fresh = try XCTUnwrap(controller.terminals.first)
        XCTAssertNil(fresh.shownSessionID)
        XCTAssertFalse(store.canDelete(first, resume: controller, scheduled: nil))
        controller.stop(fresh.id)
        await waitFor("fresh session exit") { !controller.hasChild && controller.finishing.isEmpty }
        if let target = controller.exitReturn { controller.finishReturn(target.serial) }
        try FileManager.default.createDirectory(atPath: box.home.path + "/trash/" + first.id,
                                                withIntermediateDirectories: true)
        await store.delete(request, resume: controller, scheduled: nil) { XCTFail("replaced Trash entry") }.value
        XCTAssertTrue(controller.settingsSaves.failurePending)
        XCTAssertFalse(store.settingsBusy)
        XCTAssertNotNil(store.settingsError)
        XCTAssertEqual(Set(store.visibleSessions.map(\.id)), Set(ids))
        XCTAssertEqual(try SessionDiscovery.sessionIDs(home: box.home), Set(ids))
        store.settingsError = nil
        XCTAssertFalse(controller.settingsSaves.isHolding)
    }

    private func assertRefused(_ change: ProjectSettings.Change, _ box: SettingsBox, _ expected: ProjectSettingsError,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ProjectSettings.apply(change, home: box.home), file: file, line: line) {
            XCTAssertEqual($0 as? ProjectSettingsError, expected, file: file, line: line)
        }
    }

    /// An indented file like Freehand's, with settings the app does not use. Only the list tokens vary.
    private func document(added: [String], hidden: [String]) -> String {
        func list(_ items: [String]) -> String {
            items.isEmpty ? "[]" : "[\n" + items.map { "      " + $0 }.joined(separator: ",\n") + "\n    ]"
        }
        return """
        {
          "model": "synthetic-model",
          "projects": {
            "/trusted": {"trusted": true}
          },
          "web_projects": {
            "added": \(list(added)),
            "future": {"keep": [1.50, 1e2]},
            "hidden": \(list(hidden))
          },
          "zeta": 12345678901234567890
        }

        """
    }

    /// Hide and add move a folder between the lists, matching aliases and lexical variants, and leave every other byte
    /// as it was: other settings, unknown fields, key order, number spelling, entries the reader skips, formatting.
    func testHideAndAddChangeOnlyListMembership() throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let alpha = try box.folder("alpha"), beta = try box.folder("beta")
        let betaAlias = try box.link("beta alias", to: beta)
        let gone = box.root.path + "/gone"
        try box.write(document(added: [q(alpha), "5", q("rel"), q(betaAlias)], hidden: [q(gone)]))

        var outcome = try ProjectSettings.apply(.hide(alpha), home: box.home)
        XCTAssertTrue(outcome.changed)
        XCTAssertEqual(outcome.path, alpha)
        XCTAssertEqual(box.config, document(added: ["5", q("rel"), q(betaAlias)], hidden: [q(gone), q(alpha)]))
        XCTAssertEqual(outcome.projects, WebProjects(added: [betaAlias], hidden: [gone, alpha]))

        // The sidebar's canonical folder also removes an added alias of it.
        outcome = try ProjectSettings.apply(.hide(beta), home: box.home)
        XCTAssertEqual(box.config, document(added: ["5", q("rel")], hidden: [q(gone), q(alpha), q(beta)]))

        // Adding (through a trailing slash) shows it again and stores the canonical path once.
        outcome = try ProjectSettings.apply(.add(alpha + "/"), home: box.home)
        XCTAssertEqual(outcome.path, alpha)
        XCTAssertEqual(box.config, document(added: ["5", q("rel"), q(alpha)], hidden: [q(gone), q(beta)]))
        XCTAssertEqual(WebProjectsConfig.load(home: box.home), .loaded(WebProjects(added: [alpha], hidden: [gone, beta])))

        // Nothing to change: nothing is written.
        let inode = box.inode(box.configPath)
        outcome = try ProjectSettings.apply(.add(alpha), home: box.home)
        XCTAssertFalse(outcome.changed)
        XCTAssertEqual(box.inode(box.configPath), inode)
        XCTAssertEqual(box.config, document(added: ["5", q("rel"), q(alpha)], hidden: [q(gone), q(beta)]))

        XCTAssertEqual(box.homeContents, ["sessions", "config.json", "config.lock"], "no temporary file is left")
        let mode = try FileManager.default.attributesOfItem(atPath: box.configPath)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: alpha), [], "nothing is written to a project")
    }

    /// A missing FREEHAND_HOME and config.json are created; a missing folder can be hidden; the next change is merged.
    func testFreshHomeIsCreated() throws {
        let box = try SettingsBox(createHome: false)
        defer { box.remove() }
        let gone = box.root.path + "/not there"
        let extra = try box.folder("extra")
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.home.path))

        let outcome = try ProjectSettings.apply(.hide(gone + "/"), home: box.home)
        XCTAssertEqual(outcome.path, gone)
        XCTAssertEqual(box.config, "{\n  \"web_projects\": {\n    \"hidden\": [\n      \(q(gone))\n    ]\n  }\n}\n")
        XCTAssertEqual(box.homeContents, ["config.json", "config.lock"])
        let mode = try FileManager.default.attributesOfItem(atPath: box.configPath)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)

        try ProjectSettings.apply(.add(extra), home: box.home)
        XCTAssertEqual(box.config, "{\n  \"web_projects\": {\n    \"hidden\": [\n      \(q(gone))\n    ],\n    \"added\": [\n      \(q(extra))\n    ]\n  }\n}\n")
        XCTAssertEqual(box.homeContents, ["config.json", "config.lock"])
    }

    /// Null and missing sections and lists, single-line files, escaped keys, duplicates and no-op changes.
    func testMissingNullAndDuplicateEntries() throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let p = try box.folder("p")
        let pAlias = try box.link("p alias", to: p)
        let other = "/nonexistent-freehand-test/q"
        let (P, Q) = (q(p), q(other))
        let cases: [(String, ProjectSettings.Change, String)] = [
            (#"{"web_projects": null, "model": "x"}"#, .add(p), #"{"web_projects": {"added": [\#(P)]}, "model": "x"}"#),
            (#"{"web_projects": {"hidden": null, "added": null}}"#, .hide(p), #"{"web_projects": {"hidden": [\#(P)], "added": null}}"#),
            (#"{"web_projects": {}}"#, .add(p), #"{"web_projects": {"added": [\#(P)]}}"#),
            (#"{"model": "x"}"#, .hide(p), #"{"model": "x", "web_projects": {"hidden": [\#(P)]}}"#),
            ("{}", .hide(p), "{\n  \"web_projects\": {\n    \"hidden\": [\n      \(P)\n    ]\n  }\n}"),
            (#"{"web_projects": {"hidden": []}}"#, .hide(p), #"{"web_projects": {"hidden": [\#(P)]}}"#),
            (#"{"web_projects": {"added": [\#(q(p + "/")), \#(P), \#(q(pAlias)), \#(Q), 7], "hidden": [\#(P), \#(P)]}}"#, .add(pAlias),
             #"{"web_projects": {"added": [\#(Q), 7, \#(P)], "hidden": []}}"#)
        ]
        for (input, change, expected) in cases {
            try box.write(input)
            XCTAssertTrue(try ProjectSettings.apply(change, home: box.home).changed, input)
            XCTAssertEqual(box.config, expected, input)
        }

        // Already the last entry, with no other path to the folder: unchanged.
        let unchanged = #"{"web_projects":{"hidden":[\#(Q),\#(P)],"added":["rel"]}}"#
        try box.write(unchanged)
        let outcome = try ProjectSettings.apply(.hide(p), home: box.home)
        XCTAssertFalse(outcome.changed)
        XCTAssertEqual(outcome.projects, WebProjects(added: [], hidden: [other, p]))
        XCTAssertEqual(box.config, unchanged)
    }

    /// Malformed, wrongly typed, ambiguous, unsafe or oversized settings are never replaced, and nothing is left behind.
    func testRefusesToReplaceInvalidOrUnsafeFiles() throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let p = try box.folder("p")
        let invalid = [
            "", "{ secret-token", "[]", "\"text\"", "null", "\u{FEFF}{}", #"{"a": 1} trailing"#, #"{"a": NaN}"#,
            #"{"web_projects": []}"#, #"{"web_projects": "x"}"#, #"{"web_projects": {"added": "/a"}}"#,
            #"{"web_projects": {"hidden": {}}}"#, #"{"web_projects": {"hidden": 1}}"#,
            #"{"web_projects": {}, "web_projects": {}}"#, #"{"web_projects": {"added": [], "added": []}}"#
        ]
        for text in invalid {
            try box.write(text)
            for change in [ProjectSettings.Change.hide(p), .add(p)] {
                assertRefused(change, box, .malformed(box.configPath))
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: box.configPath)), Data(text.utf8), text)
            }
        }
        XCTAssertFalse(ProjectSettingsError.malformed(box.configPath).errorDescription!.contains("secret-token"))
        XCTAssertEqual(box.homeContents, ["sessions", "config.json", "config.lock"])

        try box.write("{\"pad\": \"" + String(repeating: "x", count: 1 << 20) + "\"}")
        assertRefused(.add(p), box, .tooLarge(box.configPath))
        let nearlyFull = "{\"pad\": \"" + String(repeating: "x", count: (1 << 20) - 15) + "\"}"
        try box.write(nearlyFull)
        assertRefused(.add(p), box, .tooLarge(box.configPath))
        XCTAssertEqual(box.config, nearlyFull, "an output over 1 MB is not written either")

        let elsewhere = box.root.path + "/elsewhere.json"
        try Data("{}".utf8).write(to: URL(fileURLWithPath: elsewhere))
        try FileManager.default.removeItem(atPath: box.configPath)
        try FileManager.default.createSymbolicLink(atPath: box.configPath, withDestinationPath: elsewhere)
        assertRefused(.hide(p), box, .unsafeFile(box.configPath))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: box.configPath), elsewhere)
        XCTAssertEqual(try String(contentsOfFile: elsewhere, encoding: .utf8), "{}")

        try FileManager.default.removeItem(atPath: box.configPath)
        try FileManager.default.createDirectory(atPath: box.configPath, withIntermediateDirectories: false)
        assertRefused(.hide(p), box, .unsafeFile(box.configPath))

        try FileManager.default.removeItem(atPath: box.configPath)
        try box.write("{}")
        try FileManager.default.removeItem(atPath: box.lockPath)
        try FileManager.default.createSymbolicLink(atPath: box.lockPath, withDestinationPath: elsewhere)
        assertRefused(.hide(p), box, .unsafeFile(box.lockPath))
        XCTAssertEqual(box.config, "{}")
        XCTAssertEqual(try String(contentsOfFile: elsewhere, encoding: .utf8), "{}")
        XCTAssertEqual(box.homeContents, ["sessions", "config.json", "config.lock"])
    }

    /// Paths that cannot be stored, or folders that cannot be added, are refused before anything is opened or created.
    func testRefusesInvalidTargets() throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let file = box.root.path + "/file"
        try Data().write(to: URL(fileURLWithPath: file))
        assertRefused(.add("relative/folder"), box, .invalidFolder("relative/folder"))
        assertRefused(.hide("relative"), box, .invalidFolder("relative"))
        assertRefused(.hide("/a/../b"), box, .invalidFolder("/a/../b"))
        assertRefused(.hide("/a\nb"), box, .invalidFolder("/a b"))
        assertRefused(.add(box.root.path + "/missing"), box, .folderUnavailable(box.root.path + "/missing"))
        assertRefused(.add(file), box, .folderUnavailable(file))
        XCTAssertThrowsError(try ProjectSettings.apply(.hide("/x"), home: FreehandHome(path: "relative"))) {
            XCTAssertEqual($0 as? ProjectSettingsError, .invalidHome("relative"))
        }
        XCTAssertThrowsError(try ProjectSettings.apply(.hide("/x"), home: FreehandHome(path: file))) {
            XCTAssertEqual($0 as? ProjectSettingsError, .invalidHome(file))
        }
        XCTAssertEqual(box.homeContents, ["sessions"], "nothing is created")
    }

    /// Freehand's lock is honoured: while it is held the change is refused unchanged; once released it goes through;
    /// concurrent changes are serialized and none is lost.
    func testConfigLockSerializesChanges() throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let p = try box.folder("p")
        try box.write("{}")
        let holder = open(box.lockPath, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(holder, 0)
        defer { close(holder) }
        XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0)  // what Freehand does while it saves

        XCTAssertThrowsError(try ProjectSettings.apply(.hide(p), home: box.home, lockAttempts: 3, retryInterval: 0.01)) {
            XCTAssertEqual($0 as? ProjectSettingsError, .busy(box.lockPath))
        }
        XCTAssertEqual(box.config, "{}")

        // Released while the change is retrying.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { flock(holder, LOCK_UN) }
        XCTAssertTrue(try ProjectSettings.apply(.hide(p), home: box.home, lockAttempts: 500, retryInterval: 0.01).changed)
        XCTAssertEqual(WebProjectsConfig.load(home: box.home), .loaded(WebProjects(hidden: [p])))

        let folders = try (0..<8).map { try box.folder("concurrent \($0)") }
        let failures = Log<String>()
        DispatchQueue.concurrentPerform(iterations: folders.count) { index in
            do { try ProjectSettings.apply(.add(folders[index]), home: box.home) } catch { failures.append("\(error)") }
        }
        XCTAssertEqual(failures.values, [])
        let lists = try XCTUnwrap(WebProjectsConfig.load(home: box.home).projects)
        XCTAssertEqual(Set(lists.added), Set(folders))
        XCTAssertEqual(lists.added.count, folders.count)
        XCTAssertEqual(lists.hidden, [p])
        XCTAssertEqual(box.homeContents, ["sessions", "config.json", "config.lock"])
    }

    /// The store saves only on request, after config.json has been read; the sidebar changes once the file is saved and
    /// refreshes; pins and sessions are kept; adding never pins.
    @MainActor func testStoreHidesAndAddsWithoutTouchingPinsOrSessions() async throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let visible = try box.folder("visible"), secret = try box.folder("secret"), extra = try box.folder("extra")
        try box.session(ids[0], cwd: visible)
        try box.session(ids[1], cwd: secret)
        let storage = MemoryPinStorage()
        let key = ProjectPins.keyPrefix + box.home.path
        storage.setStrings([secret], forKey: key)
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent", storage: storage)

        XCTAssertFalse(store.canChangeSettings, "not before config.json has been read")
        await store.hide(secret).value
        await refresh(store)
        XCTAssertEqual(box.homeContents, ["sessions"], "reading creates nothing")
        XCTAssertNil(store.settingsError)
        XCTAssertTrue(store.canChangeSettings)
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [secret, visible])

        await store.hide(secret).value
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible], "hidden as soon as it is saved")
        await waitFor("refresh after hiding") { store.phase == .ready }
        XCTAssertEqual(WebProjectsConfig.load(home: box.home), .loaded(WebProjects(hidden: [secret])))
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible])
        XCTAssertEqual(store.pinned, [secret], "the pin is kept")
        XCTAssertEqual(storage.values, [key: [secret]])
        XCTAssertEqual(store.sessions.count, 2, "sessions are not deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: box.home.sessionDirectory(ids[1]) + "/session.json"))

        // Adding through an alias shows the hidden (pinned) folder again; a new folder is listed but not pinned.
        let alias = try box.link("secret alias", to: secret)
        await store.add(alias).value
        await waitFor("refresh after adding") { store.phase == .ready }
        XCTAssertEqual(WebProjectsConfig.load(home: box.home), .loaded(WebProjects(added: [secret], hidden: [])))
        await store.add(extra).value
        await waitFor("refresh after adding") { store.phase == .ready }
        let projects = store.projects(matching: "")
        XCTAssertEqual(projects.map(\.folder), [secret, visible, extra])
        XCTAssertEqual(projects.map(\.fromConfig), [false, false, true])
        XCTAssertEqual(store.pinned, [secret], "adding never pins")
        XCTAssertEqual(storage.values, [key: [secret]])
        XCTAssertNil(store.settingsError)
        XCTAssertEqual(box.homeContents, ["sessions", "config.json", "config.lock"])
    }

    /// A failed save changes nothing: not the file, not the sidebar; the alert names the file but not its contents.
    @MainActor func testStoreFailureChangesNothing() async throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let visible = try box.folder("visible")
        try box.session(ids[0], cwd: visible)
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        await refresh(store)
        try box.write("{ secret-token")

        await store.hide(visible).value
        XCTAssertEqual(store.settingsError, describe(ProjectSettingsError.malformed(box.configPath)))
        XCTAssertFalse(store.settingsError?.contains("secret-token") ?? true)
        XCTAssertEqual(box.config, "{ secret-token")
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible])
        XCTAssertEqual(store.phase, .ready, "no refresh after a failure")
        XCTAssertFalse(store.settingsBusy)
        XCTAssertNil(store.notice, "no success notice after a failure")
        // The error is not replaced or buried by another save: none starts until it is dismissed.
        XCTAssertFalse(store.canChangeSettings)
        store.applySettings = { _, _ in XCTFail("no save before the error is dismissed"); throw CancellationError() }
        await store.add(visible).value
        await store.hide(visible).value
        XCTAssertEqual(store.settingsError, describe(ProjectSettingsError.malformed(box.configPath)))
        store.settingsError = nil  // dismissing the inline error
        XCTAssertTrue(store.canChangeSettings)
    }

    /// One save at a time; nothing changes before it lands; a Refresh that read config.json before the save does not
    /// overwrite the saved lists when it finishes later.
    @MainActor func testOverlappingSavesAndRefreshes() async throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let visible = try box.folder("visible"), secret = try box.folder("secret")
        try box.session(ids[0], cwd: visible)
        try box.session(ids[1], cwd: secret)
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        await refresh(store)
        XCTAssertEqual(Set(store.projects(matching: "").map(\.folder)), [visible, secret])

        let gate = DispatchSemaphore(value: 0)
        store.applySettings = { change, home in
            gate.wait()
            return try ProjectSettings.apply(change, home: home)
        }
        let first = store.hide(secret)
        XCTAssertTrue(store.settingsBusy)
        XCTAssertFalse(store.canChangeSettings)
        await store.add(visible).value  // ignored while a save is pending
        XCTAssertEqual(Set(store.projects(matching: "").map(\.folder)), [visible, secret], "nothing changes before the save")

        let captures = Log<Int>(), returned = Log<Int>()
        let stall = DispatchSemaphore(value: 0)
        store.captureFolders = { paths, stamp in
            captures.append(1)
            if captures.values.count == 1 {
                stall.wait()
                returned.append(1)
            }
            return FolderSnapshot.capture(paths, stamp: stamp)
        }
        store.refresh()  // reads config.json now, before the save, then stalls
        await waitFor("stalled refresh") { captures.values.count == 1 }

        gate.signal()
        await first.value
        XCTAssertFalse(store.settingsBusy)
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible])
        await waitFor("refresh after saving") { store.phase == .ready }

        stall.signal()
        await waitFor("stale refresh") { returned.values.count == 1 }
        try await Task.sleep(nanoseconds: 200_000_000)  // lets the superseded refresh reach its (discarded) commit
        XCTAssertEqual(store.webProjects, WebProjects(hidden: [secret]))
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible])
        XCTAssertEqual(WebProjectsConfig.load(home: box.home), .loaded(WebProjects(hidden: [secret])),
                       "the add requested while busy was not saved")
        XCTAssertNil(store.settingsError)
    }

    /// Regression (review-1/F1): with no terminal running, Quit through the real `AppDelegate` termination path is
    /// refused from the moment Hide or Add is requested (before the save's first suspension) until it has been saved, and
    /// after a failure until its alert is acknowledged; the window cannot be closed meanwhile. Once saved or acknowledged,
    /// Quit is answered at once. No save starts while a quit is pending, and a store without a guard holds nothing.
    @MainActor func testQuitIsRefusedWhileAProjectListSaveIsPendingOrUnacknowledged() async throws {
        _ = NSApplication.shared
        let box = try SettingsBox()
        defer { box.remove() }
        let visible = try box.folder("visible"), secret = try box.folder("secret")
        try box.session(ids[0], cwd: visible)
        try box.session(ids[1], cwd: secret)
        let controller = ResumeController()
        let replies = Log<Bool>()
        controller.replyToQuit = { replies.append($0) }
        let delegate = AppDelegate()
        delegate.controller = controller
        func quit() -> NSApplication.TerminateReply { delegate.applicationShouldTerminate(NSApplication.shared) }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        controller.window = window
        let saves = controller.settingsSaves
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage(), saveGuard: saves)
        await refresh(store)
        XCTAssertFalse(saves.isHolding)
        XCTAssertTrue(window.styleMask.contains(.closable))

        let gate = DispatchSemaphore(value: 0)
        let entered = Log<Int>()
        store.applySettings = { change, home in
            entered.append(1)
            gate.wait()  // config.lock held, as by Freehand
            return try ProjectSettings.apply(change, home: home)
        }

        // Hide: held synchronously, before the task has run at all.
        let hide = store.hide(secret)
        XCTAssertTrue(saves.isHolding)
        XCTAssertFalse(window.styleMask.contains(.closable), "the window cannot close while saving")
        XCTAssertEqual(quit(), .terminateCancel, "Quit right after confirming Hide is refused")
        XCTAssertEqual(saves.quitRefusal, SettingsSaveGuard.savingRefusal)
        await waitFor("save waiting for the lock") { entered.values.count == 1 }
        XCTAssertEqual(quit(), .terminateCancel, "Quit while the save waits is refused")
        XCTAssertNil(box.config, "nothing saved yet")
        gate.signal()
        await hide.value
        XCTAssertEqual(WebProjectsConfig.load(home: box.home), .loaded(WebProjects(hidden: [secret])), "the hide completed")
        XCTAssertFalse(saves.isHolding)
        XCTAssertNil(saves.quitRefusal, "the refusal clears once saved")
        XCTAssertTrue(window.styleMask.contains(.closable))
        await waitFor("refresh after hiding") { store.phase == .ready }
        XCTAssertEqual(quit(), .terminateNow, "after success, Quit is answered at once")

        // Add that fails: refused while saving and until the failure is acknowledged.
        try box.write("{ secret-token")
        let add = store.add(visible)
        XCTAssertEqual(quit(), .terminateCancel, "Quit right after choosing Add is refused")
        XCTAssertFalse(window.styleMask.contains(.closable))
        gate.signal()
        await add.value
        XCTAssertEqual(store.settingsError, describe(ProjectSettingsError.malformed(box.configPath)))
        XCTAssertEqual(box.config, "{ secret-token")
        XCTAssertTrue(saves.isHolding, "the failure is held until it is acknowledged")
        XCTAssertFalse(window.styleMask.contains(.closable), "the window cannot close before the failure is seen")
        XCTAssertEqual(quit(), .terminateCancel)
        XCTAssertEqual(saves.quitRefusal, SettingsSaveGuard.failureRefusal)
        store.settingsError = nil  // dismissing the inline error
        XCTAssertFalse(saves.isHolding)
        XCTAssertNil(saves.quitRefusal)
        XCTAssertTrue(window.styleMask.contains(.closable))
        XCTAssertEqual(quit(), .terminateNow)
        XCTAssertTrue(replies.values.isEmpty, "no deferred quit reply")
        XCTAssertEqual(entered.values.count, 2)

        // No save starts while a quit is pending.
        let pending = SettingsSaveGuard()
        pending.isQuitting = { true }
        let quitting = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                    storage: MemoryPinStorage(), saveGuard: pending)
        quitting.applySettings = { _, _ in XCTFail("no save while quitting"); throw CancellationError() }
        await refresh(quitting)
        await quitting.add(visible).value
        XCTAssertFalse(quitting.settingsBusy)
        XCTAssertFalse(pending.isHolding)

        // A store without a guard (as in other tests) registers nothing, even after a failure.
        let unguarded = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                     storage: MemoryPinStorage())
        await refresh(unguarded)
        await unguarded.add(visible).value
        XCTAssertNotNil(unguarded.settingsError)
        XCTAssertFalse(saves.isHolding)
        XCTAssertEqual(quit(), .terminateNow)
    }

    /// Regression (review-2/F1): a Hide save waits for the lock while a confirmed Resume in Terminal is still re-checking.
    /// Quit is refused for the save, yet it still cancels the re-check: once the re-check returns, Terminal is not opened,
    /// and the save completes. Synthetic session and opener only; nothing is launched.
    @MainActor func testRefusedQuitDuringSaveStillCancelsAPendingRecheck() async throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let visible = try box.folder("visible"), secret = try box.folder("secret")
        try box.session(ids[0], cwd: visible)
        try box.session(ids[1], cwd: secret)
        let controller = ResumeController()
        let replies = Log<Bool>()
        controller.replyToQuit = { replies.append($0) }
        let saves = controller.settingsSaves
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage(), saveGuard: saves)
        await refresh(store)

        let session = LocalSession(id: ids[0], cwd: visible, project: nil, title: "Synthetic", interactive: true,
                                   lastActivity: nil, directory: box.home.sessionDirectory(ids[0]))
        let plan = ResumePlan(sessionID: ids[0], cwd: visible, executable: "/bin/freehand", freehandHome: box.home.path)
        let checks = Log<Int>()
        let opened = Log<ResumePlan>()
        let recheckGate = DispatchSemaphore(value: 0)
        controller.prepare = { _, _ in
            checks.append(1)
            if checks.values.count == 2 { recheckGate.wait() }  // hold the re-check after confirmation
            return plan
        }
        controller.openTerminalApp = { opened.append($0) }
        let saveGate = DispatchSemaphore(value: 0)
        let entered = Log<Int>()
        store.applySettings = { change, home in
            entered.append(1)
            saveGate.wait()  // config.lock held, as by Freehand
            return try ProjectSettings.apply(change, home: home)
        }

        let hide = store.hide(secret)
        XCTAssertTrue(saves.isHolding)
        await waitFor("save waiting for the lock") { entered.values.count == 1 }
        let target = ResumeController.Target(session: session, home: box.home, destination: .terminalApp)
        controller.request(session, home: box.home, destination: .terminalApp)
        await controller.work?.value
        XCTAssertEqual(controller.phase, .confirming(target, plan), controller.error ?? "")
        controller.confirm()
        XCTAssertEqual(controller.phase, .launching(target, plan))
        await waitFor("re-check") { checks.values.count == 2 }

        XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child to confirm"); return false }, .terminateCancel,
                       "Quit is refused while the save runs")
        XCTAssertEqual(saves.quitRefusal, SettingsSaveGuard.savingRefusal)
        XCTAssertEqual(controller.phase, .idle, "the re-check is cancelled even though Quit was refused")
        XCTAssertFalse(controller.quitPending)

        recheckGate.signal()
        await controller.work?.value  // the re-check finishes after the quit and is discarded
        XCTAssertTrue(opened.values.isEmpty, "Terminal is never opened after the refused quit")
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.error)

        saveGate.signal()
        await hide.value
        XCTAssertNil(store.settingsError)
        XCTAssertEqual(WebProjectsConfig.load(home: box.home), .loaded(WebProjects(hidden: [secret])), "the save completed")
        XCTAssertFalse(saves.isHolding)
        await waitFor("refresh after hiding") { store.phase == .ready }
        XCTAssertEqual(controller.prepareToQuit { _ in XCTFail("no child to confirm"); return false }, .terminateNow)
        XCTAssertTrue(opened.values.isEmpty)
        XCTAssertTrue(replies.values.isEmpty, "no deferred quit reply")
        XCTAssertEqual(checks.values.count, 2)
    }

    /// Regression (F1): the sidebar captured canonical folder A. Before Hide is confirmed, A is renamed and its path
    /// becomes a link to an unrelated project B that is in `added`. Hiding A is refused and changes neither B nor the
    /// file. Once A's path no longer exists it is hidden by that path, and a stable canonical folder is hidden as before.
    func testHideRefusesACapturedFolderThatNowResolvesElsewhere() throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let fm = FileManager.default
        let a = try box.folder("project a"), b = try box.folder("project b")
        let original = document(added: [q(b)], hidden: [])
        try box.write(original)
        try fm.moveItem(atPath: a, toPath: a + " renamed")
        try fm.createSymbolicLink(atPath: a, withDestinationPath: b)

        assertRefused(.hide(a), box, .folderChanged(a))
        XCTAssertEqual(box.config, original, "B stays added and nothing is hidden")
        XCTAssertEqual(WebProjectsConfig.load(home: box.home), .loaded(WebProjects(added: [b])))

        try fm.removeItem(atPath: a)
        XCTAssertTrue(try ProjectSettings.apply(.hide(a), home: box.home).changed, "a missing folder can be hidden")
        XCTAssertEqual(box.config, document(added: [q(b)], hidden: [q(a)]), "B is still added")
        XCTAssertTrue(try ProjectSettings.apply(.hide(b), home: box.home).changed)
        XCTAssertEqual(box.config, document(added: [], hidden: [q(a), q(b)]))
    }

    /// Regression (F1): Add checks its chosen folder again after waiting for the lock. An alias retargeted to another
    /// folder, a folder replaced at the chosen path, or one removed, is refused with the file unchanged; a folder that did
    /// not change is added.
    func testAddRevalidatesTheChosenFolderAfterWaitingForTheLock() throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let fm = FileManager.default
        let a = try box.folder("project a"), b = try box.folder("project b")
        let alias = try box.link("project alias", to: a)
        let original = document(added: [], hidden: [q(b)])
        try box.write(original)
        func add(_ path: String, whileWaiting change: () throws -> Void) throws -> ProjectSettings.Outcome {
            try ProjectSettings.apply(.add(path), home: box.home, lockAttempts: 1, retryInterval: 0, whileLocked: change)
        }

        XCTAssertThrowsError(try add(alias) {
            try fm.removeItem(atPath: alias)
            try fm.createSymbolicLink(atPath: alias, withDestinationPath: b)
        }) { XCTAssertEqual($0 as? ProjectSettingsError, .folderChanged(alias)) }
        XCTAssertEqual(box.config, original, "B stays hidden and A is not added")

        XCTAssertThrowsError(try add(a) {
            try fm.moveItem(atPath: a, toPath: a + " renamed")
            try fm.createDirectory(atPath: a, withIntermediateDirectories: false)
        }) { XCTAssertEqual($0 as? ProjectSettingsError, .folderChanged(a)) }
        XCTAssertEqual(box.config, original)

        XCTAssertThrowsError(try add(a) { try fm.removeItem(atPath: a) }) {
            XCTAssertEqual($0 as? ProjectSettingsError, .folderUnavailable(a))
        }
        XCTAssertEqual(box.config, original)

        // Unchanged while waiting (the alias now leads to B): B is added and shown again.
        let outcome = try add(alias) {}
        XCTAssertEqual(outcome.path, b)
        XCTAssertEqual(box.config, document(added: [q(b)], hidden: []))
    }

    /// Regression (F2): A's session is hidden by A's canonical path. Another writer replaces that entry with an alias of A
    /// that the sidebar never captured, then the user adds unrelated C. While the Refresh after the save is stalled (as on
    /// a slow volume), A stays hidden and unsearchable; once the Refresh commits the saved lists with their own captures,
    /// A is still hidden through the alias and C is listed.
    @MainActor func testSavedListsWaitForTheirFolderCaptures() async throws {
        let box = try SettingsBox()
        defer { box.remove() }
        let a = try box.folder("project a"), visible = try box.folder("visible"), c = try box.folder("project c")
        try box.session(ids[0], cwd: a)
        try box.session(ids[1], cwd: visible)
        try box.write(document(added: [], hidden: [q(a)]))
        let store = SessionStore(environment: ["FREEHAND_HOME": box.home.path], userHome: "/nonexistent",
                                 storage: MemoryPinStorage())
        await refresh(store)
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible])

        let alias = try box.link("project a alias", to: a)
        try box.write(document(added: [], hidden: [q(alias)]))  // another writer; no Refresh here
        XCTAssertFalse(store.folders.contains(alias))
        let gate = DispatchSemaphore(value: 0)
        let entered = Log<Int>()
        store.captureFolders = { paths, stamp in
            entered.append(1)
            gate.wait()
            return FolderSnapshot.capture(paths, stamp: stamp)
        }

        await store.add(c).value
        XCTAssertNil(store.settingsError)
        XCTAssertEqual(WebProjectsConfig.load(home: box.home), .loaded(WebProjects(added: [c], hidden: [alias])),
                       "the saved file keeps the other writer's alias")
        await waitFor("stalled refresh") { entered.values.count == 1 }
        XCTAssertEqual(store.phase, .loading)
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible], "A stays hidden while the Refresh is pending")
        XCTAssertTrue(store.projects(matching: "project a").isEmpty)
        XCTAssertEqual(store.visibleSessions.map(\.id), [ids[1]])

        gate.signal()
        await waitFor("refresh after adding") { store.phase == .ready }
        XCTAssertEqual(store.webProjects, WebProjects(added: [c], hidden: [alias]))
        XCTAssertEqual(store.projects(matching: "").map(\.folder), [visible, c])
        XCTAssertEqual(store.visibleSessions.map(\.id), [ids[1]])
        XCTAssertNil(store.settingsError)
    }
}
