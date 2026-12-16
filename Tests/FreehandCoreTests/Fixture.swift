import Foundation
import XCTest
@testable import FreehandCore

/// Disposable synthetic FREEHAND_HOME inside the system temporary folder.
final class Fixture {
    let root: URL
    let homePath: String

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("freehand-workspace-tests-\(UUID().uuidString)", isDirectory: true)
        homePath = root.appendingPathComponent("Freehand Home's").path
        try FileManager.default.createDirectory(atPath: homePath + "/sessions", withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func sessionDirectory(_ id: String) -> String { homePath + "/sessions/" + id }

    @discardableResult
    func folder(_ relative: String) throws -> String {
        let path = root.appendingPathComponent(relative).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @discardableResult
    func session(_ id: String, metadata: [String: Any]? = nil, cwd: String = "/tmp", journal: [String]? = nil) throws -> String {
        let directory = sessionDirectory(id)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let fields = metadata ?? ["id": id, "cwd": cwd, "created": "2026-12-01T10:00:00Z", "interactive": true]
        try JSONSerialization.data(withJSONObject: fields).write(to: URL(fileURLWithPath: directory + "/session.json"))
        if let journal { try writeJournal(id, journal.map { $0 + "\n" }.joined()) }
        return directory
    }

    func writeJournal(_ id: String, _ text: String) throws {
        try writeJournal(id, Data(text.utf8))
    }

    func writeJournal(_ id: String, _ data: Data) throws {
        let log = sessionDirectory(id) + "/log"
        try FileManager.default.createDirectory(atPath: log, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: log + "/journal.jsonl"))
    }

    func setJournalDate(_ id: String, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: sessionDirectory(id) + "/log/journal.jsonl")
    }
}

func line(_ fields: [String: Any]) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
}

func user(_ text: String, queued: Bool = false, contextOnly: Bool = false) -> String {
    var fields: [String: Any] = ["kind": "user", "text": text]
    if queued { fields["queued"] = true }
    if contextOnly { fields["context_only"] = true }
    return line(fields)
}

func assistant(_ text: String, contextOnly: Bool = false) -> String {
    var fields: [String: Any] = ["kind": "assistant", "text": text]
    if contextOnly { fields["context_only"] = true }
    return line(fields)
}

func rewind(_ users: Any) -> String { line(["kind": "rewind", "users": users]) }

func assertFails<T>(_ expression: @autoclosure () throws -> T, file: StaticString = #filePath, line: UInt = #line,
                    _ match: (WorkspaceError) -> Bool) {
    XCTAssertThrowsError(try expression(), file: file, line: line) { error in
        guard let error = error as? WorkspaceError, match(error) else {
            return XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }
}
