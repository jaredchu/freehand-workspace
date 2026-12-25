import XCTest
@testable import FreehandCore

final class ProjectTests: XCTestCase {
    var fixture: Fixture!

    override func setUpWithError() throws { fixture = try Fixture() }
    override func tearDown() { fixture.remove() }

    private func executable() throws -> String {
        let path = try fixture.folder("bin dir") + "/freehand"
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    func testFolderPathNormalizationAndAliases() throws {
        XCTAssertEqual(FolderPath.normalized("/a//b/./c/"), "/a/b/c")
        XCTAssertEqual(FolderPath.normalized("/"), "/")
        XCTAssertEqual(FolderPath.normalized("/a/../b"), "/a/../b", "`..` is kept for the launch checks to refuse")
        XCTAssertNil(FolderPath.normalized("relative/x"))
        XCTAssertNil(FolderPath.normalized("/a\nb"))
        XCTAssertEqual(FolderPath.canonical("/nonexistent-freehand-test//x/"), "/nonexistent-freehand-test/x")

        let real = try fixture.folder("projects/app")
        let alias = fixture.root.path + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: real)
        let resolved = try XCTUnwrap(FolderPath.resolved(real))
        XCTAssertEqual(FolderPath.canonical(alias), resolved)
        XCTAssertEqual(FolderPath.canonical(real + "/"), resolved)
        XCTAssertEqual(FolderIdentity(path: alias), FolderIdentity(path: real))
        XCTAssertNotNil(FolderIdentity(path: real))
        XCTAssertNotEqual(FolderIdentity(path: real), FolderIdentity(path: fixture.root.path))
        XCTAssertNil(FolderIdentity(path: real + "/missing"))
        XCTAssertNil(FolderIdentity(path: try executable()), "a file is not a folder")
        XCTAssertEqual(FolderPath.displayName(real), "app")
    }

