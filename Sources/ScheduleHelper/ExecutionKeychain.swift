import CryptoKit
import Foundation

// Helper-only rehearsal. No app dependency, IPC, key import, upsert or recovery.
// A future authorized host must store the binding independently of the ledger.
protocol ExecutionKeyItems {
    func insertNew(_ data: Data, slot: UUID) throws
    func fetch(_ slot: UUID) throws -> Data
}

struct HelperExecutionKeys {
    struct Binding: Codable, Equatable {
        let slot: UUID
        fileprivate let fingerprint: Data
    }

    enum Failure: Error, Equatable {
        case unavailable
        case invalidBinding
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
        let slot = UUID()
        let key = SymmetricKey(size: .bits256)
        var bytes = key.withUnsafeBytes { Data($0) }
        defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
        let binding = Binding(slot: slot, fingerprint: fingerprint(bytes, slot: slot))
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
