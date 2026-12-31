import XCTest
@testable import FreehandWorkspace

final class NativeScheduleCLITests: XCTestCase {
    private typealias CLI = NativeScheduleCLI
    private let project = "/Projects/Harbor"
    private let agent = #"{"name":"Digest","project":"/Projects/Harbor","time":"08:00","zone":"Asia/Ho_Chi_Minh","model":"fictional","prompt":"Private sample"}"#
    private let script = #"{"name":"Report","project":"/Projects/Harbor","weekdays":"Mon,Wed","time":"08:00","zone":"Etc/UTC","kind":"script","executable":"/example/private","arguments":"--first\nsecond value"}"#

    func testOfflinePreviewAndRejectUnrecognizedOrMixedInput() throws {
        guard case .preview(let plan) = try CLI.parse(["preview", "--stdin"], input: { Data(agent.utf8) }) else { return XCTFail() }
        XCTAssertEqual(plan.kind, .agent)
        XCTAssertEqual(plan.access, .none)
        let reply = try CLI.preview(plan, now: Date())
        XCTAssertFalse(String(decoding: reply, as: UTF8.self).contains("Private"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        XCTAssertEqual((json["previewUTC"] as? [String])?.count, 3)
        XCTAssertEqual(json["saved"] as? Bool, false)
        for extra in ["enabled", "password", "executable", "unknown", "arguments"] {
            let data = Data((agent.dropLast() + ",\"\(extra)\":\"yes\"}").utf8)
            XCTAssertThrowsError(try CLI.parse(["create", "--stdin"]) { data })
        }
        for data in [Data(), Data(repeating: 32, count: CLI.limit + 1), Data(script.replacingOccurrences(of: "Mon,Wed", with: "Mon,Mon").utf8)] {
            XCTAssertThrowsError(try CLI.parse(["create", "--stdin"]) { data })
        }
        for args in [["create", "--password"], ["run"], ["pause"], ["enable"], ["history"], ["update", UUID().uuidString, "0", "--stdin"]] {
            XCTAssertThrowsError(try CLI.parse(args) { XCTFail("Should not read input"); return Data() })
        }
    }

    func testCallerCanDistinguishCapacityConflictAndUncertainWrite() {
        XCTAssertEqual(CLI.issue(for: NativeDraftStore.Failure.size), .libraryFull)
        XCTAssertEqual(CLI.issue(for: NativeDraftStore.Failure.conflict), .staleOrMissing)
        XCTAssertEqual(CLI.issue(for: NativeDraftStore.Failure.uncertain), .uncertain)
        XCTAssertEqual(CLI.issue(for: NativeDraftStore.Failure.unavailable), .unavailable)
        XCTAssertEqual(CLI.issue(for: CLI.Issue.invalidProject), .invalidProject)
    }

    func testReviewGateRedactionAndVersionedReplacement() throws {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let home = URL(fileURLWithPath: tmp).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        func open(_ create: Bool = false) throws -> NativeDraftStore {
            try NativeDraftStore.openLibrary(home: home.path, password: "fictional demo only", create: create)
        }
        let blank = try open(true)
        let request = try CLI.parse(["create", "--stdin"]) { Data(agent.utf8) }
        XCTAssertThrowsError(try CLI.prepare(request, in: blank, projects: [], now: Date()))
        let decision = try CLI.prepare(request, in: blank, projects: [project], now: Date())
        XCTAssertTrue(try open().drafts.isEmpty)
        let receipt = try decision.approve(in: blank)
        let saved = try open(), item = try XCTUnwrap(saved.drafts.first)
        XCTAssertEqual(item.plan.prompt, "Private sample")
        let update = try CLI.parse(["update", item.id.uuidString, "1", "--stdin"]) { Data(script.utf8) }
        let change = try CLI.prepare(update, in: saved, projects: [project], now: Date())
        let result = try change.approve(in: saved)
        XCTAssertThrowsError(try change.approve(in: saved))
        let changed = try open()
        XCTAssertEqual(changed.drafts.first?.id, item.id)
        XCTAssertEqual(changed.drafts.first?.revision, 2)
        XCTAssertEqual(changed.drafts.first?.plan.arguments, "--first\nsecond value")
        XCTAssertThrowsError(try CLI.prepare(update, in: changed, projects: [project], now: Date()))
        let list = try CLI.prepare(.list, in: changed, projects: [], now: Date()).approve(in: changed)
        let detail = try CLI.prepare(.inspect(item.id), in: changed, projects: [], now: Date()).approve(in: changed)
        for data in [receipt, result, list, detail] {
            let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(Set(rows[0].keys), ["id", "name", "revision", "kind", "cadence", "disabled"])
            XCTAssertEqual(rows[0]["disabled"] as? Bool, true)
            for value in [project, "Private sample", "fictional", "--first", "/example/private"] {
                XCTAssertNil(data.range(of: Data(value.utf8)))
            }
        }
    }
}
