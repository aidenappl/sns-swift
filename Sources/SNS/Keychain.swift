import Foundation
import Security

/// The Keychain as a SecureStore: generic passwords under one service,
/// readable after the first unlock (so a background launch and the
/// notification service extension can read them), never synced to iCloud
/// (an install id belongs to one device).
///
/// With an access group (`$(AppIdentifierPrefix)com.example.shared`, listed
/// in the app's and the extension's Keychain Sharing entitlement) the
/// extension reads the same install id and token. Keychain items outlive
/// the app's deletion, which is what lets the install id survive a
/// reinstall.
public struct KeychainStore: SecureStore {
    private let service: String
    private let accessGroup: String?

    public init(service: String = "cloud.appleby.sns", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private func query(_ key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: false,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        #if os(macOS)
        // The data-protection keychain, as on iOS, rather than the legacy
        // file keychain and its prompts.
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }

    /// The item, nil when there is none, or `SecureStoreUnavailable` when
    /// the Keychain can't say (`errSecInteractionNotAllowed` before first
    /// unlock, or any other failure): never nil for "couldn't read".
    public func string(for key: String) throws -> String? {
        var query = query(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { throw SecureStoreUnavailable(status: status) }
            return String(data: data, encoding: .utf8)
        case errSecItemNotFound:
            return nil
        default:
            throw SecureStoreUnavailable(status: status)
        }
    }

    public func set(_ value: String?, for key: String) throws {
        let base = query(key)
        guard let value else {
            let status = SecItemDelete(base as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw SecureStoreUnavailable(status: status)
            }
            return
        }
        let update: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(base as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add.merge(update) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw SecureStoreUnavailable(status: status)
        }
    }
}
