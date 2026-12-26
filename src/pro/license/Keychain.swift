import Foundation
import Security

struct KeychainReadFailure: LocalizedError, Equatable {
    let status: OSStatus

    var errorDescription: String? {
        SecCopyErrorMessageString(status, nil) as String? ?? SystemKeychain.describe(status)
    }
}

protocol Keychain {
    func read(account: String) throws(KeychainReadFailure) -> String?
    @discardableResult func insertValue(_ value: String, account: String) -> OSStatus
    @discardableResult func setValue(_ value: String, account: String) -> OSStatus
    @discardableResult func remove(account: String) -> OSStatus
}

struct SystemKeychain: Keychain {
    let service: String

    private func fields(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    func read(account: String) throws(KeychainReadFailure) -> String? {
        var query = fields(account)
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        do {
            return try Self.decode(item as? Data, status: status)
        } catch {
            Logger.error { "keychain read account=\(account) failed: \(Self.describe(error.status))" }
            throw error
        }
    }

    static func decode(_ data: Data?, status: OSStatus) throws(KeychainReadFailure) -> String? {
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainReadFailure(status: status) }
        guard let data, let value = String(data: data, encoding: .utf8) else { throw KeychainReadFailure(status: errSecDecode) }
        return value
    }

    // SecItemUpdate can overwrite a same-service item owned by a different code signature.
    // The read must succeed first. Deleting before writing also loses data if the login Keychain locks.
    @discardableResult
    func setValue(_ value: String, account: String) -> OSStatus {
        let query = fields(account)
        do {
            if try read(account: account) != nil {
                let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: Data(value.utf8)] as CFDictionary)
                if status != errSecItemNotFound { return status }
            }
        } catch {
            return error.status
        }
        return insertValue(value, account: account)
    }

    @discardableResult
    func insertValue(_ value: String, account: String) -> OSStatus {
        var query = fields(account)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        query[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(query as CFDictionary, nil)
    }

    @discardableResult
    func remove(account: String) -> OSStatus {
        let status = SecItemDelete(fields(account) as CFDictionary)
        return status == errSecItemNotFound ? errSecSuccess : status
    }

    static func describe(_ status: OSStatus) -> String {
        let msg = SecCopyErrorMessageString(status, nil) as String? ?? "unknown"
        return "OSStatus=\(status) (\(msg))"
    }

    #if DEBUG
    // On the file-based Keychain, omitting kSecMatchLimitAll deletes only the first matching item.
    @discardableResult
    func removeAll() -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            Logger.error { "keychain wipe service=\(service) failed: \(Self.describe(status))" }
        }
        return status
    }
    #endif
}
