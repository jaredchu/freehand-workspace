import XCTest
@testable import FreehandCore

final class JournalTests: XCTestCase {
    var fixture: Fixture!
    let id = "20261216-140312-a1b2c3"

    override func setUpWithError() throws { fixture = try Fixture() }
    override func tearDown() { fixture.remove() }

    private func texts(_ maxCharacters: Int = 20_000) throws -> [String] {
        let directory = fixture.sessionDirectory(id)
        let index = try JournalReader.index(sessionDirectory: directory)
        return try JournalReader.messages(index, range: 0..<index.entries.count, sessionDirectory: directory,
                                          maxCharacters: maxCharacters).map {
            "\($0.role.rawValue)#\($0.turn)\($0.queued ? "q" : ""):\($0.text)"
        }
    }

    func testRewindQueuedAndContextOnly() throws {
        try fixture.session(id, journal: [
            user("first"),                                   // user index 0
            assistant("reply one"),
            line(["kind": "tool_call", "name": "shell", "args": "ls"]),
            user("<context>injected</context>", contextOnly: true), // not a prompt
            assistant("more details"),
            user("second"),                                  // user index 1
            assistant("reply two"),
            user("also this", queued: true),                 // queued: not a new user index
            rewind(1),                                       // removes "second" onward
            user("second again"),
            assistant("reply again"),
            rewind(99), rewind(-1), rewind("1"), rewind(true)
        ])
        XCTAssertEqual(try texts(), ["user#1:first", "assistant#1:reply one", "assistant#1:more details", "user#2:second again", "assistant#2:reply again"])
        let index = try JournalReader.index(sessionDirectory: fixture.sessionDirectory(id))
        XCTAssertEqual(index.turnCount, 2)
        XCTAssertEqual(index.skippedLines, 3)
    }

    func testRewindKeepsQueuedPromptsBeforeTheCutAndEarlierReplies() throws {
        try fixture.session(id, journal: [
            assistant("hello"), user("a"), user("q", queued: true), assistant("ra"), user("b"), assistant("rb"), rewind(1)
        ])
        XCTAssertEqual(try texts(), ["assistant#0:hello", "user#1:a", "user#1q:q", "assistant#1:ra"])
        try fixture.writeJournal(id, [assistant("hello"), user("a"), assistant("ra"), rewind(0)].map { $0 + "\n" }.joined())
        XCTAssertEqual(try texts(), ["assistant#0:hello"])
    }

    func testContextStripping() {
        XCTAssertEqual(JournalReader.visibleUserText("<context>secret</context>\nHello"), "Hello")
        XCTAssertEqual(JournalReader.visibleUserText("  <context>a</context> x</context> y"), "x</context> y")
        XCTAssertEqual(JournalReader.visibleUserText("<context>never closed\nsecret"), "")
        XCTAssertEqual(JournalReader.visibleUserText("Hello <context>kept</context>"), "Hello <context>kept</context>")
    }

    func testPagingReadsOnlyTheRequestedRange() throws {
        var lines: [String] = []
        for turn in 1...100 { lines += [user("prompt \(turn)"), assistant("<context>not stripped</context> answer \(turn)")] }
        try fixture.session(id, journal: lines)
        let directory = fixture.sessionDirectory(id)
        let index = try JournalReader.index(sessionDirectory: directory)
        XCTAssertEqual(index.entries.count, 200)
        XCTAssertEqual(index.turnCount, 100)

        let latest = try JournalReader.messages(index, range: 170..<200, sessionDirectory: directory)
        XCTAssertEqual(latest.count, 30)
        XCTAssertEqual(latest.first?.text, "prompt 86")
        XCTAssertEqual(latest.last?.text, "<context>not stripped</context> answer 100")
        XCTAssertEqual(try JournalReader.messages(index, range: 0..<2, sessionDirectory: directory).map(\.turn), [1, 1])
        XCTAssertEqual(try JournalReader.messages(index, range: 195..<400, sessionDirectory: directory).count, 5)

        let short = try JournalReader.messages(index, range: 199..<200, sessionDirectory: directory, maxCharacters: 9)[0]
        XCTAssertEqual(short.text, "<context>")
        XCTAssertTrue(short.truncated)
    }

