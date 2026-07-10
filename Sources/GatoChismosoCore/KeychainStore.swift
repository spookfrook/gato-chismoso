import Foundation
import Security

public enum KeychainStore {
    private static let service = "com.spookfrook.gatochismoso.transcription"
    private static let fallbackLock = NSLock()
    private static let fallbackURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Gato Chismoso", isDirectory: true)
        .appendingPathComponent("credentials.plist")

    public static func value(for account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return String(data: data, encoding: .utf8)
        }
        return fallbackValue(for: account)
    }

    public static func set(_ value: String, for account: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            delete(account: account)
            return
        }

        let data = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var create = query
            create[kSecValueData as String] = data
            create[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let createStatus = SecItemAdd(create as CFDictionary, nil)
            if createStatus == errSecMissingEntitlement {
                try setFallback(trimmed, for: account)
                return
            }
            guard createStatus == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(createStatus))
            }
        } else if status == errSecMissingEntitlement {
            try setFallback(trimmed, for: account)
            return
        } else if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        deleteFallback(account: account)
    }

    public static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
        SecItemDelete(query as CFDictionary)
        deleteFallback(account: account)
    }

    private static func fallbackValue(for account: String) -> String? {
        fallbackLock.lock()
        defer { fallbackLock.unlock() }
        return readFallback()[account]
    }

    private static func setFallback(_ value: String, for account: String) throws {
        fallbackLock.lock()
        defer { fallbackLock.unlock() }
        var values = readFallback()
        values[account] = value
        try writeFallback(values)
    }

    private static func deleteFallback(account: String) {
        fallbackLock.lock()
        defer { fallbackLock.unlock() }
        var values = readFallback()
        guard values.removeValue(forKey: account) != nil else { return }
        try? writeFallback(values)
    }

    private static func readFallback() -> [String: String] {
        guard let data = try? Data(contentsOf: fallbackURL),
              let values = try? PropertyListDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return values
    }

    private static func writeFallback(_ values: [String: String]) throws {
        let directory = fallbackURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        if values.isEmpty {
            try? FileManager.default.removeItem(at: fallbackURL)
            return
        }

        let data = try PropertyListEncoder().encode(values)
        try data.write(to: fallbackURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallbackURL.path)
    }
}
