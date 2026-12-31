import Foundation

/// One trusted fixture host, one vault and one immutable permit. All local
/// control and wake calls go through this actor. Not a public IPC interface.
/// Other writers can still cause a storage conflict; never retry on error.
actor NativeServiceCoordinator {
    typealias Row = NativeRunSnapshot.Row
    enum Failure: Error { case busy, blocked, closed, staleRun, unverified }
    enum Phase: Equatable { case ready, admitting, active, blocked, closed }

    struct Observation {
        let phase: Phase
        let history: NativeRunSnapshot
        // Positive evidence only. A negative sample does not establish exit.
        let observedRunning: Bool
    }

    /// Local handle. Neither the claim owner nor a permit leaves the service.
    struct Run {
        fileprivate let token: UUID
        fileprivate let completion: Task<Row, Error>
        func wait() async throws -> Row { try await completion.value }
    }

    private let execution: NativeExecution
    private let id: UUID
    private let receipt: NativeExecution.Receipt
    private var phase: Phase = .ready
    private var owned: (token: UUID, wake: NativeServiceRehearsal.Accepted)?

    /// Recover only an existing permit. No key creation, approval, enable or replay.
    init(execution: NativeExecution, id: UUID) throws {
        guard let receipt = try execution.receipt(id) else { throw Failure.closed }
        self.execution = execution
        self.id = id
        self.receipt = receipt
        let ledger = try Self.reopen(execution)
        if try ledger.history(id).last?.open == true { phase = .blocked }
    }

    private func requireReady() throws {
        switch phase {
        case .ready: return
        case .blocked: throw Failure.blocked
        case .closed: throw Failure.closed
        case .admitting, .active: throw Failure.busy
        }
    }

    // Do not infer a cleared permit from a failed read. A confirmed idle
    // expiry is terminal; all other control/admission errors require review.
    private func refused(_ error: Error) {
        phase = .blocked
        guard case NativeRunLedger.Failure.unauthorized = error,
              let ledger = try? Self.reopen(execution) else { return }
        do {
            guard try ledger.admission(id) == nil, try ledger.history(id).last?.open != true else { return }
            phase = .closed
            owned = nil
        } catch { return }
    }

    func enable(at now: Date) throws {
        try requireReady()
        do { try execution.enable(receipt, at: now) }
        catch { refused(error); throw error }
    }

    /// A busy response is NOT an accepted revocation. Stop the exact run,
    /// wait for its result, then revoke if that permit is still present.
    /// Revoking a matching idle permit does not need the original draft.
    func revoke(at now: Date) throws {
        if phase != .blocked { try requireReady() }
        do {
            try execution.revoke(receipt, at: now)
            phase = .closed
            owned = nil
        }
        catch { refused(error); throw error }
    }

    /// A busy sample is refused, not queued or passed to the ledger. In
    /// particular a second wake cannot latch expiry over a worker's writes.
    func wake(at now: Date) async throws -> Run? {
        try Task.checkCancellation()
        try requireReady()
        phase = .admitting
        do {
            guard let wake = try await execution.wake(receipt, at: now) else {
                phase = .ready
                return nil
            }
            let token = UUID()
            owned = (token, wake)
            phase = .active
            // Settlement belongs to the host, not a waiting observer. The
            // enclosing process must stay alive through this task's completion.
            let completion = Task.detached { [self] in
                let result = await wake.result
                return try await settle(token, result)
            }
            return Run(token: token, completion: completion)
        } catch {
            refused(error)
            throw error
        }
    }

    func cancel(_ run: Run) async throws {
        guard let owned, owned.token == run.token else { throw Failure.staleRun }
        try await owned.wake.cancel()
    }

    func observe(at now: Date) async throws -> Observation {
        let sampled = owned
        let running = await sampled?.wake.observedRunning() == true
        let book = try Self.reopen(execution)
        let history = try book.monitor(id, at: now)
        var confirmed = false
        if running, let sampled, sampled.token == owned?.token,
           let latest = try book.history(id).last, latest.claim == sampled.wake.claim,
           latest.started != nil, latest.open {
            confirmed = true
        }
        return Observation(phase: phase, history: history, observedRunning: confirmed)
    }

    private static func reopen(_ execution: NativeExecution) throws -> NativeRunLedger {
        try NativeRunLedger.execution(path: execution.path, slot: execution.slot, keys: execution.keys,
                                      create: false, current: execution.current)
    }

    private func settle(_ token: UUID, _ result: Result<NativeRunLedger.Attempt, Error>) throws -> Row {
        guard let active = owned, active.token == token else { throw Failure.staleRun }
        phase = .blocked
        // A lapsed polling budget is not an exit. Retain the exact worker for
        // observation and explicit cancellation until independently resolved.
        let attempt = try result.get()
        owned = nil
        guard attempt.claim == active.wake.claim, let end = attempt.finished,
              let expires = attempt.permit?.expires, attempt.outcome != nil,
              try Self.reopen(execution).history(id).last == attempt else { throw Failure.unverified }
        // Expiry governs admission, not the lifetime of already accepted work.
        // Only write the pause after the worker's terminal event is durable.
        if end >= expires {
            try execution.revoke(receipt, at: end)
            phase = .closed
        } else {
            phase = .ready
        }
        return Row(attempt)
    }
}
