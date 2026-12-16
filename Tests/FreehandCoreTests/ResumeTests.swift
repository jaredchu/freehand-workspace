import XCTest
@testable import FreehandCore

final class ResumeTests: XCTestCase {
    var fixture: Fixture!
    var home: FreehandHome!
    var project: String!
    var executable: String!
    let id = "20261216-140312-a1b2c3"

    override func setUpWithError() throws {
        fixture = try Fixture()
        home = FreehandHome(path: fixture.homePath)
        project = try fixture.folder("Client's Project Files")
        let bin = try fixture.folder("bin dir")
        executable = bin + "/freehand"
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: URL(fileURLWithPath: executable))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
    }

    override func tearDown() { fixture.remove() }

    private func discovered(cwd: String? = nil) throws -> LocalSession {
        try fixture.session(id, cwd: cwd ?? project)
        return try SessionDiscovery.load(home: home, id: id)
    }

    func testPlanPassesValuesOnlyAsArguments() throws {
        let plan = try ResumeLauncher.prepare(session: try discovered(), home: home, executable: executable)
        XCTAssertEqual(plan.osascriptArguments, ["-e", ResumeLauncher.appleScript, project, executable, fixture.homePath, id])
        for value in [project!, executable!, fixture.homePath, id] {
            XCTAssertFalse(ResumeLauncher.appleScript.contains(value))
        }
        XCTAssertEqual(ResumeLauncher.appleScript.components(separatedBy: "quoted form of").count - 1, 4)
        XCTAssertTrue(ResumeLauncher.appleScript.contains("do script shellLine"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sessionDirectory(id) + "/.state"), "must not create files")
    }

    func testRejectsControlCharactersInPaths() throws {
        for cwd in [project + "\nrm -rf x", project + "\u{202E}txt"] {
            assertFails(try ResumeLauncher.prepare(session: try discovered(cwd: cwd), home: home, executable: executable)) {
                $0 == .controlCharacters("working directory")
            }
        }
        assertFails(try ResumeLauncher.prepare(session: try discovered(), home: home, executable: "/bin dir/free\thand")) {
            if case .executableUnsafe = $0 { return true } else { return false }
        }
        assertFails(try ResumeLauncher.prepare(session: try discovered(), home: home, executable: "/opt/a=b/freehand")) {
            if case .executableUnsafe = $0 { return true } else { return false }
        }
    }

    func testRejectsMissingCwdAndExecutable() throws {
        let gone = fixture.root.path + "/deleted project"
        assertFails(try ResumeLauncher.prepare(session: try discovered(cwd: gone), home: home, executable: executable)) {
            $0 == .cwdUnavailable(gone)
        }
        let session = try discovered()
        assertFails(try ResumeLauncher.prepare(session: session, home: home, executable: nil)) { $0 == .executableNotFound }
        assertFails(try ResumeLauncher.prepare(session: session, home: home, executable: project + "/missing")) { $0 == .executableNotFound }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: executable)
        assertFails(try ResumeLauncher.prepare(session: session, home: home, executable: executable)) { $0 == .executableNotFound }
    }

    func testRejectsParentComponentInCwd() throws {
        // `<root>/link/../target` is `<root>/target` to cd but `<root>/real/target` to the filesystem.
        let real = try fixture.folder("real/inner")
        try fixture.folder("real/target")
        try fixture.folder("target")
        let link = fixture.root.path + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        let ambiguous = link + "/../target"
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: ambiguous, isDirectory: &isDirectory) && isDirectory.boolValue)
        assertFails(try ResumeLauncher.prepare(session: try discovered(cwd: ambiguous), home: home, executable: executable)) {
            $0 == .cwdParentComponent(ambiguous)
        }
        for cwd in [project + "/..", "/../" + project.dropFirst()] {
            assertFails(try ResumeLauncher.prepare(session: try discovered(cwd: cwd), home: home, executable: executable)) {
                $0 == .cwdParentComponent(cwd)
            }
        }
        // Names that merely contain dots are fine.
        let dotted = try fixture.folder("v1..2")
        XCTAssertEqual(try ResumeLauncher.prepare(session: try discovered(cwd: dotted), home: home, executable: executable).cwd, dotted)
    }

    func testRejectsStaleInvalidAndSymlinkedSessions() throws {
        let session = try discovered()
        try fixture.session(id, cwd: "/somewhere/else")
        assertFails(try ResumeLauncher.prepare(session: session, home: home, executable: executable)) {
            if case .staleSession = $0 { return true } else { return false }
        }

        let other = FreehandHome(path: try fixture.folder("other home"))
        assertFails(try ResumeLauncher.prepare(session: session, home: other, executable: executable)) {
            if case .staleSession = $0 { return true } else { return false }
        }

        let forged = LocalSession(id: "../" + id, cwd: project, project: nil, title: nil, interactive: nil, lastActivity: nil,
                                  directory: fixture.sessionDirectory("../" + id))
        assertFails(try ResumeLauncher.prepare(session: forged, home: home, executable: executable)) { $0 == .invalidSessionID("../" + id) }

        let fresh = try discovered()
        let moved = fixture.root.path + "/moved session"
        try FileManager.default.moveItem(atPath: fixture.sessionDirectory(id), toPath: moved)
        try FileManager.default.createSymbolicLink(atPath: fixture.sessionDirectory(id), withDestinationPath: moved)
        assertFails(try ResumeLauncher.prepare(session: fresh, home: home, executable: executable)) {
            if case .symlinkRefused = $0 { return true } else { return false }
        }
    }

    func testActiveTurnLockBlocksResume() throws {
        let session = try discovered()
        let directory = fixture.sessionDirectory(id)
        XCTAssertEqual(try ResumeLauncher.lockState(sessionDirectory: directory), .noLockFile)

        try FileManager.default.createDirectory(atPath: directory + "/.state", withIntermediateDirectories: true)
        let lockPath = directory + "/.state/session.lock"
        try Data().write(to: URL(fileURLWithPath: lockPath))
        let holder = open(lockPath, O_RDONLY)
        XCTAssertGreaterThanOrEqual(holder, 0)
        defer { close(holder) }

        XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0)  // what Freehand does during a turn
        XCTAssertEqual(try ResumeLauncher.lockState(sessionDirectory: directory), .held)
        assertFails(try ResumeLauncher.prepare(session: session, home: home, executable: executable)) { $0 == .sessionBusy(id) }

        flock(holder, LOCK_UN)
        XCTAssertEqual(try ResumeLauncher.lockState(sessionDirectory: directory), .free)
        XCTAssertNoThrow(try ResumeLauncher.prepare(session: session, home: home, executable: executable))
        // The shared probe lock was released: an exclusive lock is available again.
        XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0)
        flock(holder, LOCK_UN)

        try FileManager.default.removeItem(atPath: lockPath)
        try FileManager.default.createSymbolicLink(atPath: lockPath, withDestinationPath: executable)
        assertFails(try ResumeLauncher.lockState(sessionDirectory: directory)) {
            if case .symlinkRefused = $0 { return true } else { return false }
        }
    }

    func testLocatesExecutableFromAbsolutePathEntries() throws {
        let bin = (executable as NSString).deletingLastPathComponent
        XCTAssertEqual(ResumeLauncher.locateExecutable(environment: ["PATH": "relative/bin:\(project!):\(bin)"], userHome: "/nonexistent"),
                       executable)
        let userHome = try fixture.folder("user home")
        try fixture.folder("user home/.local/bin")
        try FileManager.default.copyItem(atPath: executable, toPath: userHome + "/.local/bin/freehand")
        XCTAssertEqual(ResumeLauncher.locateExecutable(environment: ["PATH": "bin dir"], userHome: userHome),
                       userHome + "/.local/bin/freehand")
    }
}
