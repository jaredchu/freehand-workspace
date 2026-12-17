import Foundation

/// One entry per matching message, not per occurrence. No message bodies or excerpts
/// survive the scan. A jump reads a verified page and finds the exact range again.
public struct JournalSearch: Sendable {
    public struct Hit: Equatable, Sendable {
        /// Position in JournalIndex.entries, not a turn number or byte offset.
        public let position: Int
        /// Zero-based occurrence within this message.
        public let occurrence: Int
    }

    private struct Group: Sendable {
        let position: Int
        let end: Int  // exclusive cumulative count
    }

    private let query: String
    private let groups: [Group]
    public var count: Int { groups.last?.end ?? 0 }

    /// Case-insensitive, non-overlapping matches in the same bounded text as History.
    /// Batching bounds retained text and rechecks the snapshot throughout a long scan.
    public static func find(_ query: String, in index: JournalIndex, sessionDirectory: String,
                            isCancelled: () -> Bool = { Task.isCancelled }) throws -> JournalSearch {
        guard !query.isEmpty else { return JournalSearch(query: query, groups: []) }
        var groups: [Group] = []
        var total = 0
        let batch = 30
        for start in stride(from: 0, to: index.entries.count, by: batch) {
            if isCancelled() { throw CancellationError() }
            try autoreleasepool {
                let messages = try JournalReader.messages(index, range: start..<(start + batch), sessionDirectory: sessionDirectory)
                for (offset, message) in messages.enumerated() {
                    if isCancelled() { throw CancellationError() }
                    let matches = try scan(message.text, query: query, occurrence: nil, isCancelled: isCancelled).count
                    if matches > 0 {
                        total += matches
                        groups.append(Group(position: start + offset, end: total))
                    }
                }
            }
        }
        if isCancelled() { throw CancellationError() }
        if index.snapshot != JournalIndex.empty.snapshot {
            try JournalReader.verify(index.snapshot, sessionDirectory: sessionDirectory)
        } else if JournalReader.lastModified(sessionDirectory: sessionDirectory) != nil {
            throw WorkspaceError.journalChanged
        }
        return JournalSearch(query: query, groups: groups)
    }

    public func hit(at ordinal: Int) -> Hit? {
        guard ordinal >= 0, ordinal < count else { return nil }
        var lo = 0, hi = groups.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if groups[mid].end <= ordinal { lo = mid + 1 } else { hi = mid }
        }
        return Hit(position: groups[lo].position, occurrence: ordinal - (lo == 0 ? 0 : groups[lo - 1].end))
    }

    /// UTF-16 range in the original message, expanded to whole composed characters for display.
    public func highlight(_ hit: Hit, in message: JournalMessage) throws -> NSRange {
        guard let range = try Self.scan(message.text, query: query, occurrence: hit.occurrence,
                                        isCancelled: { Task.isCancelled }).range else { throw WorkspaceError.journalChanged }
        return range
    }

    private static func scan(_ text: String, query: String, occurrence: Int?, isCancelled: () -> Bool) throws
        -> (count: Int, range: NSRange?) {
        let source = text as NSString
        var start = 0, count = 0
        while start < source.length {
            if count % 256 == 0, isCancelled() { throw CancellationError() }
            let found = source.range(of: query, options: .caseInsensitive,
                                     range: NSRange(location: start, length: source.length - start))
            guard found.location != NSNotFound, found.length > 0 else { break }
            if occurrence == count { return (count + 1, source.rangeOfComposedCharacterSequences(for: found)) }
            count += 1
            start = NSMaxRange(found)
        }
        return (count, nil)
    }
}
