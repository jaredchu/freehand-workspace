// Standalone rehearsal only. Compile with an alternate private @main and
// a dedicated empty directory, never the app or helper entry point.
import Foundation

struct NativeServiceProbe {
    private struct Keys: ExecutionFixtureKeys {
        let slot = UUID()
        private let key = ExecutionFixtureKey()
        func read(slot: UUID) throws -> ExecutionFixtureKey {
            guard slot == self.slot else { throw NativeRunLedger.Failure.missing }
            return key
        }
    }

    /// The private host provides a fresh directory and fixed event sink. Neither
    /// the observer nor this process accepts schedules, commands, keys or IDs.
    static func run(in root: URL, event: (String) -> Void) async throws {
        let dir = root.appendingPathComponent("workspace-execution-fixture")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let keys = Keys()
        let draft = NativeDraft(id: UUID(), revision: 1, plan: NativePlan(
            name: "Sample", project: "/fiction", time: "00:00", zone: "Etc/UTC",
            model: "fixture", prompt: "Never dispatched"))
        guard let approval = RehearsalApproval(reviewed: draft, current: draft) else {
            throw NativeRunLedger.Failure.invalid
        }
        let execution = NativeExecution(path: dir.path, slot: keys.slot, keys: keys) {
            $0 == approval.id ? approval : nil
        }
        let due = Date(timeIntervalSince1970: 1_735_689_600), before = due.addingTimeInterval(-60)
        try execution.initialize()
        try execution.prepare(draft, at: before)
        _ = try execution.approve(reviewed: draft, at: before, expires: due.addingTimeInterval(1))
        let host = try NativeServiceCoordinator(execution: execution, id: draft.id)
        try await host.enable(at: before)
        guard let run = try await host.wake(at: due) else { throw NativeRunLedger.Failure.missing }
        // Never abandon settlement just because the observer has gone away.
        let first = try? await host.observe(at: due)
        if first?.observedRunning == true { event("observed running") }
        let result = try await run.wait()
        let last = try await host.observe(at: due.addingTimeInterval(4))
        guard first?.observedRunning == true, result.outcome == .succeeded,
              last.phase == .closed, !last.observedRunning, last.history.paused,
              last.history.expires == nil, last.history.attempts == [result] else {
            throw NativeServiceCoordinator.Failure.unverified
        }
        event("verified success; permit cleared; paused")
    }
}
