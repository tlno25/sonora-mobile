import Foundation
import Security

struct ServerCredentials: Codable, CustomStringConvertible {
    let server: String
    let username: String
    let password: String
    var provider: String? = nil
    var description: String { "ServerCredentials([redacted])" }
}

/// Stores the optional single account in the app's own Keychain access group.
/// No iCloud synchronization or custom access group is required.
enum ServerCredentialStore {
    private static func query(slot: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.github.tlno25.sonora-mobile.subsonic",
         kSecAttrAccount as String: slot,
         kSecAttrSynchronizable as String: false]
    }

    private struct StorageError: Error {
        let status: OSStatus
    }

    static func read(slot: String = "account") throws -> ServerCredentials? {
        var request = query(slot: slot)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw StorageError(status: status) }
        return try JSONDecoder().decode(ServerCredentials.self, from: data)
    }

    static func hasSaved(slot: String = "account") throws -> Bool {
        var request = query(slot: slot)
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(request as CFDictionary, nil)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw StorageError(status: status) }
        return true
    }

    static func save(_ credentials: ServerCredentials, slot: String = "account") throws {
        let query = query(slot: slot)
        let data = try JSONEncoder().encode(credentials)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecItemNotFound {
            let inserted = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
            guard inserted == errSecSuccess else { throw StorageError(status: inserted) }
        } else if updated != errSecSuccess {
            throw StorageError(status: updated)
        }
    }

    static func forget(slot: String = "account") throws {
        let status = SecItemDelete(query(slot: slot) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StorageError(status: status) }
    }
}
