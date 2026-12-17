import Foundation
import XCTest
@testable import FreehandCore

final class SessionRenameTests: XCTestCase {
    private let id = "20261216-200000-aaaaaa"

    func testChangesOnlyTopLevelTitleAndPreservesJournal() throws {
        let box = try Fixture()
        defer { box.remove() }
        let home = FreehandHome(path: box.homePath)
        let folder = try box.session(id, journal: [user("Important")])
        let file = URL(fileURLWithPath: folder + "/session.json")
        let log = URL(fileURLWithPath: folder + "/log/journal.jsonl")
        let before = try Data(contentsOf: log)
        let json = #"{"id":"\#(id)", "cwd":"/tmp", "nested":{"title":"other"}, "huge":123456789012345678901, "ti\u0074le":"old"}"#
        try Data(json.utf8).write(to: file)
        let session = try SessionDiscovery.load(home: home, id: id)
        let title = "Café \"notes\" 🐳"
        let saved = try SessionRename.save("  \(title)  ", for: session, home: home)
        XCTAssertEqual(saved, try SessionDiscovery.load(home: home, id: id))
        XCTAssertEqual(saved.title, title)
        XCTAssertEqual(saved.ref, session.ref)
        let encoded = String(decoding: try JSONEncoder().encode(title), as: UTF8.self)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), json.replacingOccurrences(of: "\"old\"", with: encoded))
        XCTAssertEqual(try Data(contentsOf: log), before)
    }

    func testAddMissingOrNullTitleAndIgnoreNoOp() throws {
        let box = try Fixture()
        defer { box.remove() }
        let home = FreehandHome(path: box.homePath)
        for value in [nil, NSNull()] {
            var fields: [String: Any] = ["id": id, "cwd": "/tmp"]
            fields["title"] = value
            try box.session(id, metadata: fields)
            let session = try SessionDiscovery.load(home: home, id: id)
            let named = try SessionRename.save("First", for: session, home: home)
            XCTAssertEqual(named, try SessionDiscovery.load(home: home, id: id))
            _ = try SessionRename.save("First", for: named, home: home) { XCTFail("No-op should not replace") }
            XCTAssertThrowsError(try SessionRename.save("Second", for: session, home: home))
        }
    }

    func testInvalidInputOrAmbiguousMetadataNeverWrites() throws {
        let box = try Fixture()
        defer { box.remove() }
        let home = FreehandHome(path: box.homePath)
        let file = URL(fileURLWithPath: try box.session(id) + "/session.json")
        let session = try SessionDiscovery.load(home: home, id: id)
        let original = try Data(contentsOf: file)
        for title in ["", "  ", "two\nlines", "a\u{202E}b", String(repeating: "a", count: SessionDiscovery.metadataLimit)] {
            XCTAssertThrowsError(try SessionRename.save(title, for: session, home: home))
        }
        XCTAssertEqual(try Data(contentsOf: file), original)
        for extra in [#""title":42"#, #""title":null,"title":null"#, #""id":"wrong""#, #""interactive":false"#] {
            let data = Data(#"{"id":"\#(id)","cwd":"/tmp","interactive":true,\#(extra)}"#.utf8)
            try data.write(to: file)
            XCTAssertThrowsError(try SessionRename.save("New", for: session, home: home))
            XCTAssertEqual(try Data(contentsOf: file), data)
        }
    }

    func testConcurrentReplacementAndSymlinksAreNotOverwritten() throws {
        let box = try Fixture()
        defer { box.remove() }
        let home = FreehandHome(path: box.homePath)
        let folder = try box.session(id)
        let file = URL(fileURLWithPath: folder + "/session.json")
        let session = try SessionDiscovery.load(home: home, id: id)
        let fm = FileManager.default
        let other = Data("{}".utf8)
        XCTAssertThrowsError(try SessionRename.save("Race", for: session, home: home) {
            try other.write(to: file, options: .atomic)
        })
        XCTAssertEqual(try Data(contentsOf: file), other)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder), ["session.json"])
        try box.session(id)
        let moved = folder + "-moved"
        XCTAssertThrowsError(try SessionRename.save("Race", for: session, home: home) {
            try fm.moveItem(atPath: folder, toPath: moved)
            try fm.createSymbolicLink(atPath: folder, withDestinationPath: moved)
        })
        XCTAssertThrowsError(try SessionRename.save("Linked", for: session, home: home))
        try fm.removeItem(atPath: folder)
        try fm.moveItem(atPath: moved, toPath: folder)
        XCTAssertEqual(try SessionDiscovery.load(home: home, id: id), session)
        let target = box.root.appendingPathComponent("another.json")
        try fm.moveItem(at: file, to: target)
        try fm.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertThrowsError(try SessionRename.save("Linked", for: session, home: home))
        XCTAssertTrue(try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    }
}
