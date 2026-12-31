// Test-only. Compile with ExecutionKeychain.swift and a private entry point
// targeting a new disposable file Keychain. Never link into either product.
import CryptoKit
import Foundation
import Security

enum ExecutionKeyProbe {
    // Test receipt only. The host must preserve it independently between
    // processes. Neither a production trust anchor nor an execution grant.
    struct Receipt: Codable {
        let binding: HelperExecutionKeys.Binding
        let sealed: Data
    }

    private static let marker = Data("Synthetic execution fixture only".utf8)

    static func create(in keychain: SecKeychain) throws -> Receipt {
        let provider = HelperExecutionKeys(items: ExecutionFileKeychain(keychain: keychain))
        let binding = try provider.provision()
        let key = try provider.read(binding)
        guard let sealed = try AES.GCM.seal(marker, using: key).combined else {
            throw HelperExecutionKeys.Failure.unavailable
        }
        return Receipt(binding: binding, sealed: sealed)
    }

    static func verify(_ receipt: Receipt, in keychain: SecKeychain) throws {
        let provider = HelperExecutionKeys(items: ExecutionFileKeychain(keychain: keychain))
        let key = try provider.read(receipt.binding)
        let box = try AES.GCM.SealedBox(combined: receipt.sealed)
        guard try AES.GCM.open(box, using: key) == marker else {
            throw HelperExecutionKeys.Failure.invalidBinding
        }
    }
}

/// File Keychain adapter for disposable process trials only. The dedicated
/// process must disable interaction at startup and leave it disabled. Refuse
/// to run inside a normal interactive app; do not flip process-wide policy here.
struct ExecutionFileKeychain: ExecutionKeyItems {
    let keychain: SecKeychain

    private func query(_ slot: UUID) throws -> [CFString: Any] {
        var interactive = DarwinBoolean(true)
        var status: SecKeychainStatus = 0
        guard SecKeychainGetUserInteractionAllowed(&interactive) == errSecSuccess,
              !interactive.boolValue,
              SecKeychainGetStatus(keychain, &status) == errSecSuccess,
              status & UInt32(kSecUnlockStateStatus) != 0 else {
            throw HelperExecutionKeys.Failure.unavailable
        }
        return [kSecClass: kSecClassGenericPassword,
                kSecAttrService: "com.jaredchu.FreehandWorkspace.ScheduleHelper.execution-fixture.v1",
                kSecAttrAccount: slot.uuidString, kSecAttrSynchronizable: false]
    }

    func insertNew(_ data: Data, slot: UUID) throws {
        guard data.count == 32 else { throw HelperExecutionKeys.Failure.unavailable }
        var add = try query(slot)
        add[kSecUseKeychain] = keychain
        add[kSecAttrLabel] = "Freehand disposable execution fixture"
        add[kSecValueData] = data
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else {
            throw HelperExecutionKeys.Failure.unavailable
        }
    }

    func fetch(_ slot: UUID) throws -> Data {
        var request = try query(slot)
        request[kSecMatchSearchList] = [keychain]
        request[kSecMatchLimit] = kSecMatchLimitOne
        request[kSecReturnData] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { throw HelperExecutionKeys.Failure.unavailable }
        return data
    }
}
