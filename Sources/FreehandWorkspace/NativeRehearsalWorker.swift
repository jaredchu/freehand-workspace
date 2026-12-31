import CryptoKit
import Foundation

/// A fixture, never an execution grant. The worker cannot recover a command or prompt from it.
struct RehearsalApproval: Codable, Equatable {
    let id: UUID
    let revision: Int
    let rule: NativeRunLedger.CalendarRule
    let timeout: Int
    private let fingerprint: Data

    var valid: Bool { revision > 0 && rule.schedule != nil && (1...43200).contains(timeout) && fingerprint.count == 32 }

    /// Bind the entire effective input, including UTF-8 spelling, without persisting any payload here.
    init?(reviewed: NativeDraft, current: NativeDraft) {
        guard reviewed.id == current.id, reviewed.revision == current.revision, current.revision > 0,
              current.plan.problem == nil, reviewed.plan.problem == nil, let limit = Int(current.plan.timeout),
              let digest = Self.digest(current.plan), digest == Self.digest(reviewed.plan) else { return nil }
        id = current.id
        revision = current.revision
        rule = .init(weekdays: current.plan.weekdays, time: current.plan.time, zone: current.plan.zone)
        timeout = limit
        fingerprint = digest
    }

    private static func digest(_ plan: NativePlan) -> Data? {
        // JSONEncoder sorts keys, not sets. Encode weekdays separately in a stable order.
        struct Input: Encodable { let fields: NativePlan; let days: [String] }
        var fields = plan.effective
        fields.weekdays = []
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(Input(fields: fields, days: plan.weekdays.sorted())) else { return nil }
        return Data(SHA256.hash(data: bytes))
    }
}

/// Single-flight, offline lifecycle exercise. There is deliberately no CLI, service or draft-store
/// entry point. Timers belong to this actor, not a view. A new instance never adopts an old PID.
actor NativeRehearsalWorker {
    typealias Ledger = NativeRunLedger
    enum Failure: Error { case busy, uncertain, clockBehind, notRunning }
    private struct Running {
        let process: Process
        let claim: Ledger.Claim
        let approval: RehearsalApproval
        let sampled: Date
        let start: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        var stopping: Ledger.Stop?
        var timer: Task<Void, Never>?

        // Advance the injected fixture clock by elapsed time, never by a wall-clock adjustment.
        var observed: Date {
            let elapsed = start.duration(to: .now).components
            return sampled.addingTimeInterval(Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
        }
    }
    private var ledger: Ledger
    private var active: Running?
    private var uncertain = false

    init(ledger: Ledger) { self.ledger = ledger }

    func history(_ id: UUID) throws -> [Ledger.Attempt] {
        guard !uncertain else { throw Failure.uncertain }
        return try ledger.history(id)
    }

    /// A point observation of our own non-forking child, never a PID lookup.
    func observedRunning(_ claim: Ledger.Claim) -> Bool {
        guard !uncertain, let run = active, run.claim == claim else { return false }
        return run.process.isRunning
    }

    /// Dispatch only the newly returned claim, never a claim read from history.
    /// Reject an already-cancelled submission. After handoff the service owns publication,
    /// not the caller's Swift task. Cancellation of work is a distinct explicit command.
    nonisolated func start(_ approval: RehearsalApproval, permit: Ledger.Permit, at sample: Date) async throws -> Ledger.Claim? {
        try Task.checkCancellation()
        return try await Task.detached { try await self.accept(approval, permit: permit, at: sample) }.value
    }

    private func accept(_ approval: RehearsalApproval, permit: Ledger.Permit, at sample: Date) throws -> Ledger.Claim? {
        guard !uncertain else { throw Failure.uncertain }
        guard active == nil else { throw Failure.busy }
        guard try !ledger.clockBehind(approval.id, at: sample) else { throw Failure.clockBehind }
        let claim: Ledger.Claim
        do {
            guard let next = try ledger.tick(approval.id, at: sample, approval: approval, permit: permit) else { return nil }
            claim = next
        } catch let error as Ledger.Failure { throw error }
        catch { uncertain = true; throw Failure.uncertain }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["3"]
        child.environment = [:]
        child.currentDirectoryURL = URL(fileURLWithPath: "/")
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [self] _ in Task { await exited(claim) } }
        let start = ContinuousClock.now
        let deadline = start.advanced(by: .seconds(approval.timeout))
        do { try child.run() }
        catch {
            child.terminationHandler = nil
            do { try ledger.finish(claim, outcome: .failed, at: sample, approval: approval) }
            catch { uncertain = true; throw Failure.uncertain }
            throw error
        }
        var run = Running(process: child, claim: claim, approval: approval, sampled: sample, start: start, deadline: deadline)
        do { try ledger.started(claim, approval: approval, at: run.observed) }
        catch {
            uncertain = true
            if child.isRunning { child.terminate() }
            throw Failure.uncertain
        }
        run.timer = Task { [self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            try? stop(claim, reason: .timeout)
        }
        active = run
        return claim
    }

    nonisolated func cancel(_ claim: Ledger.Claim) async throws {
        try await Task.detached { try await self.cancelAccepted(claim) }.value
    }

    private func cancelAccepted(_ claim: Ledger.Claim) throws {
        guard let run = active, run.claim == claim else { throw Failure.notRunning }
        try stop(claim, reason: ContinuousClock.now >= run.deadline ? .timeout : .cancel)
    }

    private func stop(_ claim: Ledger.Claim, reason: Ledger.Stop) throws {
        guard !uncertain, var run = active, run.claim == claim, run.stopping == nil,
              run.process.isRunning else { throw Failure.notRunning }
        do { try ledger.requestStop(claim, approval: run.approval, reason: reason, at: run.observed) }
        catch {
            uncertain = true
            if run.process.isRunning { run.process.terminate() }
            throw Failure.uncertain
        }
        run.stopping = reason
        active = run
        if run.process.isRunning { run.process.terminate() }
    }

    private func exited(_ claim: Ledger.Claim) {
        guard let run = active, run.claim == claim else { return }
        run.timer?.cancel()
        active = nil
        guard !uncertain else { return }
        let outcome = Self.result(reason: run.process.terminationReason, status: run.process.terminationStatus,
                                  requested: run.stopping)
        do { try ledger.finish(claim, outcome: outcome, at: run.observed, approval: run.approval) }
        catch { uncertain = true }
    }

    /// A request is not evidence of termination. Preserve a natural exit that beat the signal.
    static func result(reason: Process.TerminationReason, status: Int32, requested: Ledger.Stop?) -> Ledger.Outcome {
        if reason == .exit { return status == 0 ? .succeeded : .failed }
        guard status == SIGTERM, let requested else { return .failed }
        return requested == .timeout ? .timedOut : .cancelled
    }
}
