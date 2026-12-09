import Foundation
import Security

/// Stores the app's secrets in the iOS Keychain — encrypted, OS-managed
/// storage. Everything else (destinations, server node ids, relay URLs,
/// forwards) is non-sensitive and lives in plain JSON via `JSONStore`, or in
/// UserDefaults via @AppStorage.
///
/// Accessibility is `…AfterFirstUnlockThisDeviceOnly`: readable after the first
/// unlock following a boot (so it survives backgrounding), never synced to
/// iCloud, and never restored onto another device.
enum SecretStore {
    /// The account every secret is stored under: there is one of each.
    static let defaultAccount = "default"

    /// The named client auth keys — the whole list as one JSON blob of
    /// {id, name, secret} records (see `AuthKeyStore`). The derived public
    /// halves are not stored: each is re-derived via the FFI on load. The
    /// client authenticates to every destination with the one it picks.
    static let authKeyService = "com.example.flextunnel.authKey"
    /// The client's bearer token for custom relays (custom relays only).
    static let relayTokenService = "com.example.flextunnel.relayAuthToken"

    /// Persist `secret` under `service`/`account`, replacing any existing
    /// value. Empty strings are treated as a clear so we never store a blank
    /// secret. Returns the Keychain status, so callers that must not silently
    /// lose a secret can report a failed write.
    @discardableResult
    static func save(
        _ secret: String, service: String, account: String = defaultAccount
    ) -> OSStatus {
        guard !secret.isEmpty, let data = secret.data(using: .utf8) else {
            let status = clear(service: service, account: account)
            // Nothing stored is the intended end state of a clear.
            return status == errSecItemNotFound ? errSecSuccess : status
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            return SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
        }
        return status
    }

    /// Why a secret could not be read. Neither says nothing is stored.
    enum ReadError: Error, Equatable {
        /// The Keychain did not hand the item over, with its status: the
        /// device still locked since it booted, say. Says nothing of what is
        /// stored.
        case keychain(OSStatus)
        /// An item is stored, and it is not text.
        case notText
    }

    /// Read back the secret stored under `service`/`account`: nil when none
    /// is set, which only the Keychain's "item not found" says.
    static func read(
        service: String, account: String = defaultAccount
    ) -> Result<String?, ReadError> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let secret = String(data: data, encoding: .utf8)
            else { return .failure(.notText) }
            return .success(secret)
        case errSecItemNotFound:
            return .success(nil)
        default:
            return .failure(.keychain(status))
        }
    }

    /// The secret stored under `service`/`account`, or nil when none is set
    /// or it could not be read: for a secret that is simply entered again.
    static func load(service: String, account: String = defaultAccount) -> String? {
        try? read(service: service, account: account).get()
    }

    /// Remove the secret stored under `service`/`account`.
    @discardableResult
    static func clear(service: String, account: String = defaultAccount) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        return SecItemDelete(query as CFDictionary)
    }
}