    func testMalformedAndPartialLinesAreSkippedWithoutRewind() throws {
        var data = Data()
        for text in ["not json", "[1,2]", line(["kind": "user"]), line(["kind": "assistant", "text": 5]), "", user("ok"),
                     assistant("fine")] {
            data.append(Data((text + "\n").utf8))
        }
        data.append(Data([0xFF, 0xFE, 0x7B, 0x0A]))  // invalid UTF-8
        data.append(Data(#"{"kind":"assistant","text":"partial"#.utf8))
        try fixture.session(id)
        try fixture.writeJournal(id, data)

        let directory = fixture.sessionDirectory(id)
        let index = try JournalReader.index(sessionDirectory: directory, maxLineBytes: 200)
        XCTAssertEqual(try JournalReader.messages(index, range: 0..<10, sessionDirectory: directory).map(\.text), ["ok", "fine"])
        XCTAssertEqual(index.skippedLines, 5)
        XCTAssertTrue(index.incompleteTail)
    }

    func testOversizedCompleteLineRefusesJournal() throws {
        // Without the refusal, rewind(1) would cut at "C" and keep "reply B", which Freehand rewound.
        let lines = [user("A"), user(String(repeating: "B", count: 500)), assistant("reply B"), user("C"), rewind(1)]
        try fixture.session(id, journal: lines)
        let directory = fixture.sessionDirectory(id)
        let offset = UInt64((lines[0] + "\n").utf8.count)
        assertFails(try JournalReader.index(sessionDirectory: directory, maxLineBytes: 200)) {
            $0 == .journalLineTooLarge(offset: offset, limit: 200)
        }
        XCTAssertEqual(try texts(), ["user#1:A"])  // the default limit reads it correctly

        // Any oversized complete line is refused, even an assistant line with no rewind after it.
        try fixture.writeJournal(id, [user("A"), assistant(String(repeating: "x", count: 500))].map { $0 + "\n" }.joined())
        assertFails(try JournalReader.index(sessionDirectory: directory, maxLineBytes: 200)) {
            if case .journalLineTooLarge = $0 { return true } else { return false }
        }

        // An oversized tail without a newline is a write in progress, not a complete line.
        try fixture.writeJournal(id, user("A") + "\n" + String(repeating: "x", count: 500))
        let index = try JournalReader.index(sessionDirectory: directory, maxLineBytes: 200)
        XCTAssertEqual(index.entries.count, 1)
        XCTAssertTrue(index.incompleteTail)
    }

    func testRewindAfterUnreadablePossiblePromptIsRefused() throws {
        let directory = fixture.sessionDirectory(id)
        for unreadable in [#"{"kind":"user","text":"B"#, line(["kind": "user"]), "[1,2]", line(["text": "B"])] {
            let lines = [user("A"), unreadable, assistant("reply B"), user("C"), rewind(1)]
            try fixture.session(id, journal: lines)
            let offset = UInt64(lines.dropLast().map { $0 + "\n" }.joined().utf8.count)
            assertFails(try JournalReader.index(sessionDirectory: directory)) { $0 == .ambiguousRewind(offset: offset) }
        }

        // A rewind that cuts before the unreadable line removes it too, so later rewinds are exact.
        try fixture.session(id, journal: [user("A"), "{broken", assistant("reply"), rewind(0), user("D"), user("E"), rewind(1)])
        XCTAssertEqual(try texts(), ["user#1:D"])

        // Skipped lines that cannot be prompts do not make rewinds ambiguous.
        try fixture.session(id, journal: [user("A"), line(["kind": "assistant", "text": 5]), rewind("1"),
                                          user("B"), assistant("reply B"), rewind(1)])
        XCTAssertEqual(try texts(), ["user#1:A"])
        XCTAssertEqual(try JournalReader.index(sessionDirectory: directory).skippedLines, 2)
    }

    func testContextOnlyLinesOfEitherRoleAreHiddenAndNeverTurns() throws {
        try fixture.session(id, journal: [
            user("a"),
            assistant("shared context", contextOnly: true),
            assistant("ra"),
            user("<context>more</context>", contextOnly: true),
            user("b"),
            assistant("rb"),
            assistant("also shared", contextOnly: true),
            user("c"),
            assistant("rc"),
            rewind(2)  // counts only "a" and "b", so it removes "c" onward
        ])
        XCTAssertEqual(try texts(), ["user#1:a", "assistant#1:ra", "user#2:b", "assistant#2:rb"])
        let index = try JournalReader.index(sessionDirectory: fixture.sessionDirectory(id))
        XCTAssertEqual(index.turnCount, 2)
        XCTAssertEqual(index.skippedLines, 0)
    }

    func testSmallBufferStreamingMatchesLineBoundaries() throws {
        try fixture.session(id, journal: [user("é😀 spans chunks"), assistant(String(repeating: "y", count: 300))])
        let (fd, info) = try SafeFS.openPath(fixture.sessionDirectory(id), ["log", "journal.jsonl"], directory: false)
        defer { close(fd) }
        var lengths: [Int] = []
        let tail = try SafeFS.forEachLine(fd: fd, limit: UInt64(info.st_size), maxLineBytes: 1_000, chunkSize: 7) {
            lengths.append($0.data?.count ?? -1)
            XCTAssertEqual($0.data?.count, $0.length)
        }
        XCTAssertFalse(tail)
        XCTAssertEqual(lengths, [user("é😀 spans chunks").utf8.count, assistant(String(repeating: "y", count: 300)).utf8.count])
    }

    func testReplacedTruncatedOrAppendedJournalInvalidatesPages() throws {
        try fixture.session(id, journal: [user("one"), assistant("two")])
        let directory = fixture.sessionDirectory(id)
        let index = try JournalReader.index(sessionDirectory: directory)

        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: directory + "/log/journal.jsonl"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((rewind(0) + "\n").utf8))
        try handle.close()
        assertFails(try JournalReader.messages(index, range: 0..<2, sessionDirectory: directory)) { $0 == .journalChanged }
        XCTAssertTrue(try texts().isEmpty)

        let journal = URL(fileURLWithPath: directory + "/log/journal.jsonl")
        try Data((user("x") + "\n").utf8).write(to: journal, options: .atomic)  // new file replaces the old one
        assertFails(try JournalReader.messages(index, range: 0..<2, sessionDirectory: directory)) { $0 == .journalChanged }

        let replaced = try JournalReader.index(sessionDirectory: directory)
        try FileHandle(forWritingTo: journal).truncate(atOffset: 0)  // same file, shrunk in place
        assertFails(try JournalReader.messages(replaced, range: 0..<1, sessionDirectory: directory)) { $0 == .journalChanged }
    }

    private var journalPath: String { fixture.sessionDirectory(id) + "/log/journal.jsonl" }

    /// Writes `text` over existing bytes without changing the length, then sets a distinct
    /// modification time so the test does not depend on clock resolution.
    private func overwrite(_ text: String, at offset: UInt64, date: TimeInterval) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: journalPath))
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
        try fixture.setJournalDate(id, Date(timeIntervalSince1970: date))
    }

    private let threePromptsRewoundToTwo = [user("one"), assistant("r1"), user("two"), assistant("r2"),
                                            user("three"), assistant("r3"), rewind(2)]

    private var rewindOffset: UInt64 {
        UInt64(threePromptsRewoundToTwo.dropLast().map { $0 + "\n" }.joined().utf8.count)
    }

    func testSameSizeInPlaceRewriteInvalidatesPages() throws {
        try fixture.session(id, journal: threePromptsRewoundToTwo)
        let directory = fixture.sessionDirectory(id)
        let index = try JournalReader.index(sessionDirectory: directory)
        XCTAssertEqual(index.entries.count, 4)
        let size = try FileManager.default.attributesOfItem(atPath: journalPath)[.size] as? Int

        try overwrite(rewind(1), at: rewindOffset, date: 1_000_000)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: journalPath)[.size] as? Int, size)
        assertFails(try JournalReader.messages(index, range: 0..<4, sessionDirectory: directory)) { $0 == .journalChanged }
        XCTAssertEqual(try texts(), ["user#1:one", "assistant#1:r1"])
    }

    func testChangeWhileIndexingIsDetected() throws {
        try fixture.session(id, journal: threePromptsRewoundToTwo)
        var calls = 0
        // Called once before reading and once after the last line, then the snapshot is rechecked.
        assertFails(try JournalReader.index(sessionDirectory: fixture.sessionDirectory(id), isCancelled: {
            calls += 1
            if calls == 2 { try? self.overwrite(rewind(1), at: self.rewindOffset, date: 1_000_000) }
            return false
        })) { $0 == .journalChanged }
        XCTAssertEqual(calls, 2)
    }

    func testChangeWhileReadingPageIsDetected() throws {
        try fixture.session(id, journal: threePromptsRewoundToTwo)
        let directory = fixture.sessionDirectory(id)
        let index = try JournalReader.index(sessionDirectory: directory)
        func page(_ change: () throws -> Void) throws -> [JournalMessage] {
            try JournalReader.messages(index, range: 0..<4, sessionDirectory: directory, maxCharacters: 100, beforeFinalCheck: change)
        }
        XCTAssertEqual(try page({}).map(\.text), ["one", "r1", "two", "r2"])

        // In-place rewrite of a line that is not on the page.
        assertFails(try page { try self.overwrite(rewind(1), at: self.rewindOffset, date: 1_000_000) }) { $0 == .journalChanged }

        // The path is replaced by a new file; the open descriptor still sees the old one.
        let fresh = try JournalReader.index(sessionDirectory: directory)
        let replacement = threePromptsRewoundToTwo.map { $0 + "\n" }.joined()
        assertFails(try JournalReader.messages(fresh, range: 0..<2, sessionDirectory: directory, maxCharacters: 100) {
            try Data(replacement.utf8).write(to: URL(fileURLWithPath: self.journalPath), options: .atomic)
        }) { $0 == .journalChanged }

        // An append (which could be a rewind).
        let appended = try JournalReader.index(sessionDirectory: directory)
        assertFails(try JournalReader.messages(appended, range: 0..<2, sessionDirectory: directory, maxCharacters: 100) {
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: self.journalPath))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((rewind(0) + "\n").utf8))
            try handle.close()
        }) { $0 == .journalChanged }
    }

    func testMissingJournalIsEmptyAndSymlinksAreRefused() throws {
        let directory = try fixture.session(id)
        XCTAssertEqual(try JournalReader.index(sessionDirectory: directory), .empty)

        let elsewhere = try fixture.folder("elsewhere")
        try Data((user("secret") + "\n").utf8).write(to: URL(fileURLWithPath: elsewhere + "/journal.jsonl"))
        try FileManager.default.createDirectory(atPath: directory + "/log", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: directory + "/log/journal.jsonl", withDestinationPath: elsewhere + "/journal.jsonl")
        assertFails(try JournalReader.index(sessionDirectory: directory)) {
            if case .symlinkRefused = $0 { return true } else { return false }
        }

        try FileManager.default.removeItem(atPath: directory + "/log")
        try FileManager.default.createSymbolicLink(atPath: directory + "/log", withDestinationPath: elsewhere)
        assertFails(try JournalReader.index(sessionDirectory: directory)) {
            if case .symlinkRefused = $0 { return true } else { return false }
        }
        XCTAssertNil(JournalReader.lastModified(sessionDirectory: directory))
    }

    func testReplacedSessionFolderDoesNotRedirectPreview() throws {
        let directory = try fixture.session(id, journal: [user("one")])
        let moved = fixture.homePath + "/moved"
        try FileManager.default.moveItem(atPath: directory, toPath: moved)
        try FileManager.default.createSymbolicLink(atPath: directory, withDestinationPath: moved)
        XCTAssertThrowsError(try JournalReader.index(sessionDirectory: directory))
    }

    func testCancelledIndexingStops() throws {
        try fixture.session(id, journal: (1...600).map { user("p\($0)") })
        var calls = 0
        XCTAssertThrowsError(try JournalReader.index(sessionDirectory: fixture.sessionDirectory(id), isCancelled: {
            calls += 1
            return calls > 1
        })) { XCTAssertTrue($0 is CancellationError) }
    }
}

