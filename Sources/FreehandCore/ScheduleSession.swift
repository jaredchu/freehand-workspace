import Foundation

/// Synthetic History import only. Keep one index, never a transcript, and bind it
/// to the exact metadata file, not a display title or a project basename.
package final class ScheduleSession: Sendable {
    package struct Stamp: Sendable {
        package let directory: String
        let metadata, journal: FileSnapshot

        package var current: Bool {
            guard let opened = try? SafeFS.openSessionFile(directory, ["session.json"]) else { return false }
            defer { close(opened.fd) }
            return FileSnapshot(opened.info) == metadata && JournalReader.isCurrent(journal, sessionDirectory: directory)
        }
    }

    package let stamp: Stamp
    package let index: JournalIndex

    private init(stamp: Stamp, index: JournalIndex) {
        self.stamp = stamp
        self.index = index
    }

    package static func open(home: FreehandHome, session: LocalSession, cached: ScheduleSession?) throws -> ScheduleSession {
        try Task.checkCancellation()
        guard home.path.hasPrefix("/"), !TextSafety.containsControlCharacters(home.path),
              SessionID.isValid(session.id), session.directory.utf8.elementsEqual(home.sessionDirectory(session.id).utf8)
        else { throw WorkspaceError.journalChanged }
        let dir = session.directory
        let (fd, info) = try SafeFS.openSessionFile(dir, ["session.json"])
        defer { close(fd) }
        guard info.st_size > 0, info.st_size <= SessionDiscovery.metadataLimit else { throw WorkspaceError.journalChanged }
        let data = try SafeFS.read(fd: fd, offset: 0, count: Int(info.st_size))
        let metadata = try SessionMetadata.parse(data, expectedID: session.id)
        guard data.count == info.st_size, let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let members = members(data), Set(members.map(\.key)).count == members.count,
              ["project", "title"].allSatisfy({ fields[$0] == nil || fields[$0] is NSNull || fields[$0] is String }),
              fields["interactive"] == nil || fields["interactive"] is NSNull || metadata.interactive != nil,
              metadata.cwd.utf8.elementsEqual(session.cwd.utf8), !TextSafety.containsControlCharacters(metadata.cwd),
              metadata.project.map({ Data($0.utf8) }) == session.project.map({ Data($0.utf8) }),
              metadata.title.map({ Data($0.utf8) }) == session.title.map({ Data($0.utf8) }),
              metadata.interactive == session.interactive else { throw WorkspaceError.journalChanged }
        let snapshot = FileSnapshot(info)
        if let cached, cached.stamp.directory.utf8.elementsEqual(dir.utf8),
           cached.stamp.metadata == snapshot, cached.stamp.current { return cached }
        let index = try buildIndex(dir)
        let stamp = Stamp(directory: dir, metadata: snapshot, journal: index.snapshot)
        guard index.scheduleChecked, !index.incompleteTail, index.skippedLines == 0, stamp.current else {
            throw WorkspaceError.journalChanged
        }
        return Self(stamp: stamp, index: index)
    }

    package func read(_ range: Range<Int>) throws -> ScheduleJournalPage {
        let page = try ScheduleJournalPage.read(index, range: range, sessionDirectory: stamp.directory)
        guard stamp.current else { throw WorkspaceError.journalChanged }
        return page
    }

    static func buildIndex(_ directory: String) throws -> JournalIndex {
        try JournalReader.index(sessionDirectory: directory, forSchedule: true, isCancelled: { Task.isCancelled })
    }

    /// A 0.2.0 stopped stream and an ordinary reply can have identical assistant
    /// records. Require a completed call for CLI replies, even at EOF before a
    /// subsequent interrupt is visible. Consume that evidence at most once.
    struct ReplyGate {
        private var completedTurn: Int?

        mutating func exclude(kind: String, fields: [String: Any]) -> Bool {
            if kind == "input_transformations" { return false }
            let previous = completedTurn
            completedTurn = nil
            if kind == "model_call", fields["status"] as? String == "completed",
               fields["incomplete"] is NSNull, fields["purpose"] == nil,
               let timestamp = fields["ts"] as? NSNumber, JSONValue.bool(timestamp) == nil,
               timestamp.doubleValue.isFinite, timestamp.doubleValue > 0 {
                completedTurn = JSONValue.integer(fields["turn"])
            }
            guard kind == "assistant", fields["ts"] != nil || fields["turn"] != nil else { return false }
            return previous == nil || previous != JSONValue.integer(fields["turn"])
        }
    }

    // Inspect original keys even on ignored events: Foundation can collapse a duplicate
    // kind and hide a rewind. Only the import index has this stricter contract.
    static func checkIndexRecord(_ data: Data, fields: [String: Any], kind: String, offset: UInt64, turns: Int) throws {
        try Task.checkCancellation()
        guard let keys = members(data), keys.filter({ $0.key == "kind" }).count == 1 else {
            throw WorkspaceError.ambiguousRewind(offset: offset)
        }
        if kind == "model_call" {
            // Do not let Foundation's key collapsing or numeric coercion turn
            // ambiguous metadata into positive evidence for a different reply.
            guard Set(keys.map(\.key)).count == keys.count,
                  let span = keys.first(where: { $0.key == "turn" })?.value,
                  let turn = JSONValue.integer(fields["turn"]), turn >= 0,
                  data[span].elementsEqual(String(turn).utf8) else { throw WorkspaceError.journalChanged }
        } else if kind == "rewind" {
            guard Set(keys.map(\.key)).count == keys.count,
                  let span = keys.first(where: { $0.key == "users" })?.value,
                  let users = JSONValue.integer(fields["users"]), (0...turns).contains(users),
                  data[span].elementsEqual(String(users).utf8) else {
                throw WorkspaceError.ambiguousRewind(offset: offset)
            }
        } else if kind == "user" {
            // These fields affect the numbering against which later rewinds operate.
            guard Set(keys.map(\.key)).count == keys.count else {
                throw WorkspaceError.ambiguousRewind(offset: offset)
            }
            for flag in ["queued", "context_only"] where fields[flag] != nil {
                guard JSONValue.bool(fields[flag]) != nil else {
                    throw WorkspaceError.ambiguousRewind(offset: offset)
                }
            }
        }
    }

    private static func members(_ data: Data) -> [JSONMember]? {
        var scanner = JSONScanner(Array(data))
        guard let object = try? scanner.object() else { return nil }
        scanner.skipSpace()
        return scanner.atEnd ? object.members : nil
    }
}
