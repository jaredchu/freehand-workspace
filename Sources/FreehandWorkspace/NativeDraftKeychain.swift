import CryptoKit
import Foundation
import Security

/// One random account per new library, not per path or per app version. No upsert or reset.
protocol NativeDraftKeys: Sendable {
    func insert(_ key: SymmetricKey, account: String) throws
    func read(account: String) throws -> SymmetricKey
}

enum NativeDraftAccess: Error {
    case passphraseRequired, keyUnavailable

    static let keyMessage = "Cannot verify the library key. Check macOS Keychain access for Freehand Workspace, then reopen. Do not replace the library or its key."
}

/// Use the local macOS file-based Keychain and its default app ACL. Ad-hoc builds don't
/// have a provisioned Data Protection access group. Never invoke the security CLI.
struct NativeDraftKeychain: NativeDraftKeys {
    private func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "com.jaredchu.FreehandWorkspace.native-drafts.v2",
         kSecAttrAccount: account,
         kSecAttrSynchronizable: false]
    }

    func insert(_ key: SymmetricKey, account: String) throws {
        var attributes = query(account)
        attributes[kSecAttrLabel] = "Freehand Workspace · Schedule drafts"
        attributes[kSecValueData] = key.withUnsafeBytes { Data($0) }
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
            throw NativeDraftAccess.keyUnavailable
        }
    }

    func read(account: String) throws -> SymmetricKey {
        var attributes = query(account)
        attributes[kSecReturnData] = true
        attributes[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess,
              let bytes = result as? Data, bytes.count == 32 else { throw NativeDraftAccess.keyUnavailable }
        return SymmetricKey(data: bytes)
    }
}