extension JournalTests {
    func testFindAcrossThousandTurnsExcludesRewoundDuplicateAndHiddenText() throws {
        var lines = [user("discard"), assistant("Unique phrase"), rewind(0),
                     user("Unique phrase", contextOnly: true), assistant("Unique phrase", contextOnly: true),
                     line(["kind": "tool", "text": "Unique phrase"]), line(["kind": "reasoning", "text": "Unique phrase"])]
        for turn in 1...1000 {
            lines.append(user("<context>Unique phrase</context>Question \(turn)"))
            lines.append(assistant(turn == 420 ? "A UNIQUE phrase!" : "Answer \(turn)"))
        }
        let dir = try fixture.session(id, journal: lines)
        let index = try JournalReader.index(sessionDirectory: dir)
        let search = try JournalSearch.find("unique phrase", in: index, sessionDirectory: dir)
        XCTAssertEqual(search.count, 1)
        XCTAssertNil(search.hit(at: -1))
        XCTAssertNil(search.hit(at: 1))
        let hit = try XCTUnwrap(search.hit(at: 0))
        XCTAssertEqual(hit.position, 839)
        XCTAssertEqual(index.entries[hit.position].turn, 420)
        let message = try XCTUnwrap(JournalReader.messages(index, range: 839..<840, sessionDirectory: dir).first)
        XCTAssertEqual(try search.highlight(hit, in: message), NSRange(location: 2, length: 13))
    }

