import Foundation

/// One bounded wake in a synthetic helper process. Not a launchd entry point.
/// No library, Keychain, provider, PID or executable arguments cross this boundary.
struct NativeServiceRehearsal {
    typealias Ledger = NativeRunLedger
    enum Failure: Error { case unresolved }

    // A test can shorten the local polling budget without changing the child
    // timeout or injecting a clock/command into the execution ledger.
    @TaskLocal static var pollingBudget: Duration = .seconds(10)

    struct Accepted {
        let claim: Ledger.Claim
        fileprivate let worker: NativeRehearsalWorker
        fileprivate let completion: Task<Ledger.Attempt, Error>

        var result: Result<Ledger.Attempt, Error> { get async { await completion.result } }
        func observedRunning() async -> Bool { await worker.observedRunning(claim) }
        func cancel() async throws { try await worker.cancel(claim) }
        func wait() async throws -> Ledger.Attempt { try await completion.value }
    }

    /// The enclosing helper must await completion even if its observer disconnects.
    /// A nil receipt is a skipped sample. An error never licenses a retry.
    static func wake(ledger: Ledger, approval: RehearsalApproval, permit: Ledger.Permit,
                     at sample: Date) async throws -> Accepted? {
        let worker = NativeRehearsalWorker(ledger: ledger)
        guard let claim = try await worker.start(approval, permit: permit, at: sample) else { return nil }
        let budget = min(pollingBudget, .seconds(10))
        let completion = Task.detached {
            // The only child is sleep 3. Bound the wait, not the inferred lifetime of a process.
            let deadline = ContinuousClock.now.advanced(by: budget)
            while ContinuousClock.now < deadline {
                guard let attempt = try await worker.history(claim.scheduleID).last,
                      attempt.claim == claim else { throw Failure.unresolved }
                if attempt.outcome != nil { return attempt }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure.unresolved
        }
        return Accepted(claim: claim, worker: worker, completion: completion)
    }
}
