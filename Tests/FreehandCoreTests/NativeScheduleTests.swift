import XCTest
import FreehandCore

final class NativeScheduleTests: XCTestCase {
    private let iso = ISO8601DateFormatter()

    func testRejectsInvalidOrPartiallyRecognizedCalendar() {
        for time in ["24:00", "9:00", "09:60", "09:00\n", "09:00:00", "٠٩:٠٠"] {
            XCTAssertNil(NativeSchedule(weekdays: ["Mon"], at: time, zone: "Etc/UTC"))
        }
        XCTAssertNil(NativeSchedule(weekdays: [], at: "12:00", zone: "Etc/UTC"))
        XCTAssertNil(NativeSchedule(weekdays: ["Tue", "bad"], at: "12:00", zone: "Etc/UTC"))
        XCTAssertNil(NativeSchedule(weekdays: ["Wed"], at: "12:00", zone: "Unknown"))
    }

    func testActivationAndClaimAreBothExclusiveAcrossLocalNewYear() throws {
        let schedule = try XCTUnwrap(NativeSchedule(weekdays: Set(NativeSchedule.days), at: "00:00", zone: "Asia/Ho_Chi_Minh"))
        let slot = try XCTUnwrap(iso.date(from: "2026-12-31T17:00:00Z"))
        let future = ["2027-01-01T17:00:00Z", "2027-01-02T17:00:00Z", "2027-01-03T17:00:00Z"]
        XCTAssertEqual(schedule.nextThree(after: slot.addingTimeInterval(-1)).first, slot)
        XCTAssertEqual(schedule.nextThree(after: slot).map(iso.string), future)
        XCTAssertEqual(schedule.nextThree(after: slot.addingTimeInterval(-3600), claimedThrough: slot).map(iso.string), future)
        XCTAssertEqual(schedule.nextThree(after: slot.addingTimeInterval(1), claimedThrough: slot.addingTimeInterval(-86400)).map(iso.string), future)
        XCTAssertTrue(schedule.nextThree(after: slot, claimedThrough: Date(timeIntervalSince1970: .nan)).isEmpty)
    }

    func testWeeklySpringGapAndFallFold() throws {
        let spring = try XCTUnwrap(NativeSchedule(weekdays: ["Sun"], at: "02:30", zone: "Europe/Berlin"))
        let before = try XCTUnwrap(iso.date(from: "2026-03-28T15:00:00Z"))
        XCTAssertEqual(spring.nextThree(after: before).map(iso.string),
                       ["2026-04-05T00:30:00Z", "2026-04-12T00:30:00Z", "2026-04-19T00:30:00Z"])
        let first = try XCTUnwrap(iso.date(from: "2026-10-25T00:30:00Z"))
        XCTAssertEqual(spring.nextThree(after: first.addingTimeInterval(-60)).first, first)
        XCTAssertEqual(spring.nextThree(after: first.addingTimeInterval(60)).first, iso.date(from: "2026-11-01T01:30:00Z"))
    }
}
