import XCTest
@testable import FreehandWorkspace

/// This process driver is only compiled for tests. Neither Workspace mode can start it.
final class ScheduleControlTests: XCTestCase {
    private struct Result: Decodable {
        let outcome: String
        let commands: [String]
        let loaded: Bool?
        let disabled: Bool?
    }

    private func exchange(_ job: String, scenario: String = "normal") throws -> Result {
        let python = "/opt/homebrew/opt/python@3.14/bin/python3.14"
        guard FileManager.default.isExecutableFile(atPath: python) else {
            throw XCTSkip("The offline controls fixture needs Homebrew Python 3.14")
        }
        var demo = ScheduleDemo(project: nil)
        demo.selection = job
        demo.beginReview(for: job)
        let pending = try XCTUnwrap(demo.review)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let driver = root.appendingPathComponent("Scheduler/tests/control_fixture.py")
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-ISB", driver.path]
        process.environment = ["TMPDIR": NSTemporaryDirectory(), "HOME": "/nonexistent"]
        process.standardInput = input
        process.standardOutput = output
        let done = expectation(description: "Offline engine returned")
        process.terminationHandler = { _ in done.fulfill() }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        func send(_ review: ScheduleDemo.Review) throws {
            let data = try JSONEncoder().encode(["job": review.jobID, "action": review.action.rawValue.lowercased(),
                                                 "id": review.id.uuidString, "scenario": scenario])
            try input.fileHandleForWriting.write(contentsOf: data + Data([10]))
        }
        try send(pending)
        let reader = output.fileHandleForReading
        var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&fd, 1, 10_000) > 0, try reader.read(upToCount: 1) == Data("R".utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if scenario == "cancel" { demo.cancelReview() }
        if let accepted = demo.takeReview(pending.id) { try send(accepted) }
        XCTAssertNil(demo.takeReview(pending.id))
        try input.fileHandleForWriting.close()
        wait(for: [done], timeout: 10)
        guard !process.isRunning else { throw CocoaError(.fileReadUnknown) }
        XCTAssertEqual(process.terminationStatus, 0)
        return try JSONDecoder().decode(Result.self, from: reader.readDataToEndOfFile())
    }

    func testSwiftReviewToPythonToggleAndReadback() throws {
        let paused = try exchange("catalog")
        XCTAssertEqual(paused.commands, ["disable", "bootout"])
        XCTAssertEqual(paused.outcome, "verified")
        XCTAssertEqual(paused.disabled, true)
        XCTAssertEqual(paused.loaded, false)
        let resumed = try exchange("snapshot")
        XCTAssertEqual(resumed.commands, ["enable", "bootstrap"])
        XCTAssertEqual(resumed.outcome, "verified")
        XCTAssertEqual(resumed.disabled, false)
        XCTAssertEqual(resumed.loaded, true)
    }

    func testCancelAndNewlyBusyDoNotMutate() throws {
        let cancelled = try exchange("catalog", scenario: "cancel")
        XCTAssertEqual(cancelled.outcome, "cancelled")
        XCTAssertTrue(cancelled.commands.isEmpty)
        let busy = try exchange("catalog", scenario: "busy")
        XCTAssertEqual(busy.outcome, "refused")
        XCTAssertTrue(busy.commands.isEmpty)
    }

    func testFailedLoadIsPartialAndNotRetried() throws {
        let partial = try exchange("snapshot", scenario: "partial")
        XCTAssertEqual(partial.commands, ["enable", "bootstrap"])
        XCTAssertEqual(partial.outcome, "partial")
        XCTAssertEqual(partial.disabled, false)
        XCTAssertEqual(partial.loaded, false)
    }
}
