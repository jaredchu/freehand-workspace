import Foundation

public enum Role: String, Sendable { case user, assistant }

/// Byte offsets of the visible user and assistant lines left after rewinds. Message text is not
/// kept; pages are read back by offset.
public struct JournalIndex: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let offset: UInt64
        public let length: Int
        public let role: Role
        public let queued: Bool
        /// 1-based number of the visible non-queued user prompt this entry belongs to (0 before the first).
        public let turn: Int
        // Strict import only. Preserve ordinary History positions, including rejected replies.
        fileprivate(set) var excludedFromSchedule = false
    }

    public let entries: [Entry]
    public let turnCount: Int
    /// Malformed lines that were ignored. Oversized lines refuse the whole journal instead.
    public let skippedLines: Int
    /// The file ended without a newline (likely a write in progress); that tail was ignored.
    public let incompleteTail: Bool
    package let snapshot: FileSnapshot
    let scheduleChecked: Bool

    /// Visible non-queued prompts start a new turn. Replies and queued follow-ups share
    /// its number. Use the first entry for that number, excluding the turn-zero prelude.
    public func promptPosition(turn: Int) -> Int? {
        guard turn > 0, turn <= turnCount else { return nil }
        var lower = 0, upper = entries.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if entries[middle].turn < turn { lower = middle + 1 } else { upper = middle }
        }
        guard lower < entries.count, entries[lower].turn == turn, entries[lower].role == .user,
              !entries[lower].queued else { return nil }
        return lower
    }

    public static let empty = JournalIndex(entries: [], turnCount: 0, skippedLines: 0, incompleteTail: false,
                                           snapshot: FileSnapshot(stat()), scheduleChecked: false)
}

