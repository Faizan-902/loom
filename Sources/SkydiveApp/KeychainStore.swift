import Foundation
import Security

/// Source from which the Gemini API key is currently resolved.
enum KeySource: String, Sendable, Equatable {
    case keychain
    case environment
    case missing
}

/// Errors thrown by `KeychainStore`. Error descriptions never include secret key material.
enum KeychainError: Error, Sendable, Equatable, LocalizedError {
    case emptyKey
    case invalidEncoding
    case osStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .emptyKey:
            return "API key cannot be empty."
        case .invalidEncoding:
            return "API key could not be UTF-8 encoded."
        case .osStatus(let status):
            let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            return "Keychain error: \(message) (\(status))"
        }
    }
}

/// Stores and retrieves the Gemini API key in the macOS Keychain with `GEMINI_API_KEY` env fallback.
///
/// Never logs API key values.
final class KeychainStore: Sendable {
    static let defaultService = "local.faizankhan.skydive"
    static let defaultAccount = "gemini-api-key"
    static let environmentVariableName = "GEMINI_API_KEY"

    let service: String
    let account: String

    init(service: String = defaultService, account: String = defaultAccount) {
        self.service = service
        self.account = account
    }

    /// Saves the API key into the Keychain, updating in place if an entry already exists.
    func save(apiKey: String) throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KeychainError.emptyKey
        }
        guard let data = trimmed.data(using: .utf8) else {
            throw KeychainError.invalidEncoding
        }

        let query = baseQuery()
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            DebugLog.shared.info("Updated API key in Keychain.", category: "keychain")
            return
        }
        guard updateStatus == errSecItemNotFound else {
            DebugLog.shared.error("Keychain update failed with OSStatus \(updateStatus).", category: "keychain")
            throw KeychainError.osStatus(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            DebugLog.shared.error("Keychain add failed with OSStatus \(addStatus).", category: "keychain")
            throw KeychainError.osStatus(addStatus)
        }
        DebugLog.shared.info("Saved API key to Keychain.", category: "keychain")
    }

    /// Loads the API key, checking Keychain first and falling back to `GEMINI_API_KEY`.
    func load() -> String? {
        loadFromKeychain() ?? loadFromEnvironment()
    }

    /// Reports where `load()` currently resolves the API key from.
    func loadSource() -> KeySource {
        if loadFromKeychain() != nil {
            return .keychain
        }
        if loadFromEnvironment() != nil {
            return .environment
        }
        return .missing
    }

    /// Removes the stored API key from the Keychain. Succeeds if no entry exists.
    func delete() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            DebugLog.shared.error("Keychain delete failed with OSStatus \(status).", category: "keychain")
            throw KeychainError.osStatus(status)
        }
        if status == errSecSuccess {
            DebugLog.shared.info("Deleted API key from Keychain.", category: "keychain")
        }
    }

    private func loadFromKeychain() -> String? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            DebugLog.shared.warning("Keychain lookup failed with OSStatus \(status).", category: "keychain")
            return nil
        }
        guard let data = item as? Data,
              let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return nil
        }
        return key
    }

    private func loadFromEnvironment() -> String? {
        guard let raw = ProcessInfo.processInfo.environment[Self.environmentVariableName] else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
