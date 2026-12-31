import XCTest
@testable import FreehandCore

final class ScheduleJournalTests: XCTestCase {
    private var fixture: Fixture!
    private let id = "20261231-100000-a1b2c3"
    private var directory: String { fixture.sessionDirectory(id) }

    override func setUpWithError() throws { fixture = try Fixture() }
    override func tearDown() { fixture.remove() }

    private func user(_ text: String, queued: Bool = false, contextOnly: Bool = false) -> String {
        var fields: [String: Any] = ["kind": "user", "text": text, "ts": 9, "turn": 1, "images": 0]
        if queued { fields["queued"] = true }
        if contextOnly { fields["context_only"] = true }
        return line(fields)
    }

    private func assistant(_ text: String, contextOnly: Bool = false) -> String {
        var fields: [String: Any] = ["kind": "assistant", "text": text, "ts": 11, "turn": 2]
        if contextOnly { fields["context_only"] = true }
        return completed + "\n" + line(fields)
    }

    private func index(_ lines: [String]) throws -> JournalIndex {
        try fixture.session(id, journal: lines)
        return try ScheduleSession.buildIndex(directory)
    }

    private func read(_ source: JournalIndex, _ range: Range<Int>? = nil) throws -> ScheduleJournalPage {
        try ScheduleJournalPage.read(source, range: range ?? source.entries.indices, sessionDirectory: directory)
    }

    func testEscapesAndQueuedTextRoundTripWithoutPayloadOrMetadata() throws {
        let reply = "Ghi chú: \"a,b\", \\ \n```swift\nlet a = [\"key\": {}]\n```"
        let source = try index([
            assistant("prelude"), user("Start"), user("Follow-up", queued: true),
            assistant(reply),
            line(["kind": "tool_result", "text": "tool output"]),
            user("hidden", contextOnly: true), user("<context>hidden</context>caption"),
            assistant("direction\u{202E}override"), assistant("\u{1B}red"), assistant(" \t "),
            user("Discarded"), assistant("Discarded too"), rewind(2), user("New")
        ])
        let page = try read(source)
        XCTAssertEqual(page.messages.map(\.text), ["Start", "Follow-up", reply, "New"])
        XCTAssertEqual(page.messages.map(\.turn), [1, 1, 1, 3])
        XCTAssertEqual(page.messages.map(\.queued), [false, true, false, false])
        XCTAssertEqual(page.messages.map(\.role), [.user, .user, .assistant, .user])
        XCTAssertEqual(page.messages[2].id, source.entries[3].offset)
        XCTAssertEqual(page.excluded, 5)
    }

    func testRejectAmbiguousFlagsUnknownFieldsAndDuplicateKeys() throws {
        let blocked = [
            #""attachments":null"#, #""attachments":[]"#, #""attachment":"file""#,
            #""tool_call":{}"#, #""reasoning":"private""#, #""metadata":{"id":"x"}"#,
            #""queued":1"#, #""queued":true"#, #""context_only":"false""#,
            #""truncated":true"#, #""truncated":0"#, #""truncated":null"#,
            #""text":"second""#, #""te\u0078t":"also text""#,
            #""truncated":true,"truncated":false"#
        ].map { completed + "\n{\"ts\":11,\"turn\":2,\"kind\":\"assistant\",\"text\":\"blocked\",\($0)}" }
        let source = try index([user("Keep")] + blocked + [assistant("End")])
        XCTAssertEqual(source.entries.count, blocked.count + 2)
        let result = try read(source)
        XCTAssertEqual(result.messages.map(\.text), ["Keep", "End"])
        XCTAssertEqual(result.excluded, blocked.count)
    }

