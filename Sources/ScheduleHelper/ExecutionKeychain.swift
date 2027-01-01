import CryptoKit
import Foundation

// Helper-only rehearsal. No app dependency, IPC, key import, upsert or recovery.
// A future authorized host must store the binding independently of the ledger.
protocol ExecutionKeyItems {
    func insertNew(_ data: Data, slot: UUID) throws
    func fetch(_ slot: UUID) throws -> Data
}

/// One fixed, helper-owned record, separate from the key item and the ledger.
/// No production implementation exists. An adapter must provide all of this:
/// every change is atomic and durable before it returns, serialized across
/// processes, and never removed or replaced. A thrown error from a change means
/// its effect is unknown.
protocol ExecutionKeyEnrollmentStore {
    /// Add a pending record only if none exists in any state. Return false only
    /// when a record already exists and this call changed nothing.
    func reserve(_ candidate: HelperExecutionKeys.Binding) throws -> Bool
    /// Move the pending record to published only if it holds this exact binding.
    /// Otherwise throw and change nothing, including for a published record.
    func publish(_ reservation: HelperExecutionKeys.Binding) throws
    /// Read only. Denied, unreadable or malformed state must throw. Report
    /// `missing` only when absence is certain.
    func fetch() throws -> HelperExecutionKeys.Enrollment
}

struct HelperExecutionKeys {
    struct Binding: Codable, Equatable {
        let slot: UUID
        fileprivate let fingerprint: Data
    }

    /// Pending exposes only the slot, for reconciliation with the owner. The
    /// full binding stays with the enrolling call until it is published.
    enum Enrollment: Equatable {
        case missing
        case pending(UUID)
        case published(Binding)
    }

    enum Failure: Error, Equatable {
        case unavailable
        case invalidBinding
        case notEnrolled
        case pending(UUID)
        case alreadyReserved
        // Do not retry provisioning automatically. Reconcile the specific
        // slot with the owner, even when a write returned an ambiguous error.
        case unconfirmed(UUID)
    }

    let items: any ExecutionKeyItems

    private func fingerprint(_ bytes: Data, slot: UUID) -> Data {
        var hash = SHA256()
        hash.update(data: Data(slot.uuidString.utf8))
        hash.update(data: bytes)
        return Data(hash.finalize())
    }

    /// Only for an explicit new enrollment. No caller-specified slot or secret.
    /// Confirm readback before returning the binding. Never delete on error.
    func provision() throws -> Binding {
        try provision(reserving: { _ in })
    }

    /// An error from `reserve` propagates unchanged, before any key write.
    fileprivate func provision(reserving reserve: (Binding) throws -> Void) throws -> Binding {
        let slot = UUID()
        let key = SymmetricKey(size: .bits256)
        var bytes = key.withUnsafeBytes { Data($0) }
        defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
        let binding = Binding(slot: slot, fingerprint: fingerprint(bytes, slot: slot))
        try reserve(binding)
        do {
            try items.insertNew(bytes, slot: slot)
            guard try read(binding) == key else { throw Failure.unavailable }
            return binding
        } catch {
            throw Failure.unconfirmed(slot)
        }
    }

    /// The binding must come from trusted service state, never a file header,
    /// client request or environment. It is not an execution permit.
    func read(_ binding: Binding) throws -> SymmetricKey {
        guard binding.fingerprint.count == 32 else { throw Failure.invalidBinding }
        var bytes = try items.fetch(binding.slot)
        defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
        guard bytes.count == 32, fingerprint(bytes, slot: binding.slot) == binding.fingerprint else {
            throw Failure.invalidBinding
        }
        return SymmetricKey(data: bytes)
    }
}

/// Resolves the key only through the enrollment record. Callers never supply
/// or receive a slot or fingerprint to read with. Not wired to any entry point.
struct EnrolledExecutionKeys {
    let keys: HelperExecutionKeys
    let store: any ExecutionKeyEnrollmentStore

    /// Only for one explicit initial enrollment: reserve, add the key, confirm
    /// its exact readback, then publish. Never retries, replaces or deletes.
    /// `unconfirmed` is not a rollback: publication may have committed with its
    /// reply lost. Only a later `read()` can show a fully published exact state.
    func enroll() throws {
        let binding = try keys.provision(reserving: { candidate in
            let reserved: Bool
            do {
                reserved = try store.reserve(candidate)
            } catch {
                throw HelperExecutionKeys.Failure.unconfirmed(candidate.slot)
            }
            guard reserved else { throw HelperExecutionKeys.Failure.alreadyReserved }
        })
        do {
            try store.publish(binding)
        } catch {
            throw HelperExecutionKeys.Failure.unconfirmed(binding.slot)
        }
    }

    /// Never writes. Success means the published binding matches the stored
    /// key. It is not an execution permit or proof against rollback.
    func read() throws -> SymmetricKey {
        switch try store.fetch() {
        case .missing: throw HelperExecutionKeys.Failure.notEnrolled
        case .pending(let slot): throw HelperExecutionKeys.Failure.pending(slot)
        case .published(let binding): return try keys.read(binding)
        }
    }
}
