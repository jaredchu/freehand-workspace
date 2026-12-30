import XCTest
@testable import FreehandCore

final class ScheduleSnapshotTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1778576400)
    private let job = """
        {"id":"mirror","kind":"script","timezone":"Etc/UTC","weekdays":[0,1],"at":"09:00",
         "graceMinutes":10,"configuration":"matched","loaded":false,"disabled":true,
         "nominal":1778576400,"nextNominal":1779094800,"history":"unknown","futureField":true}
        """

    private func data(_ rows: String, schema: Int = 1) -> Data {
        Data("{\"schema\":\(schema),\"observed\":1778576400,\"jobs\":[\(rows)]}".utf8)
    }

    private func read(_ row: String) throws -> ScheduleSnapshot.Job {
        let snapshot = try ScheduleSnapshot.read(data(row), now: now)
        return try XCTUnwrap(snapshot.jobs.first)
    }

    func testDriftAndTimerStateAreIndependent() throws {
        let drift = job.replacingOccurrences(of: "matched", with: "drift")
        let paused = try read(drift)
        XCTAssertEqual(paused.configuration, .drift)
        XCTAssertEqual(paused.timer, .paused)
        XCTAssertNil(paused.nominalResult)
        XCTAssertEqual(try read(drift.replacingOccurrences(of: "false", with: "null")).timer, .unknown)
        XCTAssertEqual(try read(job.replacingOccurrences(of: "false", with: "true")).timer, .conflicting)
    }

    func testNoEvidenceOfAlivenessOrMissedRunFromLedgerAlone() throws {
        let running = job.replacingOccurrences(of: "\"unknown\"", with: """
            "recorded","latest":{"slot":1778490000,"started":1778490001,"status":"running"}
            """)
        let row = try read(running)
        XCTAssertEqual(row.latest?.status, .uncertain)
        XCTAssertNil(row.nominalResult)
        let ended = running.replacingOccurrences(of: "\"running\"", with: "\"interrupted\",\"finished\":1778490010")
        XCTAssertEqual(try read(ended).latest?.status, .interrupted)
        XCTAssertNil(try read(ended).nominalResult)
        XCTAssertThrowsError(try read(ended.replacingOccurrences(of: "matched", with: "drift")))
        XCTAssertThrowsError(try read(ended.replacingOccurrences(of: "interrupted", with: "running")))
    }

    func testOnlyCurrentAttemptSuppliesNominalResult() throws {
        let row = job.replacingOccurrences(of: "\"unknown\"", with: """
            "recorded","latest":{"slot":1778576400,"started":1778576400,"finished":1778576400,"status":"failed"}
            """)
        XCTAssertEqual(try read(row).nominalResult, .failed)
        XCTAssertThrowsError(try read(row.replacingOccurrences(of: "failed", with: "unrecognized")))
        XCTAssertThrowsError(try read(row.replacingOccurrences(of: "script", with: "local-timer")))
    }

    func testNoFalseEmptyOrStaleSnapshot() throws {
        XCTAssertTrue(try ScheduleSnapshot.read(data(""), now: now).jobs.isEmpty)
        for (bytes, failure): (Data?, ScheduleSnapshot.Failure) in [
            (nil, .unavailable), (Data(), .unavailable), (data("", schema: 2), .incompatible),
            (Data("{}".utf8), .invalid), (data(job + "," + job), .invalid),
            (Data(repeating: 32, count: 131073), .invalid)
        ] {
            XCTAssertThrowsError(try ScheduleSnapshot.read(bytes, now: now)) {
                XCTAssertEqual($0 as? ScheduleSnapshot.Failure, failure)
            }
        }
        for age in [-1.0, 61.0] {
            XCTAssertThrowsError(try ScheduleSnapshot.read(data(job), now: now.addingTimeInterval(age))) {
                XCTAssertEqual($0 as? ScheduleSnapshot.Failure, .stale)
            }
        }
    }

    func testInvalidIdentifiersOrCadenceFailClosed() {
        for (field, bad) in [("mirror", "../x"), ("Etc/UTC", "Unknown/Zone"), ("09:00", "25:10"),
                             ("[0,1]", "[1,1]"), ("[0,1]", "[]"), ("[0,1]", "[7]")] {
            XCTAssertThrowsError(try read(job.replacingOccurrences(of: field, with: bad)))
        }
    }
}