    func testCancellationDuringStrictIndexScanDoesNotReturnPrefix() throws {
        try fixture.session(id, journal: Array(repeating: user("Task"), count: 600))
        var checks = 0
        XCTAssertThrowsError(try JournalReader.index(sessionDirectory: directory, forSchedule: true) {
            checks += 1
            return checks == 2 // first in-scan checkpoint after the initial check
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(checks, 2)
    }

    func testAmbiguousUserBeforeRewindRejectsEntireIndex() throws {
        for userLine in [
            #"{"kind":"user","text":"Old","text":null}"#,
            #"{"kind":"user","text":3,"te\u0078t":"Old"}"#,
            #"{"kind":"user","text":"Old","queued":1}"#,
            #"{"kind":"user","text":"Old","queued":null}"#,
            #"{"kind":"user","text":"Old","context_only":"false"}"#,
            #"{"kind":"user","text":"Old","context_only":true,"context_only":false}"#
        ] {
            assertFails(try index([user("First"), userLine, assistant("Old"), rewind(1), user("Replacement")])) {
                if case .ambiguousRewind = $0 { return true }; return false
            }
        }
    }

    func testControlRecordsCannotHideOrChangeRewinds() throws {
        for record in [
            #"{"kind":"rewind","users":1,"users":0}"#,
            #"{"kind":"rewind","us\u0065rs":0,"users":1}"#,
            #"{"kind":"rewind","users":0,"kind":"tool_result"}"#,
            #"{"kind":"metadata","k\u0069nd":"rewind","users":0}"#,
            #"{"kind":"rewind","users":0.00000000000000000001}"#,
            #"{"kind":"rewind","users":1.0}"#,
            #"{"kind":"rewind","users":true}"#,
            #"{"kind":"rewind","users":99}"#,
            #"{"kind":"user","text":"ambiguous","queued":true,"queued":false}"#
        ] {
            let lines = [user("First"), assistant("Old"), record, user("New")]
            assertFails(try index(lines)) { if case .ambiguousRewind = $0 { return true }; return false }
        }
        let checked = try index([user("First"), assistant("Old"), rewind(0), user("New")])
        XCTAssertEqual(try read(checked).messages.map(\.text), ["New"])
        let ordinary = try JournalReader.index(sessionDirectory: directory)
        XCTAssertEqual(ordinary.entries, checked.entries)
        XCTAssertThrowsError(try read(ordinary), "No bypass via an unchecked History index")
    }

    func testRejectInvalidPagesAndIncompleteIndexes() throws {
        let source = try index([user("Start")] + Array(repeating: assistant("Reply"), count: 64))
        for range in [-1..<1, 0..<0, 0..<66, Int.min..<Int.max] {
            XCTAssertThrowsError(try read(source, range)) { XCTAssertEqual($0 as? ScheduleJournalPage.Failure, .invalidRange) }
        }
        XCTAssertEqual(try read(source, 0..<64).messages.count, 64)
        XCTAssertThrowsError(try read(source)) { XCTAssertEqual($0 as? ScheduleJournalPage.Failure, .pageTooLarge) }
        for tail in ["{broken", "not-json\n"] {
            try fixture.writeJournal(id, user("Start") + "\n" + tail)
            let invalid = try ScheduleSession.buildIndex(directory)
            XCTAssertThrowsError(try read(invalid)) { XCTAssertEqual($0 as? ScheduleJournalPage.Failure, .incompleteIndex) }
        }
    }

    func testOversizedEntriesSkippedBeforeReadAndCumulativeLimitRefusesPage() throws {
        let start = user("Start"), end = assistant("End")
        let source = try index([start, assistant(String(repeating: "x", count: 200_000)), end])
        let page = try read(source)
        XCTAssertEqual(page.bytesRead, start.utf8.count + end.utf8.count - completed.utf8.count - 1)
        XCTAssertEqual(page.messages.map(\.text), ["Start", "End"])
        XCTAssertEqual(page.excluded, 1)
        let big = user(String(repeating: " ", count: 120_000))
        let many = try index([start] + Array(repeating: big, count: 5))
        XCTAssertThrowsError(try read(many)) { XCTAssertEqual($0 as? ScheduleJournalPage.Failure, .pageTooLarge) }
        XCTAssertEqual(try read(many, 1..<5).bytesRead, 4 * big.utf8.count)
    }

    func testMutationDuringReadOrBeforeOpeningRejectsWholePage() throws {
        let source = try index([user("Question"), assistant("Answer")])
        assertFails(try ScheduleJournalPage.read(source, range: 0..<2, sessionDirectory: directory) {
            try self.fixture.writeJournal(self.id, user("New question") + "\n")
        }) { $0 == .journalChanged }
        assertFails(try read(source)) { $0 == .journalChanged }
    }

    func testBoundedPageOnTenThousandTurns() async throws {
        let path = directory
        let row = [user("Hello"), line(["kind": "tool_result", "text": String(repeating: "x", count: 1024)]), assistant("World")]
        try fixture.session(id, journal: Array(repeating: row, count: 10_000).flatMap { $0 })
        let expected = 20 * (row[0].utf8.count + row[2].utf8.count - completed.utf8.count - 1)
        try await Task.detached {
            let clock = ContinuousClock()
            let start = clock.now
            let source = try ScheduleSession.buildIndex(path)
            let indexed = clock.now
            XCTAssertEqual(source.turnCount, 10_000)
            let range = 19_960..<20_000
            for _ in 0..<20 {
                let page = try ScheduleJournalPage.read(source, range: range, sessionDirectory: path)
                XCTAssertEqual(page.bytesRead, expected)
                XCTAssertEqual(page.messages.count, 40)
                XCTAssertEqual(page.messages.first?.turn, 9981)
                XCTAssertEqual(page.messages.last?.turn, 10_000)
            }
            let elapsed = indexed.duration(to: clock.now)
            print("Synthetic: \(source.snapshot.size) journal bytes; index \(start.duration(to: indexed)); " +
                  "20 page checks \(elapsed); \(expected) record bytes per page")
        }.value
    }
}

extension ScheduleJournalTests {
    func testCLI020ShapesKeepOnlyStandaloneTextAfterRewind() throws {
        let page = try read(index([
            #"{"ts":1790000000.23,"turn":0,"kind":"user","text":"<context>internal</context>First","images":0}"#,
            #"{"ts":1790000001.5,"turn":1,"kind":"user","text":"hidden","context_only":true}"#,
            #"{"ts":1790000001.5,"turn":1,"kind":"model_call","status":"completed","incomplete":null}"#,
            #"{"ts":1790000001.5,"turn":1,"kind":"assistant","text":"**Ready**"}"#,
            #"{"ts":1790000002.5,"turn":1,"kind":"user","text":"Bổ sung","images":0,"queued":true}"#,
            #"{"ts":1790000003.5,"turn":2,"kind":"user","text":"Steer","queued":true,"steered":true}"#,
            #"{"ts":1790000004.5,"turn":3,"kind":"user","text":"Caption","images":1,"queued":true}"#,
            #"{"ts":1790000005.5,"turn":3,"kind":"tool_result","text":"internal"}"#,
            #"{"ts":1790000006.5,"turn":4,"kind":"user","text":"Removed","images":0}"#,
            #"{"ts":1790000007.5,"turn":4,"kind":"rewind","users":1}"#,
            #"{"ts":1790000008.5,"turn":4,"kind":"user","text":"New","images":0}"#
        ]))
        XCTAssertEqual(page.messages.map(\.text), ["**Ready**", "Bổ sung", "Steer", "New"])
        XCTAssertEqual(page.messages.map(\.turn), [1, 1, 1, 2])
        XCTAssertEqual(page.messages.map(\.queued), [false, true, true, false])
        XCTAssertEqual(page.excluded, 2)
    }

    func testMarkerFreeRowsNeverSelectTheDemoSchemaEvenWithCallEvidence() throws {
        let request = #"{"kind":"user","text":"Demo"}"#
        let response = #"{"kind":"assistant","text":"Demo reply"}"#
        let oldSample = #"{"kind":"user","text":"Old","queued":false,"truncated":false,"context_only":false}"#
        let source = try index([request, oldSample, response, completed, response, reply,
                                user("Valid"), assistant("OK")])
        let page = try read(source)
        XCTAssertEqual(page.messages.map(\.text), ["Valid", "OK"])
        XCTAssertEqual(page.excluded, 5)
        XCTAssertTrue(try read(index([request, completed, response])).messages.isEmpty)
    }

    func testPartialCLIEnvelopesAndImageCountsCannotFallBackToSamples() throws {
        let invalid = [
            #""images":0"#, #""turn":0,"images":0"#, #""ts":2.5,"images":0"#,
            #""ts":true,"turn":1,"images":0"#, #""ts":2.5,"turn":false,"images":0"#,
            #""ts":2.5,"turn":1.0,"images":0"#, #""ts":2.5,"turn":1"#,
            #""ts":2.5,"turn":1,"steered":true"#,
            #""ts":2.5,"turn":1,"queued":true,"steered":true,"images":1"#,
            #""ts":2.5,"turn":1,"queued":true,"steered":1"#,
            #""ts":2.5,"turn":1,"images":0,"metadata":"other""#
        ] + ["true", "false", "1", "-1", "null", "\"0\"", "0.0", "0e0", "1e-400"].map {
            "\"ts\":2.5,\"turn\":1,\"images\":\($0)"
        }
        let rows = invalid.map { "{\"kind\":\"user\",\"text\":\"Blocked\",\($0)}" }
        let page = try read(index(rows + [
            completed, #"{"kind":"assistant","ts":11,"turn":2,"text":"Blocked","images":0}"#,
            completed, #"{"kind":"assistant","ts":11,"turn":2,"text":"Blocked","queued":false}"#,
            assistant(String(repeating: "a\u{301}", count: 2000)), assistant("Allowed")
        ]))
        XCTAssertEqual(page.messages.map(\.text), ["Allowed"])
    }
}

extension ScheduleJournalTests {
    // Minimized 0.2.0 Controller.turn shapes. History must keep offsets and turn
    // numbering even when the strict page omits part of the displayed exchange.
    private var completed: String {
        #"{"ts":10.1,"turn":2,"kind":"model_call","status":"completed","incomplete":null}"#
    }
    private var reply: String { #"{"ts":10.2,"turn":2,"kind":"assistant","text":"Answer"}"# }

    func testStoppedFragmentBeforeAndAfterInterruptDoesNotEnterPicker() throws {
        let stopped = #"{"ts":10.3,"turn":2,"kind":"interrupt"}"#
        for rows in [[user("Start"), reply], [user("Start"), reply, stopped],
                     [user("Start"), completed, reply, stopped]] {
            let source = try index(rows)
            let display = try JournalReader.index(sessionDirectory: directory)
            XCTAssertEqual(display.entries.map(\.offset), source.entries.map(\.offset))
            let visible = try JournalReader.messages(display, range: 1..<2, sessionDirectory: directory)
            XCTAssertEqual(visible.map(\.text), ["Answer"])
            let selection = try read(source, 1..<2)
            XCTAssertTrue(selection.messages.isEmpty)
            XCTAssertEqual(selection.excluded, 1)
            XCTAssertEqual(selection.bytesRead, 0)
        }
    }

    func testInterruptedHiddenAssistantDoesNotExcludeEarlierVisibleReply() throws {
        let source = try index([user("Start"), completed, reply,
                                assistant("Hidden", contextOnly: true), #"{"kind":"interrupt"}"#])
        XCTAssertEqual(try read(source).messages.map(\.text), ["Start", "Answer"])
    }

    func testOutputLimitThenCompletedCallAcrossPageBoundaries() throws {
        let source = try index([
            user("Start"),
            #"{"ts":9.1,"turn":1,"kind":"model_call","status":"incomplete","incomplete":{"reason":"max_output_tokens"}}"#,
            #"{"ts":9.2,"turn":1,"kind":"assistant","text":"Cut off"}"#,
            #"{"ts":10.0,"turn":2,"kind":"user","text":"Follow up","queued":true,"steered":true}"#,
            completed, #"{"kind":"input_transformations","entries":[]}"#, reply, reply
        ])
        XCTAssertEqual(try read(source, 0..<2).messages.map(\.text), ["Start"])
        let page = try read(source, 2..<5)
        XCTAssertEqual(page.messages.map(\.text), ["Follow up", "Answer"])
        XCTAssertEqual(page.messages.map(\.turn), [1, 1])
        XCTAssertEqual(page.excluded, 1)
    }

    func testCompletionCannotCrossTurnsRewindsOrAmbiguousMetadata() throws {
        for prefix in [[completed, user("Next")], [completed, rewind(1)],
                       [completed, #"{"kind":"tool_result"}"#],
                       [completed.replacingOccurrences(of: "null", with: "{}")],
                       [completed.replacingOccurrences(of: "completed", with: "incomplete")],
                       [completed.replacingOccurrences(of: "\"turn\":2", with: "\"turn\":3")],
                       [completed.replacingOccurrences(of: "null", with: "null,\"purpose\":\"compaction\"")]] {
            let source = try index([user("First")] + prefix + [reply])
            XCTAssertFalse(try read(source).messages.contains { $0.role == .assistant })
        }
        for invalid in [completed.replacingOccurrences(of: "null", with: "null,\"status\":\"failed\""),
                        completed.replacingOccurrences(of: "\"turn\":2", with: "\"turn\":2.0")] {
            XCTAssertThrowsError(try index([user("Question"), invalid, reply]))
        }
    }
}
