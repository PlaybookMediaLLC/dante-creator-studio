//
//  DanteCloudKeychainStore.swift
//  Dante for Creators
//
//  Device-only Apple Keychain session store for Dante Cloud Better Auth tokens,
//  plus deterministic session validation and secret redaction (`INV-17`).
//  Zero session tokens are ever written to UserDefaults, CloudKit, LAN sync, or logs.
//  Clearing a session NEVER deletes local Scripts stored on disk.
//
//  Strictly Foundation-only, `nonisolated`, `Sendable`, zero `@unchecked Sendable`
//  (ADR-003, ADR-014).
//

import Foundation
import os
#if canImport(Security)
import Security
#endif

// MARK: - Keychain Errors

nonisolated enum DanteCloudKeychainError: Error, LocalizedError, Equatable, Sendable {
    case invalidSession(String)
    case encodingFailed(String)
    case decodingFailed(String)
    case keychainFailure(String)

    nonisolated var errorDescription: String? {
        switch self {
        case .invalidSession(let message),
             .encodingFailed(let message),
             .decodingFailed(let message),
             .keychainFailure(let message):
            return message
        }
    }
}

// MARK: - Session Model & Redaction

/// Authenticated Dante Cloud session stored exclusively in device-only Apple Keychain.
/// Redacts `accessToken` and `refreshToken` in `CustomStringConvertible` and
/// `CustomDebugStringConvertible` so session secrets can never leak into logs (`INV-17`).
nonisolated struct DanteCloudAuthSession: Codable, Equatable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    nonisolated static let maxTokenBytes = 8_192

    let accessToken: String
    let refreshToken: String?
    let userEmail: String?
    let orgID: String?
    let expiresAt: Date?
    let refreshTokenExpiresAt: Date?

    nonisolated init(
        accessToken: String,
        refreshToken: String? = nil,
        userEmail: String? = nil,
        orgID: String? = nil,
        expiresAt: Date? = nil,
        refreshTokenExpiresAt: Date? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.userEmail = userEmail
        self.orgID = orgID
        self.expiresAt = expiresAt
        self.refreshTokenExpiresAt = refreshTokenExpiresAt
    }

    nonisolated init(envelope: BetterAuthSessionEnvelope, now: Date = Date()) {
        self.accessToken = envelope.accessToken
        self.refreshToken = envelope.refreshToken
        self.userEmail = envelope.user?.email
        self.orgID = envelope.orgID
        if let expiresIn = envelope.expiresIn, expiresIn > 0 {
            self.expiresAt = now.addingTimeInterval(TimeInterval(expiresIn))
        } else {
            self.expiresAt = nil
        }
        if let refreshExpiresIn = envelope.refreshTokenExpiresIn, refreshExpiresIn > 0 {
            self.refreshTokenExpiresAt = now.addingTimeInterval(TimeInterval(refreshExpiresIn))
        } else {
            self.refreshTokenExpiresAt = nil
        }
    }

    nonisolated func isExpired(at now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return now >= expiresAt
    }

    /// Returns `true` when the short-lived access JWT has expired or will expire within `leeway` seconds.
    nonisolated func isAccessTokenExpiringSoon(now: Date = Date(), leeway: TimeInterval = 60) -> Bool {
        guard let expiresAt else { return false }
        let clampedLeeway = max(0, leeway)
        return now.addingTimeInterval(clampedLeeway) >= expiresAt
    }

    /// Returns `true` when a non-empty refresh (opaque session) token is available and unexpired.
    nonisolated func canRefresh(now: Date = Date()) -> Bool {
        guard let refreshToken,
              !refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return refreshTokenExpiresAt.map { now < $0 } ?? true
    }

    /// Validates and normalizes the session before persisting to Keychain or memory.
    nonisolated func validated() throws -> DanteCloudAuthSession {
        let trimmedAccess = try Self.validatedToken(accessToken, label: "Access token")
        let normalizedRefresh: String?
        if let refreshToken {
            let trimmedRefresh = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedRefresh.isEmpty {
                normalizedRefresh = nil
            } else {
                normalizedRefresh = try Self.validatedToken(trimmedRefresh, label: "Refresh token")
            }
        } else {
            normalizedRefresh = nil
        }

        let normalizedEmail = userEmail?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmptyOrNil
        let normalizedOrgID = orgID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmptyOrNil

        return DanteCloudAuthSession(
            accessToken: trimmedAccess,
            refreshToken: normalizedRefresh,
            userEmail: normalizedEmail,
            orgID: normalizedOrgID,
            expiresAt: expiresAt,
            refreshTokenExpiresAt: normalizedRefresh == nil ? nil : refreshTokenExpiresAt
        )
    }

    private nonisolated static func validatedToken(_ raw: String, label: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DanteCloudKeychainError.invalidSession("\(label) cannot be empty.")
        }
        guard trimmed.utf8.count <= maxTokenBytes else {
            throw DanteCloudKeychainError.invalidSession("\(label) exceeds the maximum allowed length.")
        }
        for scalar in trimmed.unicodeScalars {
            let value = scalar.value
            if value < 0x21 || value >= 0x7F {
                throw DanteCloudKeychainError.invalidSession("\(label) contains unsupported whitespace or control characters.")
            }
        }
        return trimmed
    }

    nonisolated var description: String {
        let refreshDisplay = refreshToken == nil ? "nil" : "<redacted>"
        let emailDisplay = userEmail ?? "nil"
        let orgDisplay = orgID ?? "nil"
        let expiryDisplay = expiresAt.map { Self.formatISO8601($0) } ?? "nil"
        let refreshExpiryDisplay = refreshTokenExpiresAt.map { Self.formatISO8601($0) } ?? "nil"
        return "DanteCloudAuthSession(accessToken=<redacted>, refreshToken=\(refreshDisplay), userEmail=\(emailDisplay), orgID=\(orgDisplay), expiresAt=\(expiryDisplay), refreshTokenExpiresAt=\(refreshExpiryDisplay))"
    }

    nonisolated var debugDescription: String {
        description
    }

    private nonisolated static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

