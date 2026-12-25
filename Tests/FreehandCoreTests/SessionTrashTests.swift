import Foundation
import XCTest
@testable import FreehandCore

final class SessionTrashTests: XCTestCase {
    private let id = "20261220-090000-aabbcc"
    private let other = "20261220-090001-bbccdd"
    private let fm = FileManager.default
    private var box: Fixture!
    private var home: FreehandHome { FreehandHome(path: box.homePath) }
    private var source: String { box.sessionDirectory(id) }
    private var trash: String { box.homePath + "/trash" }
    private var target: String { trash + "/" + id }

    override func setUpWithError() throws {
        box = try Fixture()
        try box.session(id, cwd: box.folder("project"), journal: [user("hello")])
    }

    override func tearDown() { box.remove() }

    private func prepare() throws -> SessionTrash {
        try SessionTrash.prepare(SessionDiscovery.load(home: home, id: id), home: home)
    }

    func testConfirmationIsReadOnlyAndMoveIsRecoverable() throws {
        try box.session(other)
        let request = try prepare()
        XCTAssertFalse(fm.fileExists(atPath: trash))
        XCTAssertFalse(fm.fileExists(atPath: source + "/.state"))
        let original = try XCTUnwrap(FolderIdentity(path: source))
        let data = try Data(contentsOf: URL(fileURLWithPath: source + "/log/journal.jsonl"))
        try request.move { [self] in
            XCTAssertEqual(try ResumeLauncher.lockState(sessionDirectory: source), .held)
        }
        XCTAssertEqual(try SessionDiscovery.sessionIDs(home: home), [other])
        XCTAssertTrue(fm.fileExists(atPath: request.session.cwd))
        XCTAssertEqual(FolderIdentity(path: target), original)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target + "/log/journal.jsonl")), data)
        XCTAssertTrue(fm.fileExists(atPath: target + "/.trashed-at"))
        try fm.moveItem(atPath: target, toPath: source)
        XCTAssertEqual(try SessionDiscovery.load(home: home, id: id), request.session)
        try fm.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: source + "/.trashed-at")
        try prepare().move()
        let date = try XCTUnwrap(fm.attributesOfItem(atPath: target + "/.trashed-at")[.modificationDate] as? Date)
        XCTAssertLessThan(abs(date.timeIntervalSinceNow), 10)
    }

    func testSymlinkedHomeAndSessionWithoutJournal() throws {
        let alias = box.root.appendingPathComponent("home-link").path
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: box.homePath)
        let linked = FreehandHome(path: alias)
        try box.session(other)
        let session = try SessionDiscovery.load(home: linked, id: other)
        XCTAssertThrowsError(try SessionTrash.prepare(session, home: home))
        try SessionTrash.prepare(session, home: linked).move()
        XCTAssertTrue(fm.fileExists(atPath: trash + "/" + other + "/session.json"))
    }

    func testBusyBeforeOrAfterConfirmationIsRefused() throws {
        let request = try prepare()
        try fm.createDirectory(atPath: source + "/.state", withIntermediateDirectories: false)
        let fd = open(source + "/.state/session.lock", O_CREAT | O_RDWR, 0o600)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try prepare())
        XCTAssertThrowsError(try request.move()) { XCTAssertEqual($0 as? WorkspaceError, .sessionBusy(self.id)) }
        XCTAssertTrue(fm.fileExists(atPath: source))
        XCTAssertFalse(fm.fileExists(atPath: trash))
    }

    func testStaleRowAndChangesDuringConfirmationOrCommit() throws {
        let old = try prepare()
        _ = try SessionRename.save("new", for: old.session, home: home)
        XCTAssertThrowsError(try SessionTrash.prepare(old.session, home: home))
        XCTAssertThrowsError(try old.move())
        let current = try prepare()
        try box.writeJournal(id, user("changed") + "\n")
        XCTAssertThrowsError(try current.move())
        let last = try prepare()
        XCTAssertThrowsError(try last.move { [self] in try box.writeJournal(id, user("again") + "\n") })
        XCTAssertTrue(fm.fileExists(atPath: source))
        XCTAssertFalse(fm.fileExists(atPath: target))
    }

    func testRefusesProjectWithinSessionAndRetargetedAlias() throws {
        let nested = source + "/project"
        try fm.createDirectory(atPath: nested, withIntermediateDirectories: false)
        let alias = box.root.appendingPathComponent("alias").path
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: nested)
        for cwd in [source, nested, alias] {
            try box.session(id, cwd: cwd)
            XCTAssertThrowsError(try prepare())
        }
        try box.session(id, metadata: ["id": id, "cwd": "/tmp", "project": alias])
        XCTAssertThrowsError(try prepare())
        try fm.removeItem(atPath: alias)
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: box.homePath)
        try box.session(id, cwd: alias)
        let request = try prepare()
        XCTAssertThrowsError(try request.move { [self] in
            try fm.removeItem(atPath: alias)
            try fm.createSymbolicLink(atPath: alias, withDestinationPath: nested)
        })
        XCTAssertTrue(fm.fileExists(atPath: nested))
        XCTAssertFalse(fm.fileExists(atPath: target))
    }

    func testMetadataLockRefusesMoveWithoutBlocking() throws {
        let request = try prepare()
        let fd = open(source + "/session.json", O_RDONLY)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try request.move()) { error in
            guard case SessionTrash.Failure.editing = error else { return XCTFail("unexpected error: \(error)") }
        }
        XCTAssertFalse(fm.fileExists(atPath: target))
    }

    func testFolderReplacedAtCommitIsNotMoved() throws {
        let request = try prepare()
        let saved = source + "-old"
        XCTAssertThrowsError(try request.move { [self] in
            try fm.moveItem(atPath: source, toPath: saved)
            try box.session(id, cwd: request.session.cwd)
        })
        XCTAssertTrue(fm.fileExists(atPath: source))
        XCTAssertTrue(fm.fileExists(atPath: saved))
        XCTAssertFalse(fm.fileExists(atPath: target))
    }

    func testTrashEntryCannotBeOverwrittenEvenInLastMoment() throws {
        let request = try prepare()
        XCTAssertThrowsError(try request.move { [self] in
            try fm.createDirectory(atPath: target, withIntermediateDirectories: false)
        })
        XCTAssertTrue(fm.fileExists(atPath: source))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: target), [])
        XCTAssertThrowsError(try prepare().move())
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: target), [])
    }

    func testRefusesLinkedTrashStateLockAndMarker() throws {
        let outside = try box.folder("outside")
        let file = outside + "/file"
        try Data().write(to: URL(fileURLWithPath: file))
        for (path, destination) in [(trash, outside), (source + "/.state", outside),
                                    (source + "/.state/session.lock", file), (source + "/.trashed-at", file)] {
            // Each failed attempt may have created its own lock or empty trash folder.
            for name in [source + "/.state", trash] where fm.fileExists(atPath: name) {
                try fm.removeItem(atPath: name)
            }
            if path.hasSuffix("session.lock") {
                try fm.createDirectory(atPath: source + "/.state", withIntermediateDirectories: false)
            }
            let request = try prepare()
            try fm.createSymbolicLink(atPath: path, withDestinationPath: destination)
            XCTAssertThrowsError(try request.move(), path)
            try fm.removeItem(atPath: path)
            XCTAssertTrue(fm.fileExists(atPath: source))
        }
        try fm.linkItem(atPath: file, toPath: source + "/.trashed-at")
        XCTAssertThrowsError(try prepare().move())
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside), ["file"])
        XCTAssertFalse(fm.fileExists(atPath: target))
    }
}