    func testPinsAreScopedByHomeDedupedAndValidated() throws {
        let storage = MemoryPinStorage()
        let pins = ProjectPins(home: FreehandHome(path: "/h/a"), storage: storage)
        let app = try fixture.folder("app")
        let alias = fixture.root.path + "/app alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: app)
        let canonical = try XCTUnwrap(FolderPath.resolved(app))
        XCTAssertEqual(pins.pin(app), [canonical])
        XCTAssertEqual(pins.pin(app + "/"), [canonical], "pinning the same folder twice changes nothing")
        XCTAssertEqual(pins.pin(alias), [canonical], "an alias is the same folder")
        XCTAssertEqual(pins.pin("relative/folder"), [canonical])
        let missing = fixture.root.path + "/not yet"
        XCTAssertEqual(pins.pin(missing), [canonical, missing])
        XCTAssertEqual(storage.values.keys.sorted(), [ProjectPins.keyPrefix + "/h/a"], "only one key, scoped by FREEHAND_HOME")
        XCTAssertTrue(ProjectPins(home: FreehandHome(path: "/h/b"), storage: storage).load().isEmpty)
        XCTAssertEqual(ProjectPins(home: FreehandHome(path: "/h/a"), storage: storage).load(), [canonical, missing])

        XCTAssertEqual(pins.unpin(missing), [canonical])
        XCTAssertEqual(pins.unpin("/never/pinned"), [canonical])

        // Values written by something else are sanitized on load.
        storage.setStrings(["rel", "/x//y/", "/x/y", "/bad\u{202E}name", "/z"], forKey: pins.key)
        XCTAssertEqual(pins.load(), ["/x/y", "/z"])

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: app), [], "nothing is written to a project")
    }

    /// The real adapter against a throwaway suite that is deleted afterwards; never the app's or anyone's settings.
    func testUserDefaultsAdapterWithDisposableSuite() throws {
        let suite = "freehand-workspace-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = FreehandHome(path: fixture.homePath)
        let folder = try fixture.folder("pinned")
        ProjectPins(home: home, storage: DefaultsPinStorage(defaults)).pin(folder)
        XCTAssertEqual(defaults.stringArray(forKey: ProjectPins.keyPrefix + home.path), [FolderPath.canonical(folder)])
        XCTAssertEqual(ProjectPins(home: home, storage: DefaultsPinStorage(defaults)).load(), [FolderPath.canonical(folder)])
        XCTAssertEqual(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(ProjectPins.keyPrefix) }.count, 1)
    }

    private func session(_ id: String, _ cwd: String, project: String?, title: String, age: TimeInterval) -> LocalSession {
        LocalSession(id: id, cwd: cwd, project: project, title: title, interactive: true,
                     lastActivity: Date(timeIntervalSince1970: 10_000 - age), directory: "/x/" + id)
    }

    func testCatalogMergesAliasesPinsAndDistinguishesSameNames() throws {
        let one = try fixture.folder("one/app"), two = try fixture.folder("two/app"), other = try fixture.folder("other")
        let alias = fixture.root.path + "/alias-app"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: one)
        let gone = fixture.root.path + "/gone"
        let sessions = [
            session("20261201-100000-aaaaaa", one, project: "App", title: "Trace delay", age: 1),
            session("20261201-100000-bbbbbb", alias, project: nil, title: "Via alias", age: 2),
            session("20261201-100000-cccccc", two + "/", project: "App", title: "Fix build", age: 3)
        ]
        let pinned = [other, one, gone]
        let canonical = ProjectCatalog.canonicalFolders(sessions.map(\.cwd) + pinned)
        let missing = Set(pinned.filter { !FolderPath.isDirectory($0) })
        XCTAssertEqual(missing, [gone])
        func entries(_ query: String) -> [ProjectEntry] {
            ProjectCatalog.entries(sessions: sessions, pinned: pinned, canonical: canonical, missing: missing, matching: query)
        }

        let all = entries("")
        let c = { (path: String) in FolderPath.canonical(path) }
        XCTAssertEqual(all.map(\.folder), [c(other), c(one), gone, c(two)], "pinned first in pin order, then by recency")
        XCTAssertEqual(Set(all.map(\.folder)).count, all.count, "no duplicate groups")
        XCTAssertEqual(all[1].sessions.map(\.id), ["20261201-100000-aaaaaa", "20261201-100000-bbbbbb"], "aliases merge")
        XCTAssertEqual(all[1].pinnedPath, one)
        XCTAssertEqual([all[1].name, all[3].name], ["App", "App"])
        XCTAssertEqual([all[1].disambiguation, all[3].disambiguation], ["one", "two"], "same names show their parent folder")
        XCTAssertEqual(all[0].name, "other")
        XCTAssertNil(all[0].disambiguation)
        XCTAssertTrue(all[0].sessions.isEmpty && all[0].isPinned && !all[0].missing, "an empty pinned folder is listed")
        XCTAssertTrue(all[2].missing && all[2].isPinned, "a missing pinned folder stays visible so it can be unpinned")
        XCTAssertFalse(all[3].isPinned)

        // Filtering: sessions by their fields; pinned projects also by name or folder.
        XCTAssertEqual(entries("Fix build").map(\.folder), [c(two)])
        XCTAssertEqual(entries("other").map(\.folder), [c(other)])
        XCTAssertEqual(entries("gone").map(\.folder), [gone])
        XCTAssertEqual(entries("bbbbbb").map { $0.sessions.map(\.id) }, [["20261201-100000-bbbbbb"]])
        XCTAssertEqual(entries("bbbbbb").first?.disambiguation, "one", "labels do not change while searching")
        XCTAssertTrue(entries("no such thing").isEmpty)

        // Same name and same parent name: the full path tells them apart.
        let twins = [session("20261201-100000-dddddd", "/x/one/app", project: "App", title: "a", age: 1),
                     session("20261201-100000-eeeeee", "/y/one/app", project: "App", title: "b", age: 2)]
        let labels = ProjectCatalog.entries(sessions: twins, pinned: [], canonical: [:], missing: [], matching: "")
            .map(\.disambiguation)
        XCTAssertEqual(labels, ["/x/one/app", "/y/one/app"])
    }

    func testFolderSnapshotMergesByStampAndReservationRuleIsPure() throws {
        let real = try XCTUnwrap(FolderPath.resolved(try fixture.folder("launch")))
        let other = try XCTUnwrap(FolderPath.resolved(try fixture.folder("other")))
        let alias = fixture.root.path + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: real)
        let gone = fixture.root.path + "/gone"

        let older = FolderSnapshot.capture([alias, gone + "/"], stamp: 1)
        XCTAssertEqual(older.canonical(alias), real)
        XCTAssertEqual(older.info(real).identity, FolderIdentity(path: real), "canonical paths are captured too")
        XCTAssertTrue(older.isMissing(gone + "/") && older.isMissing(gone))
        XCTAssertFalse(older.isMissing("/never/captured"), "unknown is not missing")
        XCTAssertEqual(older.info("/never//captured/"), .unresolved("/never//captured/"))
        XCTAssertEqual(older.canonical("/never//captured/"), "/never/captured")

        // A later capture wins per path; an earlier one never replaces it.
        try FileManager.default.createDirectory(atPath: gone, withIntermediateDirectories: false)
        let newer = FolderSnapshot.capture([gone], stamp: 2)
        var merged = newer
        merged.merge(older)
        XCTAssertFalse(merged.isMissing(gone))
        XCTAssertTrue(merged.isMissing(gone + "/"), "paths only the older capture had are kept")
        XCTAssertEqual(older.captured(after: 1), FolderSnapshot())
        XCTAssertTrue(newer.captured(after: 1).contains(gone))

        // The launch rule: same path, lexical form, canonical path or identity captured at launch; never the target
        // a path links to later.
        let plan = NewSessionPlan(cwd: real, executable: "/bin/freehand", freehandHome: "/h",
                                  folder: try XCTUnwrap(FolderIdentity(path: real)))
        XCTAssertTrue(plan.reserves(.unresolved(real + "/")))
        XCTAssertTrue(plan.reserves(.capture(alias)))
        XCTAssertFalse(plan.reserves(.unresolved(alias)))
        XCTAssertFalse(plan.reserves(.capture(other)))
        let renamed = real + " renamed"
        try FileManager.default.moveItem(atPath: real, toPath: renamed)
        try FileManager.default.createSymbolicLink(atPath: real, withDestinationPath: other)
        XCTAssertTrue(plan.reserves(.capture(renamed)), "the renamed launch folder keeps its identity")
        XCTAssertTrue(plan.reserves(.capture(real)), "the launch path itself stays reserved")
        XCTAssertFalse(plan.reserves(.capture(other)), "the folder the launch path now links to is not")
        XCTAssertFalse(plan.reserves(.capture(alias)), "nor an alias that now resolves through the new link")
    }

    func testNewSessionPlanIsBareFreehandInTheCanonicalFolder() throws {
        let folder = try XCTUnwrap(FolderPath.resolved(try fixture.folder("Client's New Project")))
        let executable = try executable()
        let home = FreehandHome(path: fixture.homePath)
        let plan = try NewSessionLauncher.prepare(folder: folder, home: home, executable: executable)
        XCTAssertEqual(NewSessionPlan.embeddedLauncher, "/usr/bin/env")
        XCTAssertEqual(plan.embeddedArguments, ["-C", folder, executable], "no --resume, no -p, no prompt, no shell")
        XCTAssertEqual(plan.embeddedEnvironment(from: ["PATH": "/bin", "TERM_PROGRAM": "Apple_Terminal", "PWD": "/old",
                                                       "FREEHAND_HOME": "/old", "SYNTHETIC_TOKEN": "keep"]),
                       ["FREEHAND_HOME=\(home.path)", "PATH=/bin:\((NSHomeDirectory() as NSString).appendingPathComponent(".local/bin"))", "PWD=\(folder)", "SYNTHETIC_TOKEN=keep", "TERM=xterm-256color"])
        XCTAssertEqual(try NewSessionLauncher.prepare(folder: folder, home: home, executable: executable), plan)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [], "the check creates nothing")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["sessions"])

        // FREEHAND_HOME may not exist yet: Freehand creates it.
        let unborn = FreehandHome(path: fixture.root.path + "/new home")
        XCTAssertEqual(try NewSessionLauncher.prepare(folder: folder, home: unborn, executable: executable).freehandHome, unborn.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unborn.path))

        // A folder replaced after the check (same path, another folder) no longer matches the plan.
        try FileManager.default.moveItem(atPath: folder, toPath: folder + " (old)")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        XCTAssertNotEqual(try NewSessionLauncher.prepare(folder: folder, home: home, executable: executable), plan)
    }

    func testNewSessionRefusesAmbiguousOrUnsafeValues() throws {
        let executable = try executable()
        let home = FreehandHome(path: fixture.homePath)
        let raw = try fixture.folder("project")
        let folder = try XCTUnwrap(FolderPath.resolved(raw))
        func prepare(_ folder: String, home: FreehandHome? = nil, executable custom: String?? = nil) throws -> NewSessionPlan {
            try NewSessionLauncher.prepare(folder: folder, home: home ?? FreehandHome(path: fixture.homePath),
                                           executable: custom ?? executable)
        }
        assertFails(try prepare(folder + "\nrm")) { $0 == .controlCharacters("project folder") }
        assertFails(try prepare(folder + "\u{202E}")) { $0 == .controlCharacters("project folder") }
        assertFails(try prepare("relative")) { $0 == .folderUnavailable("relative") }
        assertFails(try prepare(folder + "/missing")) { $0 == .folderUnavailable(folder + "/missing") }
        assertFails(try prepare(executable)) { $0 == .folderUnavailable(executable) }
        assertFails(try prepare(folder + "/../project")) { $0 == .folderParentComponent(folder + "/../project") }

        let alias = fixture.root.path + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: folder)
        assertFails(try prepare(alias)) { $0 == .folderNotCanonical(alias, resolved: folder) }
        assertFails(try prepare(folder + "/")) { $0 == .folderNotCanonical(folder + "/", resolved: folder) }
        if raw != folder {  // the temporary folder is usually reached through /var -> /private/var
            assertFails(try prepare(raw)) { $0 == .folderNotCanonical(raw, resolved: folder) }
        }

        assertFails(try prepare(folder, home: FreehandHome(path: "relative"))) { $0 == .homeNotAbsolute("relative") }
        assertFails(try prepare(folder, home: FreehandHome(path: executable))) { $0 == .homeNotFolder(executable) }
        assertFails(try prepare(folder, home: FreehandHome(path: home.path + "\t"))) { $0 == .controlCharacters("FREEHAND_HOME path") }
        assertFails(try prepare(folder, executable: .some(nil))) { $0 == .executableNotFound }
        assertFails(try prepare(folder, executable: "/opt/a=b/freehand")) {
            if case .executableUnsafe = $0 { return true } else { return false }
        }
        assertFails(try prepare(folder, executable: "freehand")) {
            if case .executableUnsafe = $0 { return true } else { return false }
        }
        assertFails(try prepare(folder, executable: folder)) { $0 == .executableNotFound }
    }
}
