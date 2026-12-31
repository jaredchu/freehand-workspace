import XCTest
@testable import FreehandWorkspace

final class ScheduleDraftTests: XCTestCase {
    private let clock = ScheduleDraft.demoDate.addingTimeInterval(3)

    private func agent() -> ScheduleDraft {
        ScheduleDraft(id: "daily-brief", name: "Daily brief", prompt: "Summarize the changes.")
    }

    func testNativeReviewKeepsAgentDefaultAndScriptIndependent() throws {
        let book = ScheduleDraftBook(folder: nil)
        XCTAssertFalse(book.requiresLegacyCheck)
        let editor = book.new(project: nil)
        XCTAssertEqual(editor.initial.kind, .agent)
        var value = agent()
        // Larger than the old TOML transport envelope but within the Swift form limit.
        value.prompt = String(repeating: "x", count: 18000)
        let ai = try XCTUnwrap(book.review(value, in: editor, now: clock))
        XCTAssertEqual(ai.proposed.prompt, value.prompt)
        XCTAssertTrue(book.save(ai))
        value.kind = .script
        value.id = "sample-mirror"
        let script = try XCTUnwrap(book.review(value, in: book.new(project: nil), now: clock))
        XCTAssertEqual(script.slots, ai.slots)
        XCTAssertEqual(script.slots.count, 3)
        XCTAssertTrue(script.slots.allSatisfy { $0 > clock })
        XCTAssertTrue(script.proposed.prompt.isEmpty && script.proposed.model.isEmpty && script.proposed.reads.isEmpty)
        XCTAssertTrue(book.save(script))
        XCTAssertEqual(book.drafts.map(\.kind), [.agent, .script])
        let legacy = ScheduleDraftBook(folder: "unopened")
        XCTAssertTrue(legacy.requiresLegacyCheck)
        XCTAssertFalse(legacy.save(ai))
        legacy.lock()
        XCTAssertTrue(legacy.requiresLegacyCheck)
        XCTAssertFalse(legacy.save(script))
    }

    func testCalendarUsesLocalWeekdayAndStrictlyFutureDates() {
        var draft = agent()
        draft.weekdays = ["Tue"]
        draft.at = "09:00"
        let formatted = ISO8601DateFormatter()
        XCTAssertEqual(draft.upcoming(after: ScheduleDraft.demoDate).map(formatted.string),
                       ["2026-05-19T02:00:00Z", "2026-05-26T02:00:00Z", "2026-06-02T02:00:00Z"])
        draft.zone = "America/Los_Angeles"
        draft.weekdays = ["Mon"]
        draft.at = "19:01"
        XCTAssertEqual(draft.upcoming(after: clock).first, formatted.date(from: "2026-05-12T02:01:00Z"))
        draft.zone = "Asia/Kolkata"
        draft.weekdays = ["Tue"]
        draft.at = "08:00"
        XCTAssertEqual(draft.upcoming(after: clock).first, formatted.date(from: "2026-05-12T02:30:00Z"))
    }

    func testCalendarSkipsGapAndDoesNotUseSecondFold() throws {
        let formatter = ISO8601DateFormatter()
        var draft = agent()
        draft.zone = "America/New_York"
        draft.weekdays = ["Sun"]
        draft.at = "02:30"
        let spring = try XCTUnwrap(formatter.date(from: "2026-03-07T12:00:00Z"))
        XCTAssertEqual(draft.upcoming(after: spring).map(formatter.string),
                       ["2026-03-15T06:30:00Z", "2026-03-22T06:30:00Z", "2026-03-29T06:30:00Z"])
        draft.at = "01:30"
        let fall = try XCTUnwrap(formatter.date(from: "2026-11-01T05:00:00Z"))
        XCTAssertEqual(draft.upcoming(after: fall).first, formatter.date(from: "2026-11-01T05:30:00Z"))
        XCTAssertEqual(draft.upcoming(after: fall.addingTimeInterval(1900)).first,
                       formatter.date(from: "2026-11-08T06:30:00Z"))
    }

    func testInvalidTimingAndAccessBlockReview() {
        let book = ScheduleDraftBook()
        let editor = book.new(project: nil)
        let invalid: [(inout ScheduleDraft) -> Void] = [
            { $0.at = "24:00" }, { $0.at = "8:00" }, { $0.at = "09:60" }, { $0.at = "00:00\n" },
            { $0.zone = "Missing/Zone" }, { $0.weekdays = [] }, { $0.weekdays = ["Tues"] },
            { $0.grace = "0" }, { $0.grace = "1441" }, { $0.timeout = "3601" }, { $0.timeout = "-5" },
            { $0.prompt = " \n " }, { $0.reads = [] }, { $0.reads = ["../hidden"] },
            { $0.model = "x y" }, { $0.effort = "auto" }, { $0.project = "other" },
            { $0.id = "-bad" }, { $0.id = "A" }, { $0.id = String(repeating: "a", count: 65) },
            { $0.name = " " }, { $0.name = "Line\nbreak" }
        ]
        for (index, change) in invalid.enumerated() {
            var draft = agent()
            change(&draft)
            XCTAssertNil(book.review(draft, in: editor, now: clock), "Case \(index)")
        }
        XCTAssertTrue(book.drafts.isEmpty)
    }

