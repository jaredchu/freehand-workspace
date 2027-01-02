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

    func testScriptOptionsValidateBeforeReviewAndSurviveApproval() throws {
        func parse(_ base: String, _ extra: [String: String]) throws -> NativePlan {
            var values = try JSONDecoder().decode([String: String].self, from: Data(base.utf8))
            for (key, value) in extra { values[key] = value }
            let request = try CLI.parse(["create", "--stdin"]) { try JSONEncoder().encode(values) }
            guard case .create(let plan) = request else { throw CLI.Issue.usage }
            return plan
        }
        for value in ["", "01", "-1", "61", " 5", "1.5", "+1"] {
            XCTAssertThrowsError(try parse(script, ["graceMinutes": value]))
        }
        for value in ["", "-ab", "Job", "a_b", "name\n", "á", String(repeating: "a", count: 65)] {
            XCTAssertThrowsError(try parse(script, ["jobID": value]))
        }
        for extra in [["graceMinutes": "5"], ["jobID": "ok"], ["environment": "PATH"]] {
            XCTAssertThrowsError(try parse(agent, extra))
        }
        XCTAssertThrowsError(try parse(script, ["environment": "TZ"]))
        let id = UUID()
        func draft(_ options: [String: String]) throws -> NativeDraft {
            NativeDraft(id: id, revision: 1, plan: try parse(script, options))
        }
        let original = try draft([:])
        let old = try NativeScriptApproval(original).command
        let oldData = try old.encoded()
        XCTAssertFalse(String(decoding: oldData, as: UTF8.self).contains("graceMinutes"))
        XCTAssertFalse(String(decoding: oldData, as: UTF8.self).contains("jobID"))
        let compatible = try NativeDraftStore.payload([original])
        XCTAssertEqual(try JSONDecoder().decode([NativeDraft].self, from: compatible), [original])
        for n in [0, 1, 10, 60] {
            let item = try draft(["graceMinutes": String(n)])
            let command = try NativeScriptApproval(item).command
            XCTAssertEqual(command.graceMinutes, n)
            XCTAssertNil(command.jobID)
            XCTAssertNotEqual(try command.digest(), try old.digest())
            XCTAssertThrowsError(try JSONDecoder().decode([NativeDraft].self, from: NativeDraftStore.payload([item])))
        }
        let job = "task-" + String(repeating: "a", count: 59)
        let extended = try draft(["jobID": job])
        let command = try NativeScriptApproval(extended).command
        XCTAssertNil(command.graceMinutes)
        XCTAssertEqual(command.jobID, job)
        XCTAssertNotEqual(try command.digest(), try old.digest())
        XCTAssertThrowsError(try JSONDecoder().decode([NativeDraft].self, from: NativeDraftStore.payload([extended])))
        var switched = extended.plan
        switched.kind = .agent
        XCTAssertFalse(switched.effective.usesScriptOptions)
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
        let extended = script.dropLast() + #","graceMinutes":"30","jobID":"example-task"}"#
        let update = try CLI.parse(["update", item.id.uuidString, "1", "--stdin"]) { Data(extended.utf8) }
        let change = try CLI.prepare(update, in: saved, projects: [project], now: Date())
        let result = try change.approve(in: saved)
        XCTAssertThrowsError(try change.approve(in: saved))
        let changed = try open()
        XCTAssertEqual(changed.drafts.first?.id, item.id)
        XCTAssertEqual(changed.drafts.first?.revision, 2)
        XCTAssertEqual(changed.drafts.first?.plan.arguments, "--first\nsecond value")
        let command = try NativeScriptApproval(XCTUnwrap(changed.drafts.first)).command
        XCTAssertEqual(command.graceMinutes, 30)
        XCTAssertEqual(command.jobID, "example-task")
        XCTAssertThrowsError(try CLI.prepare(update, in: changed, projects: [project], now: Date()))
        let list = try CLI.prepare(.list, in: changed, projects: [], now: Date()).approve(in: changed)
        let detail = try CLI.prepare(.inspect(item.id), in: changed, projects: [], now: Date()).approve(in: changed)
        for data in [receipt, result, list, detail] {
            let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(Set(rows[0].keys), ["id", "name", "revision", "kind", "cadence", "disabled"])
            XCTAssertEqual(rows[0]["disabled"] as? Bool, true)
            for value in [project, "Private sample", "fictional", "--first", "/example/private", "example-task", "jobID", "graceMinutes"] {
                XCTAssertNil(data.range(of: Data(value.utf8)))
            }
        }
    }
}
