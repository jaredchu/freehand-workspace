import XCTest
@testable import ScheduleBridge
@testable import FreehandWorkspace

final class ScheduleDraftCheckTests: XCTestCase {
    private func preview() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["WORKSPACE_TEST_PREVIEW"] else {
            throw XCTSkip("Set WORKSPACE_TEST_PREVIEW to a trusted staged Preview app")
        }
        let app = try XCTUnwrap(Bundle(path: path))
        XCTAssertEqual(app.bundleIdentifier, ScheduleCapture.previewID)
        return try XCTUnwrap(app.resourceURL)
    }

    private func review(_ value: ScheduleDraft, now: Date = ScheduleDraft.demoDate) throws -> ScheduleDraftBook.Review {
        let book = ScheduleDraftBook()
        return try XCTUnwrap(book.review(value, in: book.new(project: nil), now: now))
    }

    func testOnlyReviewedEngineFieldsEnterTOML() throws {
        let draft = ScheduleDraft(id: "fiction", name: "not in TOML", assistance: .failure,
                                  prompt: "  **Tóm tắt**\r\n[[jobs]]\nenabled = true\n")
        let result = try review(draft)
        let check = try ScheduleDraftCheck(result)
        let request = try JSONDecoder().decode(ScheduleDraftCheck.Request.self, from: check.input)
        XCTAssertEqual(request.content, "**Tóm tắt**\n[[jobs]]\nenabled = true")
        XCTAssertEqual(request.content, result.proposed.fields.first { $0.id == "Prompt" }?.value)
        XCTAssertTrue(request.toml.contains("enabled = false"))
        XCTAssertEqual(request.toml.components(separatedBy: "[[jobs]]").count, 2)
        for text in [draft.name, "enabled = true", "Tóm tắt", "On failure", "allow_user_commands", "write_files"] {
            XCTAssertFalse(request.toml.contains(text))
        }
        XCTAssertEqual(check.reviewID, result.id)
        XCTAssertNotEqual(check.reviewID, try review(draft).id)
        XCTAssertThrowsError(try check.verify(Data("{}".utf8)))
    }

    func testPreviewTransportLimitIsInBytesAndNeverTruncates() throws {
        let draft = ScheduleDraft(id: "oversize", name: "Demo", prompt: String(repeating: "ả", count: 6000))
        let value = try review(draft)
        XCTAssertThrowsError(try ScheduleDraftCheck(value)) {
            XCTAssertEqual($0 as? ScheduleDraftCheck.Failure, .tooLarge)
        }
        var tooLong = draft
        tooLong.prompt = String(repeating: "a", count: 65537)
        XCTAssertFalse(tooLong.errors.isEmpty)
    }

    func testPreviewRoundTripEverySampleScript() throws {
        let resources = try preview()
        for script in ScheduleDraft.Script.allCases {
            let draft = ScheduleDraft(id: "weekly-export", name: "Demo", project: "Orchard", kind: .script,
                                      weekdays: ["Sat", "Mon"], zone: "Asia/Kolkata", grace: "60", timeout: "43200", script: script)
            let check = try ScheduleDraftCheck(review(draft))
            XCTAssertTrue(check.toml.contains("allow_script = false"))
            let output = try ScheduleCapture.checkDraft(check.input, resources: resources)
            try check.verify(output)
            var invalid = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
            invalid["allowScript"] = true
            XCTAssertThrowsError(try check.verify(JSONSerialization.data(withJSONObject: invalid)))
        }
    }

    func testPreviewAgentCalendarPromptAndPermissions() throws {
        let resources = try preview()
        for (instant, time) in [("2026-03-07T12:00:00Z", "02:30"), ("2026-11-01T05:00:00Z", "01:30"),
                                ("2026-11-01T05:31:00Z", "01:30")] {
            let date = try XCTUnwrap(ISO8601DateFormatter().date(from: instant))
            let agent = ScheduleDraft(id: "notes", name: "Demo", weekdays: ["Sun"], at: time, zone: "America/New_York",
                                      grace: "1440", timeout: "3600", prompt: "\r\n Đọc [bản mẫu] và `README.md`.\n",
                                      model: "test/model:1", effort: "high", reads: ["context.md", "README.md"])
            let check = try ScheduleDraftCheck(review(agent, now: date))
            let output = try ScheduleCapture.checkDraft(check.input, resources: resources)
            try check.verify(output)
            let actual = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
            for (field, different) in ["id": "other", "digest": "bad", "enabled": true, "model": "other",
                                       "slots": [0, 1, 2], "reads": [], "zone": "Etc/UTC", "grace": 1] as [String: Any] {
                var invalid = actual
                invalid[field] = different
                XCTAssertThrowsError(try check.verify(JSONSerialization.data(withJSONObject: invalid)), field)
            }
        }
    }

    func testPreviewRejectsTamperingAndMissingEngine() throws {
        let resources = try preview()
        let check = try ScheduleDraftCheck(review(ScheduleDraft(id: "test", name: "Demo", kind: .script)))
        let request = try JSONDecoder().decode(ScheduleDraftCheck.Request.self, from: check.input)
        let altered = ScheduleDraftCheck.Request(project: request.project, toml: request.toml.replacingOccurrences(
            of: "allow_script = false", with: "allow_script = true"), content: request.content, clock: request.clock)
        XCTAssertThrowsError(try ScheduleCapture.checkDraft(JSONEncoder().encode(altered), resources: resources))
        XCTAssertThrowsError(try ScheduleCapture.checkDraft(check.input, resources: resources.appendingPathComponent("absent")))
    }
}