/// Identity, size and nanosecond modification and status-change times of the indexed journal.
/// An in-place rewrite of the same length still changes the change time.
package struct FileSnapshot: Sendable, Equatable {
    let device: Int64
    let inode: UInt64
    let size: UInt64
    let modified: Int64
    let modifiedNanoseconds: Int64
    let changed: Int64
    let changedNanoseconds: Int64

    init(_ info: stat) {
        device = Int64(info.st_dev)
        inode = UInt64(info.st_ino)
        size = UInt64(max(0, info.st_size))
        modified = Int64(info.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        changed = Int64(info.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
    }
}

public struct JournalMessage: Identifiable, Sendable, Equatable {
    public let id: UInt64
    public let role: Role
    public let queued: Bool
    public let turn: Int
    /// User text has its leading `<context>` block removed. Empty means nothing visible remained.
    public let text: String
    public let truncated: Bool
}

public enum JournalReader {
    static let components = ["log", "journal.jsonl"]
    public static let defaultMaxLineBytes = 16 << 20

    public static func lastModified(sessionDirectory: String) -> Date? {
        guard let opened = try? SafeFS.openSessionFile(sessionDirectory, components) else { return nil }
        close(opened.fd)
        let time = opened.info.st_mtimespec
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9)
    }

    /// One sequential pass over the journal with a 64 KB buffer. Each line is parsed once and
    /// dropped; memory grows with the number of kept entries, not with text size.
    public static func index(sessionDirectory: String, maxLineBytes: Int = defaultMaxLineBytes,
                             isCancelled: () -> Bool = { false }) throws -> JournalIndex {
        try index(sessionDirectory: sessionDirectory, maxLineBytes: maxLineBytes,
                  forSchedule: false, isCancelled: isCancelled)
    }

    static func index(sessionDirectory: String, maxLineBytes: Int = defaultMaxLineBytes,
                      forSchedule: Bool, isCancelled: () -> Bool) throws -> JournalIndex {
        if isCancelled() { throw CancellationError() }
        let opened: (fd: Int32, info: stat)
        do {
            opened = try SafeFS.openSessionFile(sessionDirectory, components)
        } catch WorkspaceError.missingFile(_) {
            return .empty
        }
        defer { close(opened.fd) }

        var entries: [JournalIndex.Entry] = []
        var replyGate = ScheduleSession.ReplyGate()
        var previousReply: Int?
        var userStarts: [Int] = []  // indexes of visible, non-queued user prompts
        var skipped = 0
        var lines = 0
        // `userStarts.count` when a skipped line that may have been a prompt was first seen. A later
        // rewind at or past this count could cut at that unknown prompt, so it cannot be applied.
        var uncertainFrom: Int?
        let snapshot = FileSnapshot(opened.info)

        let tail = try SafeFS.forEachLine(fd: opened.fd, limit: snapshot.size, maxLineBytes: maxLineBytes) { line in
            lines += 1
            if lines & 0xFF == 0, isCancelled() { throw CancellationError() }
            // An unread line could be a prompt or even a rewind, so no turn accounting would be reliable.
            guard let data = line.data else {
                throw WorkspaceError.journalLineTooLarge(offset: line.offset, limit: maxLineBytes)
            }
            if data.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { return }
            func skipPossiblePrompt() {
                skipped += 1
                if uncertainFrom == nil { uncertainFrom = userStarts.count }
            }
            guard let object = try? JSONSerialization.jsonObject(with: data),
                  let fields = object as? [String: Any], let kind = fields["kind"] as? String else {
                skipPossiblePrompt()
                return
            }
            var excluded = false
            if forSchedule {
                try ScheduleSession.checkIndexRecord(data, fields: fields, kind: kind,
                                                     offset: line.offset, turns: userStarts.count)
                // Freehand can write a stopped fragment immediately before the interrupt.
                // Check across page boundaries without removing or renumbering entries.
                if kind == "interrupt", let previousReply {
                    entries[previousReply].excludedFromSchedule = true
                }
                previousReply = nil
                excluded = replyGate.exclude(kind: kind, fields: fields)
            }
            switch kind {
            case "user", "assistant":
                // Freehand maps context-only events to shared context: never shown, never a turn.
                if JSONValue.bool(fields["context_only"]) == true { return }
                guard fields["text"] is String else {
                    if kind == "user" { skipPossiblePrompt() } else { skipped += 1 }
                    return
                }
                let role: Role = kind == "user" ? .user : .assistant
                let queued = role == .user && JSONValue.bool(fields["queued"]) == true
                if role == .user && !queued { userStarts.append(entries.count) }
                if forSchedule && role == .assistant { previousReply = entries.count }
                entries.append(.init(offset: line.offset, length: line.length, role: role,
                                     queued: queued, turn: userStarts.count, excludedFromSchedule: excluded))
            case "rewind":
                guard let users = JSONValue.integer(fields["users"]), users >= 0 else { skipped += 1; return }
                if let uncertain = uncertainFrom {
                    guard users < uncertain else { throw WorkspaceError.ambiguousRewind(offset: line.offset) }
                    uncertainFrom = nil  // the cut is before the unreadable line and removes it too
                }
                if users < userStarts.count {
                    entries.removeSubrange(userStarts[users]...)
                    userStarts.removeSubrange(users...)
                }
            default:
                return  // tool calls, reasoning and other events are never shown
            }
        }
        if isCancelled() { throw CancellationError() }
        try verify(snapshot, sessionDirectory: sessionDirectory)

        return JournalIndex(entries: entries, turnCount: userStarts.count, skippedLines: skipped, incompleteTail: tail,
                            snapshot: snapshot, scheduleChecked: forSchedule)
    }

    /// Appends can include a rewind, so offsets are valid only for the original snapshot. The
    /// snapshot is checked when the page is opened and again, by reopening the path, after reading.
    public static func messages(_ index: JournalIndex, range: Range<Int>, sessionDirectory: String,
                                maxCharacters: Int = 20_000) throws -> [JournalMessage] {
        try messages(index, range: range, sessionDirectory: sessionDirectory, maxCharacters: maxCharacters, beforeFinalCheck: {})
    }

    /// `beforeFinalCheck` lets tests change the file between reading and the final check.
    static func messages(_ index: JournalIndex, range: Range<Int>, sessionDirectory: String, maxCharacters: Int,
                         beforeFinalCheck: () throws -> Void) throws -> [JournalMessage] {
        let range = range.clamped(to: 0..<index.entries.count)
        guard !range.isEmpty else { return [] }
        let (fd, info) = try SafeFS.openSessionFile(sessionDirectory, components)
        defer { close(fd) }
        guard FileSnapshot(info) == index.snapshot else { throw WorkspaceError.journalChanged }

        let page = try range.map { position in
            try Task.checkCancellation()
            let entry = index.entries[position]
            let data = try SafeFS.read(fd: fd, offset: entry.offset, count: entry.length)
            guard data.count == entry.length,
                  let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  fields["kind"] as? String == entry.role.rawValue,
                  JSONValue.bool(fields["context_only"]) != true,
                  let text = fields["text"] as? String else { throw WorkspaceError.journalChanged }
            let visible = entry.role == .user ? visibleUserText(text) : text
            var shown = visible
            var truncated = false
            if let cut = visible.index(visible.startIndex, offsetBy: max(0, maxCharacters), limitedBy: visible.endIndex),
               cut != visible.endIndex {
                shown = String(visible[..<cut])
                truncated = true
            }
            return JournalMessage(id: entry.offset, role: entry.role, queued: entry.queued, turn: entry.turn,
                                  text: shown, truncated: truncated)
        }
        try beforeFinalCheck()
        try verify(index.snapshot, sessionDirectory: sessionDirectory)
        return page
    }

    /// Check a previously displayed page without loading any text from a changed journal.
    package static func isCurrent(_ snapshot: FileSnapshot, sessionDirectory: String) -> Bool {
        do {
            try verify(snapshot, sessionDirectory: sessionDirectory)
            return true
        } catch { return false }
    }

    /// Reopens the journal path (once, without following symlinks) and compares it with `snapshot`,
    /// which detects appends, in-place rewrites and a replaced file.
    static func verify(_ snapshot: FileSnapshot, sessionDirectory: String) throws {
        let reopened: (fd: Int32, info: stat)
        do {
            reopened = try SafeFS.openSessionFile(sessionDirectory, components)
        } catch WorkspaceError.missingFile(_) {
            throw WorkspaceError.journalChanged
        }
        close(reopened.fd)
        guard FileSnapshot(reopened.info) == snapshot else { throw WorkspaceError.journalChanged }
    }

    /// Removes a leading `<context>…</context>` block through the first closing tag. An unclosed
    /// leading block hides the whole text.
    public static func visibleUserText(_ text: String) -> String {
        let trimmed = text.drop(while: { $0.isWhitespace })
        guard trimmed.hasPrefix("<context>") else { return text }
        guard let close = trimmed.range(of: "</context>") else { return "" }
        return String(trimmed[close.upperBound...].drop(while: { $0.isWhitespace }))
    }
}
