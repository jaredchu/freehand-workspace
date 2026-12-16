import XCTest
@testable import FreehandCore

final class DiscoveryTests: XCTestCase {
    var fixture: Fixture!

    override func setUpWithError() throws { fixture = try Fixture() }
    override func tearDown() { fixture.remove() }

    func testSessionIDValidation() {
        XCTAssertTrue(SessionID.isValid("20261216-140312-a1b2c3"))
        for invalid in ["20261216-140312-A1B2C3", "20261216-140312-a1b2c", "20261216-140312-a1b2c3d", "20261216_140312-a1b2c3",
                        "../20261216-140312-a1", "20261216-140312-a1b2c3\n", "٢٠٢٦١٢١٦-140312-a1b2c3", ""] {
            XCTAssertFalse(SessionID.isValid(invalid), invalid)
        }
        XCTAssertEqual(SessionID.fallbackTitle("20261216-140312-a1b2c3"), "Session 2026-12-16 14:03 · a1b2c3")
    }

    func testHomeResolution() throws {
        XCTAssertEqual(try FreehandHome.resolve(environment: ["FREEHAND_HOME": "/srv/fh home"], userHome: "/Users/x").path, "/srv/fh home")
        XCTAssertEqual(try FreehandHome.resolve(environment: ["FREEHAND_HOME": ""], userHome: "/Users/x").path, "/Users/x/.freehand")
        XCTAssertEqual(try FreehandHome.resolve(environment: [:], userHome: "/Users/x").sessionsPath, "/Users/x/.freehand/sessions")
        assertFails(try FreehandHome.resolve(environment: ["FREEHAND_HOME": "relative"], userHome: "/Users/x")) {
            $0 == .homeNotAbsolute("relative")
        }
    }

    func testDiscoveryListsValidSessionsAndSkipsBadOnes() throws {
        let older = "20261201-100000-aaaaaa", newer = "20261202-100000-bbbbbb"
        try fixture.session(older, metadata: ["id": older, "cwd": "/work/harbor", "project": "Harbor", "title": "Fix build"],
                            journal: [user("hi")])
        try fixture.session(newer, metadata: ["id": newer, "cwd": "/work/orchard", "project": NSNull(), "interactive": false],
                            journal: [user("hi")])
        try fixture.setJournalDate(older, Date(timeIntervalSince1970: 1_000))
        try fixture.setJournalDate(newer, Date(timeIntervalSince1970: 2_000))

        let mismatch = "20261203-100000-cccccc"
        try fixture.session(mismatch, metadata: ["id": "20261203-100000-ccccc0", "cwd": "/work"])
        let malformed = "20261204-100000-dddddd"
        try FileManager.default.createDirectory(atPath: fixture.sessionDirectory(malformed), withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: URL(fileURLWithPath: fixture.sessionDirectory(malformed) + "/session.json"))
        let relative = "20261205-100000-eeeeee"
        try fixture.session(relative, metadata: ["id": relative, "cwd": "work/relative"])
        let linkedDirectory = "20261206-100000-ffffff"
        try FileManager.default.createSymbolicLink(atPath: fixture.sessionDirectory(linkedDirectory),
                                                   withDestinationPath: fixture.sessionDirectory(older))
        let linkedMetadata = "20261207-100000-000000"
        let elsewhere = try fixture.folder("elsewhere")
        try JSONSerialization.data(withJSONObject: ["id": linkedMetadata, "cwd": "/work"])
            .write(to: URL(fileURLWithPath: elsewhere + "/session.json"))
        try FileManager.default.createDirectory(atPath: fixture.sessionDirectory(linkedMetadata), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: fixture.sessionDirectory(linkedMetadata) + "/session.json",
                                                   withDestinationPath: elsewhere + "/session.json")
        // Unrelated names are ignored silently.
        try Data().write(to: URL(fileURLWithPath: fixture.homePath + "/sessions/notes.txt"))
        try fixture.session("20261208-100000-ABCDEF")

        let result = try SessionDiscovery.discover(home: FreehandHome(path: fixture.homePath))
        XCTAssertEqual(result.sessions.map(\.id), [newer, older])
        XCTAssertEqual(result.skipped.count, 5, result.skipped.joined(separator: "\n"))
        XCTAssertTrue(result.skipped.contains { $0.hasPrefix(linkedDirectory) && $0.contains("symbolic link") })
        XCTAssertTrue(result.skipped.contains { $0.hasPrefix(linkedMetadata) && $0.contains("symbolic link") })
        XCTAssertTrue(result.skipped.contains { $0.hasPrefix(mismatch) && $0.contains("does not match") })

        let untitled = result.sessions[0]
        XCTAssertEqual(untitled.displayTitle, "Session 2026-12-02 10:00 · bbbbbb")
        XCTAssertEqual(untitled.projectName, "orchard")
        XCTAssertEqual(untitled.interactive, false)
        XCTAssertEqual(result.sessions[1].displayTitle, "Fix build")
        XCTAssertEqual(result.sessions[1].projectName, "Harbor")
    }

    func testMissingAndSymlinkedSessionsFolder() throws {
        let empty = FreehandHome(path: try fixture.folder("empty home"))
        XCTAssertTrue(try SessionDiscovery.discover(home: empty).sessionsFolderMissing)
        XCTAssertTrue(try SessionDiscovery.discover(home: FreehandHome(path: fixture.root.path + "/absent")).sessionsFolderMissing)

        let linked = try fixture.folder("linked home")
        try FileManager.default.createSymbolicLink(atPath: linked + "/sessions", withDestinationPath: fixture.homePath + "/sessions")
        assertFails(try SessionDiscovery.discover(home: FreehandHome(path: linked))) {
            if case .symlinkRefused = $0 { return true } else { return false }
        }
    }

    func testCancelledDiscoveryStops() throws {
        try fixture.session("20261201-100000-aaaaaa")
        XCTAssertThrowsError(try SessionDiscovery.discover(home: FreehandHome(path: fixture.homePath), isCancelled: { true })) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testSameProjectNameInDifferentFoldersStaysSeparate() {
        func make(_ id: String, _ cwd: String, _ title: String) -> LocalSession {
            LocalSession(id: id, cwd: cwd, project: "App", title: title, interactive: true, lastActivity: nil, directory: "/x/" + id)
        }
        let sessions = [make("20261201-100000-aaaaaa", "/a/app", "Trace delay"),
                        make("20261201-100000-bbbbbb", "/b/app", "Trace delay"),
                        make("20261201-100000-cccccc", "/a/app", "Release")]
        let groups = ProjectGroup.groups(sessions, matching: "")
        XCTAssertEqual(groups.map(\.key), [ProjectKey(name: "App", cwd: "/a/app"), ProjectKey(name: "App", cwd: "/b/app")])
        XCTAssertEqual(groups[0].sessions.count, 2)
        XCTAssertEqual(ProjectGroup.groups(sessions, matching: "trace").flatMap(\.sessions).count, 2)
        XCTAssertEqual(ProjectGroup.groups(sessions, matching: "bbbbbb").first?.key.cwd, "/b/app")
        XCTAssertNotEqual(sessions[0].ref, LocalSession.Ref(id: sessions[0].id, cwd: "/b/app"))
    }
}
