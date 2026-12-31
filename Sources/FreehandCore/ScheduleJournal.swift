import Foundation

/// Offline schedule import experiment. The caller supplies an existing History index;
/// never rebuild it or load a transcript to check a selection.
package struct ScheduleJournalPage: Sendable {
    package enum Failure: Error { case invalidRange, pageTooLarge, incompleteIndex }
    package let messages: [JournalMessage]
    package let excluded: Int
    package let bytesRead: Int

    static let maxEntries = 64
    static let maxRecordBytes = 128 * 1024
    static let maxPageBytes = 512 * 1024

    package static func read(_ index: JournalIndex, range: Range<Int>, sessionDirectory: String) throws -> Self {
        try read(index, range: range, sessionDirectory: sessionDirectory, beforeFinalCheck: {})
    }

    static func read(_ index: JournalIndex, range: Range<Int>, sessionDirectory: String,
                     beforeFinalCheck: () throws -> Void) throws -> Self {
        try Task.checkCancellation()
        guard index.scheduleChecked, !index.incompleteTail, index.skippedLines == 0 else { throw Failure.incompleteIndex }
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= index.entries.count else {
            throw Failure.invalidRange
        }
        guard range.count <= maxEntries else { throw Failure.pageTooLarge }
        let entries = index.entries[range]
        // Refuse the page rather than present a prefix as complete. Individual oversized
        // records cannot be selected and are never allocated or read.
        let budget = entries.reduce(0) { $0 + ($1.length <= maxRecordBytes ? $1.length : 0) }
        guard budget <= maxPageBytes else { throw Failure.pageTooLarge }
        let (fd, info) = try SafeFS.openSessionFile(sessionDirectory, JournalReader.components)
        defer { close(fd) }
        guard FileSnapshot(info) == index.snapshot else { throw WorkspaceError.journalChanged }
        var messages: [JournalMessage] = []
        var bytesRead = 0
        for entry in entries where entry.length <= maxRecordBytes {
            try Task.checkCancellation()
            let data = try SafeFS.read(fd: fd, offset: entry.offset, count: entry.length)
            guard data.count == entry.length else { throw WorkspaceError.journalChanged }
            bytesRead += data.count
            guard let text = candidate(data, entry: entry) else { continue }
            messages.append(JournalMessage(id: entry.offset, role: entry.role, queued: entry.queued,
                                           turn: entry.turn, text: text, truncated: false))
        }
        try beforeFinalCheck()
        try Task.checkCancellation()
        try JournalReader.verify(index.snapshot, sessionDirectory: sessionDirectory)
        return Self(messages: messages, excluded: range.count - messages.count, bytesRead: bytesRead)
    }

    // A deliberately narrow subset of the generated schema. Never fall back to History
    // display strings: e.g. a caption could look exactly like an ordinary reply.
    private static let keys: Set<String> = ["kind", "text", "queued", "context_only", "truncated", "metadata"]

    private static func candidate(_ data: Data, entry: JournalIndex.Entry) -> String? {
        guard entry.turn > 0, let members = flatMemberCount(data),
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              fields.count == members, fields.keys.allSatisfy(keys.contains),
              fields["kind"] as? String == entry.role.rawValue,
              fields["metadata"] == nil || fields["metadata"] is String,
              fields["context_only"] == nil || JSONValue.bool(fields["context_only"]) == false,
              fields["truncated"] == nil || JSONValue.bool(fields["truncated"]) == false,
              (fields["queued"] == nil ? false : JSONValue.bool(fields["queued"])) == entry.queued,
              let text = fields["text"] as? String, text.count <= 20_000, permitsText(text) else { return nil }
        return text
    }

    // Foundation collapses duplicate keys (including escaped spellings) and accepts a
    // trailing comma. Count structural separators outside strings before trusting its map.
    // Only flat UTF-8 objects with at most the allowed number of fields are candidates.
    private static func flatMemberCount(_ data: Data) -> Int? {
        var quoted = false, escaped = false
        var members = 0, commas = 0, opens = 0, closes = 0
        for byte in data {
            if byte == 0 { return nil } // no UTF-16/32 autodetection
            if escaped { escaped = false; continue }
            if byte == 0x22 { quoted.toggle(); continue }
            if quoted { escaped = byte == 0x5C; continue }
            switch byte {
            case 0x7B: opens += 1
            case 0x7D: closes += 1
            case 0x5B, 0x5D: return nil
            case 0x3A: members += 1
            case 0x2C: commas += 1
            default: continue
            }
            if opens > 1 || members > keys.count { return nil }
        }
        guard !quoted, opens == 1, closes == 1, commas + 1 == members,
              String(data: data, encoding: .utf8) != nil else { return nil }
        return members
    }

    package static func permitsText(_ text: String) -> Bool {
        text.utf8.count <= 65_536 &&
            !text.allSatisfy(\.isWhitespace) &&
            text.range(of: "<context", options: .caseInsensitive) == nil &&
            text.range(of: "</context", options: .caseInsensitive) == nil &&
            !text.unicodeScalars.contains { scalar in
                scalar.properties.isDefaultIgnorableCodePoint || scalar.properties.generalCategory == .format ||
                    (scalar.properties.generalCategory == .control && ![9, 10, 13].contains(scalar.value))
            }
    }
}