private extension String {
    nonisolated var nonEmptyOrNil: String? {
        isEmpty ? nil : self
    }
}

// MARK: - Test-Isolation Protocol

nonisolated protocol DanteCloudTokenStoring: Sendable {
    func saveSession(_ session: DanteCloudAuthSession) throws
    func loadSession() throws -> DanteCloudAuthSession?
    func clearSession() throws
    func hasStoredSession() -> Bool
}

// MARK: - Apple Keychain Store (Device-Only, Non-Syncing)

nonisolated final class DanteCloudKeychainStore: DanteCloudTokenStoring, Sendable {
    static let shared = DanteCloudKeychainStore()
    static let defaultServiceName = "com.playbookinteractivemediallc.app.dante-cloud"
    static let defaultAccountName = "better-auth-session"

    private let serviceName: String
    private let accountName: String
    private let lock = NSLock()

    nonisolated init(
        serviceName: String = DanteCloudKeychainStore.defaultServiceName,
        accountName: String = DanteCloudKeychainStore.defaultAccountName
    ) {
        self.serviceName = serviceName
        self.accountName = accountName
    }

    nonisolated static func encodeSession(_ session: DanteCloudAuthSession) throws -> Data {
        let validated = try session.validated()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            return try encoder.encode(validated)
        } catch {
            throw DanteCloudKeychainError.encodingFailed("Could not encode Dante Cloud session.")
        }
    }

    nonisolated static func decodeSession(from data: Data) throws -> DanteCloudAuthSession {
        guard !data.isEmpty else {
            throw DanteCloudKeychainError.decodingFailed("Stored Dante Cloud session payload is empty.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded: DanteCloudAuthSession
        do {
            decoded = try decoder.decode(DanteCloudAuthSession.self, from: data)
        } catch {
            throw DanteCloudKeychainError.decodingFailed("Stored Dante Cloud session could not be decoded.")
        }
        return try decoded.validated()
    }

    #if canImport(Security)
    private nonisolated func baseQuery(useDataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: accountName,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        #if os(macOS)
        if useDataProtection {
            query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue as Any
        }
        #endif
        return query
    }

    private nonisolated func saveData(_ data: Data, useDataProtection: Bool) -> OSStatus {
        let query = baseQuery(useDataProtection: useDataProtection)
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return errSecSuccess
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return errSecSuccess
            }
            if addStatus == errSecDuplicateItem {
                return SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
            }
            return addStatus
        }
        return updateStatus
    }

    private nonisolated func copyData(useDataProtection: Bool) -> (OSStatus, AnyObject?) {
        var query = baseQuery(useDataProtection: useDataProtection)
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }
    #endif

    nonisolated func saveSession(_ session: DanteCloudAuthSession) throws {
        let data = try Self.encodeSession(session)
        try lock.withLock {
            #if canImport(Security)
            #if os(macOS)
            var status = saveData(data, useDataProtection: true)
            if status == errSecMissingEntitlement {
                status = saveData(data, useDataProtection: false)
            }
            #else
            let status = saveData(data, useDataProtection: false)
            #endif
            guard status == errSecSuccess else {
                throw DanteCloudKeychainError.keychainFailure("Keychain save failed (OSStatus \(status)).")
            }
            #else
            throw DanteCloudKeychainError.keychainFailure("Apple Keychain is unavailable on this platform.")
            #endif
        }
    }

    nonisolated func loadSession() throws -> DanteCloudAuthSession? {
        try lock.withLock {
            #if canImport(Security)
            #if os(macOS)
            var (status, result) = copyData(useDataProtection: true)
            if status == errSecMissingEntitlement {
                (status, result) = copyData(useDataProtection: false)
            }
            #else
            let (status, result) = copyData(useDataProtection: false)
            #endif
            if status == errSecItemNotFound {
                return nil
            }
            guard status == errSecSuccess else {
                throw DanteCloudKeychainError.keychainFailure("Keychain read failed (OSStatus \(status)).")
            }
            guard let data = result as? Data else {
                throw DanteCloudKeychainError.decodingFailed("Stored Keychain session data was unreadable.")
            }
            return try Self.decodeSession(from: data)
            #else
            return nil
            #endif
        }
    }

    /// Removes ONLY the stored Dante Cloud authentication session from device-only Keychain.
    /// Local Scripts stored on disk are NEVER modified or deleted.
    nonisolated func clearSession() throws {
        try lock.withLock {
            #if canImport(Security)
            #if os(macOS)
            var status = SecItemDelete(baseQuery(useDataProtection: true) as CFDictionary)
            if status == errSecMissingEntitlement {
                status = SecItemDelete(baseQuery(useDataProtection: false) as CFDictionary)
            }
            #else
            let status = SecItemDelete(baseQuery(useDataProtection: false) as CFDictionary)
            #endif
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw DanteCloudKeychainError.keychainFailure("Keychain delete failed (OSStatus \(status)).")
            }
            #endif
        }
    }

    nonisolated func hasStoredSession() -> Bool {
        guard let session = try? loadSession() else { return false }
        return !session.isExpired() || session.canRefresh()
    }
}

// MARK: - In-Memory Store (Deterministic Unit Testing)

nonisolated final class InMemoryDanteCloudTokenStore: DanteCloudTokenStoring, Sendable {
    private let storage: OSAllocatedUnfairLock<DanteCloudAuthSession?>

    nonisolated init(initialSession: DanteCloudAuthSession? = nil) {
        self.storage = OSAllocatedUnfairLock(initialState: initialSession)
    }

    nonisolated func saveSession(_ session: DanteCloudAuthSession) throws {
        let validated = try session.validated()
        storage.withLock { $0 = validated }
    }

    nonisolated func loadSession() throws -> DanteCloudAuthSession? {
        storage.withLock { $0 }
    }

    /// Clears the in-memory session only; never touches local Scripts on disk.
    nonisolated func clearSession() throws {
        storage.withLock { $0 = nil }
    }

    nonisolated func hasStoredSession() -> Bool {
        storage.withLock { session in
            guard let session else { return false }
            return !session.isExpired() || session.canRefresh()
        }
    }
}
