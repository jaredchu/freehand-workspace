import Foundation
#if canImport(FreehandWorkspace)
@testable import FreehandWorkspace
#endif

/// Test target only. One Python fixture for prepare → confirm → read-only checks.
actor OfflineTimerSession: ScheduleDemo.Session {
    static let python = "/opt/homebrew/opt/python@3.14/bin/python3.14"
    private struct Response: Decodable {
        let id: UUID
        let outcome: String
        let commands: [String]
        let loaded: Bool?
        let disabled: Bool?

        var state: ScheduleDemo.TimerState? {
            guard let loaded, let disabled else { return nil }
            return loaded ? (disabled ? .stillLoaded : .active) : (disabled ? .paused : .notLoaded)
        }
    }

    let id: UUID
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let request: [String: String]
    private var consumed = false
    private var disconnected = false
    private(set) var commands: [String] = []
    private let fault: String?

    init(_ review: ScheduleDemo.Review, fault: String? = nil) {
        id = review.id
        request = ["job": review.jobID, "action": review.action.rawValue.lowercased(), "id": review.id.uuidString]
        self.fault = fault
    }

    func prepare() throws -> OfflineTimerSession {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        process.executableURL = URL(fileURLWithPath: Self.python)
        process.arguments = ["-ISB", root.appendingPathComponent("Scheduler/tests/control_fixture.py").path]
        process.environment = ["TMPDIR": NSTemporaryDirectory(), "HOME": "/nonexistent"]
        process.standardInput = input
        process.standardOutput = output
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try process.run()
        guard try exchange(request).outcome == "ready" else { throw CocoaError(.fileReadCorruptFile) }
        return self
    }

    deinit { try? input.fileHandleForWriting.close() } // EOF cancels an unconfirmed review.

    private func exchange(_ message: [String: Any]) throws -> Response {
        guard !disconnected else { throw CocoaError(.fileReadUnknown) }
        // Never take a late reply from a timed-out exchange as a fresh observation.
        disconnected = true
        let data = try JSONSerialization.data(withJSONObject: message)
        try input.fileHandleForWriting.write(contentsOf: data + Data([10]))
        let reader = output.fileHandleForReading
        var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        // The test child flushes one short JSON line per request.
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 2048)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while bytes.last != 10 {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let ms = Int32(remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000)
            guard bytes.count < buffer.count, ms > 0, poll(&fd, 1, ms) > 0 else {
                throw CocoaError(.fileReadUnknown)
            }
            // A Foundation read of the entire bound can wait for EOF on an open pipe.
            let count = Darwin.read(fd.fd, &buffer, 2048 - bytes.count)
            guard count > 0 else { throw CocoaError(.fileReadUnknown) }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        let response = try JSONDecoder().decode(Response.self, from: bytes)
        guard response.id == id else { throw CocoaError(.fileReadCorruptFile) }
        disconnected = false
        commands = response.commands
        return response
    }

    func apply(_ scenario: ScheduleDemo.Scenario) -> ScheduleDemo.Reply {
        guard !consumed else { return .refused }
        consumed = true
        let mode: String
        switch scenario {
        case .normal: mode = "normal"
        case .partial: mode = "partial"
        case .lost: mode = "lost"
        }
        guard let reply = try? exchange(["confirm": request, "scenario": fault ?? mode]) else {
            return .unverified
        }
        if reply.outcome == "refused" { return .refused }
        guard let state = reply.state else { return .unverified }
        switch reply.outcome {
        case "verified": return .verified(state)
        case "partial": return .partial(state)
        default: return .unverified
        }
    }

    func read() -> ScheduleDemo.TimerState? {
        guard consumed, let reply = try? exchange(["read": id.uuidString]), reply.outcome == "current" else { return nil }
        return reply.state
    }
}
