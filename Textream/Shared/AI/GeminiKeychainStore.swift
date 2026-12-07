//
//  GeminiKeychainStore.swift
//  Dante for Creators
//
//  Device-only Apple Keychain credential store for Gemini BYOK API keys and
//  Hosted Backend Proxy bearer tokens, plus deterministic secret redaction.
//  Zero secrets are ever written to UserDefaults, CloudKit, LAN sync, or logs.
//

import Foundation
import os
#if canImport(Security)
import Security
#endif

// MARK: - Secret Accounts & Protocol

nonisolated enum GeminiSecretAccount: String, CaseIterable, Equatable, Hashable, Sendable {
    case byokAPIKey = "byok-api-key"
    case hostedProxyToken = "hosted-proxy-token"

    nonisolated var label: String {
        switch self {
        case .byokAPIKey:       return "Google AI Studio API Key"
        case .hostedProxyToken: return "Hosted Backend Proxy Token"
        }
    }
}

nonisolated protocol GeminiCredentialStoring: Sendable {
    func save(_ secret: String, for account: GeminiSecretAccount) throws
    func load(for account: GeminiSecretAccount) throws -> String?
    func delete(for account: GeminiSecretAccount) throws
    func hasSecret(for account: GeminiSecretAccount) -> Bool
    func deleteAll() throws
}

// MARK: - Secret Validation & Redaction

nonisolated enum GeminiSecretRedactor {
    static let maxSecretBytes = 4_096

    /// Validates and trims a credential string before storing it in Keychain.
    nonisolated static func validatedSecret(_ raw: String, account: GeminiSecretAccount) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GeminiAPIError.invalidConfiguration("\(account.label) cannot be empty.")
        }
        guard trimmed.utf8.count <= maxSecretBytes else {
            throw GeminiAPIError.invalidConfiguration("\(account.label) exceeds the maximum allowed length.")
        }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v < 0x21 || v >= 0x7F {
                throw GeminiAPIError.invalidConfiguration("\(account.label) contains unsupported whitespace or control characters.")
            }
        }
        return trimmed
    }

    /// Returns a masked preview like `AIza••••7x9Q` for display in Settings without exposing the key.
    nonisolated static func maskedPreview(for secret: String) -> String {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 10 else {
            return String(repeating: "•", count: max(4, trimmed.count))
        }
        let prefix = String(trimmed.prefix(4))
        let suffix = String(trimmed.suffix(4))
        return "\(prefix)••••••••\(suffix)"
    }

    /// Strips any exact secret values plus common Google API key (`AIza...`) and Bearer tokens
    /// from error descriptions and diagnostics before they reach UI or logs.
    nonisolated static func redact(_ text: String, knownSecrets: [String] = []) -> String {
        var result = text
        for secret in knownSecrets {
            let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 6 {
                result = result.replacingOccurrences(of: trimmed, with: "[REDACTED]")
            }
        }
        // Redact Google API key patterns (`AIza...`)
        result = replaceRegex(in: result, pattern: "AIza[0-9A-Za-z_\\-]{16,}", replacement: "[REDACTED_API_KEY]")
        // Redact Bearer tokens
        result = replaceRegex(in: result, pattern: "(?i)Bearer\\s+[A-Za-z0-9._~+/\\-=]{8,}", replacement: "Bearer [REDACTED_TOKEN]")
        // Redact query-string `?key=...` or `&key=...`
        result = replaceRegex(in: result, pattern: "([?&]key=)[^&\\s\"']+", replacement: "$1[REDACTED]")
        return result
    }

    private nonisolated static func replaceRegex(in input: String, pattern: String, replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return input
        }
        let nsRange = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: nsRange, withTemplate: replacement)
    }
}

// MARK: - Apple Keychain Store (Device-Only)

nonisolated final class GeminiKeychainStore: GeminiCredentialStoring, Sendable {
    static let shared = GeminiKeychainStore()
    static let defaultServiceName = "com.playbookinteractivemediallc.app.gemini-api"

    private let serviceName: String

    nonisolated init(serviceName: String = GeminiKeychainStore.defaultServiceName) {
        self.serviceName = serviceName
    }

    nonisolated func save(_ secret: String, for account: GeminiSecretAccount) throws {
        let validated = try GeminiSecretRedactor.validatedSecret(secret, account: account)
        guard let data = validated.data(using: .utf8) else {
            throw GeminiAPIError.keychainFailure("Could not encode credential bytes.")
        }
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account.rawValue,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw GeminiAPIError.keychainFailure("Keychain save failed (OSStatus \(addStatus)).")
            }
            return
        }
        throw GeminiAPIError.keychainFailure("Keychain update failed (OSStatus \(updateStatus)).")
        #else
        throw GeminiAPIError.keychainFailure("Apple Keychain is unavailable on this platform.")
        #endif
    }

    nonisolated func load(for account: GeminiSecretAccount) throws -> String? {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account.rawValue,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw GeminiAPIError.keychainFailure("Keychain read failed (OSStatus \(status)).")
        }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw GeminiAPIError.keychainFailure("Stored Keychain credential could not be decoded.")
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
        #else
        return nil
        #endif
    }

    nonisolated func delete(for account: GeminiSecretAccount) throws {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account.rawValue,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GeminiAPIError.keychainFailure("Keychain delete failed (OSStatus \(status)).")
        }
        #endif
    }

    nonisolated func hasSecret(for account: GeminiSecretAccount) -> Bool {
        (try? load(for: account)) != nil
    }

    nonisolated func deleteAll() throws {
        for account in GeminiSecretAccount.allCases {
            try delete(for: account)
        }
    }
}

// MARK: - In-Memory Store (Deterministic Unit Testing)

nonisolated final class InMemoryGeminiCredentialStore: GeminiCredentialStoring, Sendable {
    private let storage: OSAllocatedUnfairLock<[GeminiSecretAccount: String]>

    nonisolated init(initial: [GeminiSecretAccount: String] = [:]) {
        self.storage = OSAllocatedUnfairLock(initialState: initial)
    }

    nonisolated func save(_ secret: String, for account: GeminiSecretAccount) throws {
        let validated = try GeminiSecretRedactor.validatedSecret(secret, account: account)
        storage.withLock { $0[account] = validated }
    }

    nonisolated func load(for account: GeminiSecretAccount) throws -> String? {
        storage.withLock { $0[account] }
    }

    nonisolated func delete(for account: GeminiSecretAccount) throws {
        storage.withLock { _ = $0.removeValue(forKey: account) }
    }

    nonisolated func hasSecret(for account: GeminiSecretAccount) -> Bool {
        storage.withLock { $0[account] != nil }
    }

    nonisolated func deleteAll() throws {
        storage.withLock { $0.removeAll() }
    }
}