    func testScriptAndAgentLimitsAndDigest() {
        var value = agent()
        value.grace = "1440"
        value.timeout = "3600"
        XCTAssertTrue(value.errors.isEmpty)
        value.kind = .script
        XCTAssertFalse(value.errors.isEmpty)
        value.grace = "60"
        value.timeout = "43200"
        XCTAssertTrue(value.errors.isEmpty)
        XCTAssertEqual(value.script.digest, "f282f994006def748afb0d5ddf6ba46ee3d2cb6ad77729a9e872184bbeed31b6")
        XCTAssertFalse(value.fields.contains { $0.id == "Prompt" })
        value.grace = "61"
        XCTAssertFalse(value.errors.isEmpty)
        value.grace = "1"
        value.timeout = "43201"
        XCTAssertFalse(value.errors.isEmpty)
    }

    func testReservedIDsCoverOtherProjectsAndUnsupportedTimers() {
        let book = ScheduleDraftBook()
        let editor = book.new(project: "Orchard")
        XCTAssertEqual(editor.initial.project, "Orchard")
        for job in ScheduleDemo(project: nil).jobs {
            var value = agent()
            value.id = job.id
            XCTAssertNil(book.review(value, in: editor, now: clock))
            XCTAssertEqual(ScheduleDraft.sample(job) == nil, job.kind == "Local timer")
        }
    }

    func testUnassignedAgentMustChooseProjectBeforeReview() throws {
        let job = try XCTUnwrap(ScheduleDemo(project: nil).jobs.first { $0.id == "digest" })
        let book = ScheduleDraftBook()
        let editor = book.edit(try XCTUnwrap(ScheduleDraft.sample(job)))
        var draft = editor.initial
        draft.prompt = "Describe the report."
        XCTAssertNil(book.review(draft, in: editor, now: clock))
        draft.project = "Orchard"
        let review = try XCTUnwrap(book.review(draft, in: editor, now: clock))
        XCTAssertEqual(review.oldValue(for: try XCTUnwrap(draft.fields.first { $0.id == "Project" })), "Unassigned")
    }

    func testSwitchingToScriptDropsHiddenAgentInputs() throws {
        let book = ScheduleDraftBook()
        var draft = agent()
        draft.kind = .script
        let review = try XCTUnwrap(book.review(draft, in: book.new(project: nil), now: clock))
        XCTAssertTrue(book.save(review))
        let saved = try XCTUnwrap(book.drafts.first)
        XCTAssertEqual(saved.prompt, "")
        XCTAssertTrue(saved.reads.isEmpty)
        XCTAssertEqual(saved.model, "")
        XCTAssertEqual(saved.effort, "")
    }

    func testSaveRequiresReviewedSnapshotAndRejectsReplayOrStaleEdit() throws {
        let book = ScheduleDraftBook()
        let editor = book.new(project: nil)
        var value = agent()
        let review = try XCTUnwrap(book.review(value, in: editor, now: clock))
        value.name = "New name"
        XCTAssertTrue(book.drafts.isEmpty)
        XCTAssertTrue(book.save(review))
        XCTAssertEqual(book.drafts, [agent()])
        XCTAssertFalse(book.save(review))
        XCTAssertNil(book.review(value, in: editor, now: clock))
        let edit = book.edit(agent())
        let rename = try XCTUnwrap(book.review(value, in: edit, now: clock))
        value.name = "Other name"
        let stale = try XCTUnwrap(book.review(value, in: edit, now: clock))
        XCTAssertTrue(book.save(rename))
        XCTAssertFalse(book.save(stale))
        XCTAssertEqual(book.drafts.map(\.name), ["New name"])
    }

    func testEditingSampleShowsEffectiveChangesAndPreservesOriginal() throws {
        let demo = ScheduleDemo(project: "Harbor")
        let index = try XCTUnwrap(demo.jobs.first { $0.id == "index" })
        let original = try XCTUnwrap(ScheduleDraft.sample(index))
        let book = ScheduleDraftBook()
        let edit = book.edit(original)
        var value = edit.initial
        XCTAssertNil(book.review(value, in: edit, now: clock))
        value.at = "10:30"
        value.reads.insert("context.md")
        value.assistance = .failure
        let review = try XCTUnwrap(book.review(value, in: edit, now: clock))
        XCTAssertEqual(value.fields.filter { review.oldValue(for: $0) != nil }.map(\.id),
                       ["Schedule", "AI assistance", "Read only"])
        XCTAssertTrue(book.save(review))
        XCTAssertEqual(book.edit(original).initial, value)
        XCTAssertEqual(demo.jobs.first { $0.id == "index" }?.status, .failed)
        XCTAssertEqual(demo.jobs.first { $0.id == "index" }?.slot, "08:30")
        XCTAssertEqual(demo.jobs.count, 4)
        var renamed = value
        renamed.id = "moved"
        XCTAssertNil(book.review(renamed, in: book.edit(value), now: clock))
        var changed = value
        changed.kind = .script
        XCTAssertNil(book.review(changed, in: book.edit(value), now: clock))
    }
}
