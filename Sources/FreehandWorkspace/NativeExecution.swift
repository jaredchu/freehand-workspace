import CryptoKit
import Foundation

/// An independent rehearsal key, never imported from the draft library. A future
/// service needs its own provisioned key provider. No production implementation.
struct ExecutionFixtureKey: Sendable {
    let material = SymmetricKey(size: .bits256)
}

protocol ExecutionFixtureKeys: Sendable {
    // Read only. The service configuration supplies the slot, never a request or file.
    func read(slot: UUID) throws -> ExecutionFixtureKey
}

/// Synthetic service-side lifecycle. No CLI/UI endpoint. The caller simulates
/// a trusted reviewer, current revision and clock; it is not a security principal.
/// Reopen the encrypted state on every request, including after a worker restart.
struct NativeExecution {
    private typealias Ledger = NativeRunLedger
    let path: String
    let slot: UUID
    let keys: any ExecutionFixtureKeys
    // Trusted fixture-side revision oracle, never supplied by the requesting operation.
    // Only fingerprints cross this boundary, not prompts, executable paths or keys.
    let current: @Sendable (UUID) throws -> RehearsalApproval?

    /// Not a bearer grant: every operation also checks the current ledger.
    struct Receipt {
        fileprivate let approval: RehearsalApproval
        fileprivate let permit: NativeRunLedger.Permit
    }

    private func open(create: Bool = false) throws -> Ledger {
        try Ledger.execution(path: path, slot: slot, keys: keys, create: create, current: current)
    }

    /// Explicit bootstrap only. Empty, paused by default; no implicit repair.
    func initialize() throws { _ = try open(create: true) }

    // Registration pins a fixture revision. It is neither grant nor activation.
    func prepare(_ draft: NativeDraft, at now: Date) throws {
        guard let approval = RehearsalApproval(reviewed: draft, current: draft) else { throw Ledger.Failure.invalid }
        var ledger = try open()
        try ledger.register(approval, at: now)
    }

    func approve(reviewed: NativeDraft, at now: Date, expires: Date) throws -> Receipt {
        guard let approval = RehearsalApproval(reviewed: reviewed, current: reviewed) else { throw Ledger.Failure.invalid }
        var ledger = try open()
        return Receipt(approval: approval, permit: try ledger.issue(approval, at: now, expires: expires))
    }

    // Recover the exact stamp after reopening, not an instruction to enable or retry.
    // An expired stamp can still be inspected and revoked.
    func receipt(_ id: UUID) throws -> Receipt? {
        try open().admission(id).map { Receipt(approval: $0.0, permit: $0.1) }
    }

    private func checked(_ receipt: Receipt) throws -> Ledger {
        guard try current(receipt.approval.id) == receipt.approval else {
            throw Ledger.Failure.unauthorized
        }
        let ledger = try open()
        guard let (approved, permit) = try ledger.admission(receipt.approval.id),
              approved == receipt.approval, permit == receipt.permit else { throw Ledger.Failure.unauthorized }
        return ledger
    }

    func enable(_ receipt: Receipt, at now: Date) throws {
        var ledger = try checked(receipt)
        let id = receipt.approval.id
        guard try ledger.monitor(id, at: now).paused, try !ledger.clockBehind(id, at: now) else {
            throw Ledger.Failure.invalid
        }
        try ledger.setPaused(false, id: id, at: now)
    }

    // Revocation does not need the draft: a change or deletion must not prevent it.
    func revoke(_ receipt: Receipt, at now: Date) throws {
        var ledger = try open()
        try ledger.revoke(receipt.permit, id: receipt.approval.id, at: now)
    }

    func monitor(_ id: UUID, at now: Date) throws -> NativeRunSnapshot {
        try open().monitor(id, at: now)
    }

    /// Only the fixed sleep fixture; never pass the plan or draft key to a process.
    func wake(_ receipt: Receipt, at now: Date) async throws -> NativeServiceRehearsal.Accepted? {
        try await NativeServiceRehearsal.wake(ledger: checked(receipt),
                                               approval: receipt.approval, permit: receipt.permit, at: now)
    }
}
