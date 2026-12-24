import Foundation
import Security

// Private concern: generic password items, through the Security framework.
// The data protection Keychain needs an entitlement the app does not have, so this uses the login Keychain. Its access list
// names the signing identity of the app that wrote an item: after a rebuild with an ad-hoc signature, macOS asks once more
// before it hands the item over. Errors carry the system's message, never the data.

extension KeychainCredentialStore {
    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func readItem(_ account: String) throws -> Data? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialStoreError(status: status) }
        guard let data = result as? Data else { throw CredentialStoreError.failed(String(localized: "The Keychain returned no data")) }
        return data
    }

    /// Attributes only: macOS asks nothing for those
    func hasItem(_ account: String) throws -> Bool {
        var request = query(account)
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw CredentialStoreError(status: status) }
        return true
    }

    func writeItem(_ data: Data, _ account: String) throws {
        let update = [kSecValueData as String: data] as CFDictionary
        var status = SecItemUpdate(query(account) as CFDictionary, update)
        if status == errSecItemNotFound {
            var item = query(account)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            item[kSecAttrLabel as String] = "NSpace connection"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CredentialStoreError(status: status) }
    }

    func deleteItem(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialStoreError(status: status) }
    }
}

extension CredentialStoreError {
    public init(status: OSStatus) {
        switch status {
        case errSecAuthFailed, errSecUserCanceled: self = .denied
        case errSecInteractionNotAllowed, errSecInteractionRequired, errSecInDarkWake: self = .locked
        default: self = .failed(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")
        }
    }
}