    func testFindCountsOccurrencesAndRespectsPreviewLimitsAndUnicode() throws {
        let dir = try fixture.session(id, journal: [user("🐈 café cAFE\u{301}"), user("CAFÉ", queued: true),
                                                    assistant(String(repeating: "x", count: 20_000) + "café")])
        let index = try JournalReader.index(sessionDirectory: dir)
        let search = try JournalSearch.find("café", in: index, sessionDirectory: dir)
        let page = try JournalReader.messages(index, range: 0..<3, sessionDirectory: dir)
        XCTAssertEqual(search.count, 3)
        XCTAssertEqual((0..<3).compactMap { search.hit(at: $0)?.position }, [0, 0, 1])
        XCTAssertEqual((0..<3).compactMap { search.hit(at: $0)?.occurrence }, [0, 1, 0])
        let hit = try XCTUnwrap(search.hit(at: 1))
        let range = try search.highlight(hit, in: page[0])
        XCTAssertEqual((page[0].text as NSString).substring(with: range), "cAFE\u{301}")
        XCTAssertEqual(try JournalSearch.find("xx", in: index, sessionDirectory: dir).count, 10_000)
        XCTAssertEqual(try JournalSearch.find("", in: index, sessionDirectory: dir).count, 0)
    }

    func testFindCancellationAndChangedJournal() throws {
        let dir = try fixture.session(id, journal: [user("Find me"), assistant("answer")])
        let index = try JournalReader.index(sessionDirectory: dir)
        var calls = 0
        XCTAssertThrowsError(try JournalSearch.find("me", in: index, sessionDirectory: dir) {
            calls += 1
            return calls == 3
        }) { XCTAssertTrue($0 is CancellationError) }
        try fixture.writeJournal(id, user("replaced") + "\n")
        assertFails(try JournalSearch.find("Find", in: index, sessionDirectory: dir)) { $0 == .journalChanged }
    }
}

extension JournalTests {
    func testPromptPositionsAfterRewindIgnoreQueuedAndContextOnlyMessages() throws {
        let dir = try fixture.session(id, journal: [assistant("intro"), user("queued", queued: true),
            user("initial"), user("hidden", contextOnly: true), assistant("first answer"),
            user("follow-up", queued: true), user("discarded"), rewind(1), user("replacement"), assistant("last")])
        let index = try JournalReader.index(sessionDirectory: dir)
        XCTAssertEqual(index.turnCount, 2)
        XCTAssertEqual(index.promptPosition(turn: 1), 2)
        XCTAssertEqual(index.promptPosition(turn: 2), 5)
        XCTAssertNil(index.promptPosition(turn: 0))
        XCTAssertNil(index.promptPosition(turn: 3))
        XCTAssertNil(JournalIndex.empty.promptPosition(turn: 1))
    }
}
