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
        for entry in entries where !entry.excludedFromSchedule && entry.length <= maxRecordBytes {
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
    private static let sampleKeys: Set<String> = ["kind", "text", "queued", "context_only", "truncated", "metadata"]

    private static let cliMarkers: Set<String> = ["ts", "turn", "images", "steered"]
    private static let cliKeys: Set<String> = ["ts", "turn", "kind", "text"]

    private static func candidate(_ data: Data, entry: JournalIndex.Entry) -> String? {
        guard entry.turn > 0, let members = flatMemberCount(data),
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              fields.count == members, fields["kind"] as? String == entry.role.rawValue,
              let text = fields["text"] as? String, text.count <= 20_000, permitsText(text) else { return nil }
        if !cliMarkers.isDisjoint(with: fields.keys) {
            guard matchesCLI(data, fields: fields, entry: entry) else { return nil }
        } else {
            guard fields.keys.allSatisfy(sampleKeys.contains),
                  fields["metadata"] == nil || fields["metadata"] is String,
                  fields["context_only"] == nil || JSONValue.bool(fields["context_only"]) == false,
                  fields["truncated"] == nil || JSONValue.bool(fields["truncated"]) == false,
                  (fields["queued"] == nil ? false : JSONValue.bool(fields["queued"])) == entry.queued else { return nil }
        }
        // Older CLI journals may have clipped a reply at exactly 4000 Python characters.
        guard entry.role != .assistant || text.unicodeScalars.count != 4000 else { return nil }
        return text
    }

    // Freehand 0.2.0: the runtime turn counter is not History's user-turn number.
    // A submission carries an image count, a mid-response steer instead carries
    // both true flags. Never treat a partial CLI envelope as a generated sample.
    private static func matchesCLI(_ data: Data, fields: [String: Any], entry: JournalIndex.Entry) -> Bool {
        var scanner = JSONScanner(Array(data))
        guard let members = try? scanner.object().members,
              let time = fields["ts"] as? NSNumber, JSONValue.bool(time) == nil,
              time.doubleValue.isFinite, time.doubleValue > 0,
              let turn = JSONValue.integer(fields["turn"]), turn >= 0,
              let counter = members.first(where: { $0.key == "turn" }),
              data[counter.value].elementsEqual(String(turn).utf8) else { return false }
        var expected = cliKeys
        if entry.role == .user {
            if entry.queued { expected.insert("queued") }
            if entry.queued, JSONValue.bool(fields["steered"]) == true {
                expected.insert("steered")
            } else {
                guard let images = members.first(where: { $0.key == "images" }),
                      data[images.value].elementsEqual("0".utf8) else { return false }
                expected.insert("images")
            }
        }
        return expected == Set(fields.keys)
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
            if opens > 1 || members > 6 { return nil }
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
