// Test-only. Compile with ExecutionKeychain.swift and a private entry point,
// signed with the helper's access group. Never link into either product.
import Foundation
import LocalAuthentication
import Security

/// Data Protection Keychain adapter for disposable signed process trials only.
/// Keys and the binding are separate items under a per-trial namespace. Nothing
/// here retries, deletes or enumerates; the harness cleans up its exact items.
/// Not a production store or evidence of lock, logout or power-loss behavior.
struct TrialExecutionKeychain: ExecutionKeyItems, ExecutionKeyEnrollmentStore {
    // Diagnostic only. Callers must treat every case as unusable.
    private enum Fault: Error {
        case invalidGroup
        case malformed
        case status(OSStatus)
    }

    // Same coded fields as Binding, whose fingerprint is private to the core.
    private struct Shape: Decodable {
        let slot: UUID
        let fingerprint: Data
    }

    private static let groupSuffix = ".com.jaredchu.FreehandWorkspace.ScheduleHelper"
    private static let bindingAccount = "binding-v1"
    // Record version, then state.
    private static let pending = Data([1, 0])
    private static let published = Data([1, 1])

    private let group: String
    private let keyService: String
    private let bindingService: String

    /// The signed harness supplies the group from trusted staging.
    init(group: String, trialID: UUID) throws {
        let bytes = Array(group.utf8)
        guard bytes.count == 10 + Self.groupSuffix.utf8.count,
              bytes.prefix(10).allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
              bytes.dropFirst(10).elementsEqual(Self.groupSuffix.utf8) else {
            throw Fault.invalidGroup
        }
        let service = "FreehandWorkspace.ScheduleHelper.EnrollmentAdapterTrial.v1.\(trialID.uuidString)"
        self.group = group
        keyService = service + ".key"
        bindingService = service + ".binding"
    }

    // MARK: Keys

    func insertNew(_ data: Data, slot: UUID) throws {
        guard data.count == 32 else { throw Fault.malformed }
        var add = query(keyService, slot.uuidString)
        add[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        add[kSecValueData] = data
        try check(SecItemAdd(add as CFDictionary, nil))
    }

    func fetch(_ slot: UUID) throws -> Data {
        var request = query(keyService, slot.uuidString)
        request[kSecMatchLimit] = kSecMatchLimitOne
        request[kSecReturnData] = true
        var value: CFTypeRef?
        try check(SecItemCopyMatching(request as CFDictionary, &value))
        guard let data = value as? Data, data.count == 32 else { throw Fault.malformed }
        return data
    }

    // MARK: Binding

    func reserve(_ candidate: HelperExecutionKeys.Binding) throws -> Bool {
        let payload = try Self.encode(candidate)
        var add = query(bindingService, Self.bindingAccount)
        add[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        add[kSecAttrGeneric] = Self.pending + payload
        add[kSecValueData] = payload
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem { return false }
        try check(status)
        return true
    }

    /// The update query itself requires the full pending attribute, so another
    /// candidate or an already published record does not match and is unchanged.
    func publish(_ reservation: HelperExecutionKeys.Binding) throws {
        let payload = try Self.encode(reservation)
        var match = query(bindingService, Self.bindingAccount)
        match[kSecAttrGeneric] = Self.pending + payload
        let change: [CFString: Any] = [kSecAttrGeneric: Self.published + payload]
        try check(SecItemUpdate(match as CFDictionary, change as CFDictionary))
    }

    func fetch() throws -> HelperExecutionKeys.Enrollment {
        var request = query(bindingService, Self.bindingAccount)
        request[kSecMatchLimit] = kSecMatchLimitOne
        request[kSecReturnAttributes] = true
        request[kSecReturnData] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return .missing }
        try check(status)
        guard let item = value as? [String: Any],
              let payload = item[kSecValueData as String] as? Data,
              let marker = item[kSecAttrGeneric as String] as? Data else {
            throw Fault.malformed
        }
        let binding = try Self.decode(payload)
        if marker == Self.pending + payload { return .pending(binding.slot) }
        if marker == Self.published + payload { return .published(binding) }
        throw Fault.malformed
    }

    // MARK: Helpers

    /// Exact location, with a fresh context that fails instead of prompting.
    private func query(_ service: String, _ account: String) -> [CFString: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [kSecClass: kSecClassGenericPassword,
                kSecUseDataProtectionKeychain: true,
                kSecUseAuthenticationContext: context,
                kSecAttrSynchronizable: false,
                kSecAttrAccessGroup: group,
                kSecAttrService: service,
                kSecAttrAccount: account]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw Fault.status(status) }
    }

    private static func canonical(_ binding: HelperExecutionKeys.Binding) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(binding)
    }

    /// Refuse to write or match anything the reader would reject.
    private static func encode(_ binding: HelperExecutionKeys.Binding) throws -> Data {
        let payload = try canonical(binding)
        guard try decode(payload) == binding else { throw Fault.malformed }
        return payload
    }

    /// Accept only the exact canonical bytes of a structurally valid binding.
    private static func decode(_ payload: Data) throws -> HelperExecutionKeys.Binding {
        let decoder = JSONDecoder()
        guard let shape = try? decoder.decode(Shape.self, from: payload),
              shape.fingerprint.count == 32,
              let binding = try? decoder.decode(HelperExecutionKeys.Binding.self, from: payload),
              shape.slot == binding.slot,
              try canonical(binding) == payload else {
            throw Fault.malformed
        }
        return binding
    }
}
