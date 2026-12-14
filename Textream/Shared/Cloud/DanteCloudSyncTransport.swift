//
//  DanteCloudSyncTransport.swift
//  Dante for Creators
//
//  Native Foundation-only transport, endpoint allowlist validator (INV-01),
//  outbound secret firewall (INV-17), mutually exclusive sync backend selector,
//  and deterministic offline-first dirty outbox for Dante Cloud delta sync
//  (`backend/internal/sync`: `POST /v1/sync` & `GET /v1/sync?since=<seq>`).
//
//  Core guarantees:
//  - Mutually exclusive `ScriptSyncBackend` prevents CloudKit <-> Dante Cloud split-brain.
//  - Filming NEVER blocks on Wi-Fi or cloud reachability (offline-first outbox).
//  - Logging out NEVER deletes local scripts, `.dante` bundles, or linked Markdown files.
//  - Outbound sync records containing API keys, Bearer tokens, or PEM private keys are
//    blocked locally BEFORE any network request is constructed (INV-17).
//  - Wire DTOs (`CloudSyncDeltaRequest` / `CloudSyncDeltaResponse` / `CloudSyncPullResponse`)
//    match Go `backend/internal/sync` strict `DisallowUnknownFields()` JSON schema.
//
//  Strictly Foundation-only, `nonisolated`, `Sendable`, zero `@unchecked Sendable`,
//  zero test-environment branching (ADR-003, ADR-014).
//

import Foundation

// MARK: - 1. Mutually Exclusive Sync Backend

/// Mutually exclusive script synchronization backend preventing CloudKit <-> Dante Cloud split-brain.
nonisolated enum ScriptSyncBackend: Equatable, Hashable, Codable, Sendable {
    case localOnly
    case iCloudPrivate
    case danteCloud(orgID: String, workspaceID: String)

    /// Returns `true` ONLY when CloudKit private database sync is the sole active backend.
    nonisolated var enablesCloudKit: Bool {
        if case .iCloudPrivate = self {
            return true
        }
        return false
    }

    /// Returns `true` ONLY when Dante Cloud organization workspace sync is the sole active backend.
    nonisolated var enablesDanteCloud: Bool {
        if case .danteCloud(let orgID, let workspaceID) = self {
            return !orgID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !workspaceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }

    /// Structural invariant: CloudKit and Dante Cloud can never be enabled simultaneously.
    nonisolated var hasSplitBrainRisk: Bool {
        enablesCloudKit && enablesDanteCloud
    }

    nonisolated var isLocalOnly: Bool {
        if case .localOnly = self {
            return true
        }
        return false
    }

    nonisolated var danteWorkspaceScope: (orgID: String, workspaceID: String)? {
        if case .danteCloud(let orgID, let workspaceID) = self {
            let cleanOrg = orgID.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanWorkspace = workspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanOrg.isEmpty, !cleanWorkspace.isEmpty else { return nil }
            return (cleanOrg, cleanWorkspace)
        }
        return nil
    }
}

// MARK: - 2. INV-01 Endpoint Validator

/// Canonical HTTPS allowlist validator for Dante Cloud sync endpoints (`INV-01`).
/// Strictly pins production traffic to `https://creators.usedante.app` and
/// `https://api.usedante.app` (port 443 / default only), with an explicit
/// `http://127.0.0.1` loopback override reserved exclusively for tests.
nonisolated enum CloudSyncEndpointValidator {
    nonisolated static let defaultProductionOrigin = "https://api.usedante.app"
    nonisolated static let allowedProductionHosts: Set<String> = [
        "creators.usedante.app",
        "api.usedante.app"
    ]
    nonisolated static let defaultSyncPath = "/v1/sync"

    /// Validates an outbound Dante Cloud sync URL against strict INV-01 rules:
    /// - HTTPS port 443 (or default) on `creators.usedante.app` / `api.usedante.app`
    /// - Optional `http://127.0.0.1` ONLY when `allowLoopbackForTesting == true`
    /// - Rejects IP literals, IPv6 brackets, link-local metadata IPs, subdomains, userinfo,
    ///   non-443 production ports, query/fragment smuggling, and raw/percent-encoded path traversal.
    nonisolated static func validatedSyncURL(
        origin: String = defaultProductionOrigin,
        path: String = defaultSyncPath,
        queryItems: [URLQueryItem]? = nil,
        allowLoopbackForTesting: Bool = false
    ) -> URL? {
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty,
              !containsUnsafeURLTokens(trimmedOrigin),
              !containsUnsafeURLTokens(path),
              isSafeSyncPath(path) else {
            return nil
        }

        guard var components = URLComponents(string: trimmedOrigin),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            return nil
        }

        // Origin must not smuggle a path prefix (e.g. `https://api.usedante.app/../../evil`).
        if !components.path.isEmpty && components.path != "/" {
            return nil
        }

        if scheme == "https" {
            guard allowedProductionHosts.contains(host),
                  components.port == nil || components.port == 443 else {
                return nil
            }
        } else if scheme == "http" {
            guard allowLoopbackForTesting, host == "127.0.0.1" else {
                return nil
            }
            if let port = components.port, port <= 0 || port > 65_535 {
                return nil
            }
        } else {
            return nil
        }

        components.path = path
        components.queryItems = queryItems
        components.fragment = nil
        return components.url
    }

    /// Validates a workspace or organization identifier before embedding in requests/headers.
    nonisolated static func isValidIdentifier(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 1, trimmed.count <= 128, trimmed == value else {
            return false
        }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D || v == 0x5F
        }
    }

    private nonisolated static func containsUnsafeURLTokens(_ raw: String) -> Bool {
        if raw.contains("\\") || raw.contains("@") || raw.contains("..") {
            return true
        }
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x21 || scalar.value == 0x7F {
                return true
            }
        }
        let lower = raw.lowercased()
        let forbiddenEncoded = ["%25", "%2e", "%2f", "%5c", "%00", "%40", "%0d", "%0a"]
        return forbiddenEncoded.contains { lower.contains($0) }
    }

    private nonisolated static func isSafeSyncPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"),
              !path.hasPrefix("//"),
              !path.contains("?"),
              !path.contains("#") else {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        for (index, segment) in segments.enumerated() {
            if index == 0 { continue }
            if segment.isEmpty || segment == "." || segment == ".." {
                return false
            }
            let validSegment = segment.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return (v >= 0x30 && v <= 0x39)
                    || (v >= 0x41 && v <= 0x5A)
                    || (v >= 0x61 && v <= 0x7A)
                    || v == 0x2D || v == 0x5F
            }
            if !validSegment {
                return false
            }
        }
        return segments.count >= 2
    }
}

// MARK: - 2b. Fail-Closed No-Redirect URLSession Delegate

/// `URLSessionTaskDelegate` that refuses all HTTP 3xx redirects so authenticated Bearer tokens
/// and device-auth payloads can never be forwarded to an attacker-controlled redirect target.
nonisolated final class NoRedirectURLSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    nonisolated override init() {
        super.init()
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    /// Creates a hardened ephemeral, cookieless, cacheless `URLSession` that blocks all 3xx redirects.
    nonisolated static func makeEphemeralSession(
        delegate: NoRedirectURLSessionDelegate = NoRedirectURLSessionDelegate()
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }
}

// MARK: - 3. INV-17 Outbound Secret Firewall

/// Category of secret detected by `CloudSyncSecretFirewall` (never stores the secret literal).
nonisolated enum CloudSyncSecretKind: String, Equatable, Hashable, Codable, Sendable {
    case googleAPIKey = "google_api_key"
    case secretAPIKey = "secret_api_key"
    case stripeLiveKey = "stripe_live_key"
    case webhookSecret = "webhook_secret"
    case danteAPIKey = "dante_api_key"
    case queryAPIKey = "query_api_key"
    case jwtToken = "jwt_token"
    case bearerToken = "bearer_token"
    case pemPrivateKey = "pem_private_key"
}

/// Non-secret diagnostic record describing a blocked outbound payload violation.
nonisolated struct CloudSyncSecretViolation: Equatable, Hashable, Sendable {
    let kind: CloudSyncSecretKind
    let fieldName: String
    let recordID: String?

    nonisolated init(
        kind: CloudSyncSecretKind,
        fieldName: String,
        recordID: String? = nil
    ) {
        self.kind = kind
        self.fieldName = fieldName
        self.recordID = recordID
    }
}

/// Swift-side `INV-17` pre-flight secret firewall. Scans outbound sync records and requests
/// before network transmission so API keys, Bearer tokens, and PEM private keys never cross
/// into cloud databases, logs, or sync queues.
nonisolated enum CloudSyncSecretFirewall {
    /// Scans an arbitrary string field and returns all detected secret categories without
    /// echoing any raw secret material.
    nonisolated static func scan(
        text: String,
        fieldName: String = "payload",
        recordID: String? = nil
    ) -> [CloudSyncSecretViolation] {
        guard !text.isEmpty else { return [] }
        var detectedKinds: [CloudSyncSecretKind] = []

        func record(_ kind: CloudSyncSecretKind) {
            if !detectedKinds.contains(kind) {
                detectedKinds.append(kind)
            }
        }

        if containsPEMPrivateKey(text) {
            record(.pemPrivateKey)
        }
        if containsPrefixedToken(in: text, prefix: "AIza", minBodyLength: 12, requireBoundary: true) {
            record(.googleAPIKey)
        }
        if containsPrefixedToken(in: text, prefix: "sk_live_", minBodyLength: 8, requireBoundary: true)
            || containsPrefixedToken(in: text, prefix: "rk_live_", minBodyLength: 8, requireBoundary: true)
            || containsPrefixedToken(in: text, prefix: "sk_test_", minBodyLength: 8, requireBoundary: true) {
            record(.stripeLiveKey)
        }
        if containsPrefixedToken(in: text, prefix: "sk-", minBodyLength: 10, requireBoundary: true) {
            record(.secretAPIKey)
        }
        if containsPrefixedToken(in: text, prefix: "whsec_", minBodyLength: 8, requireBoundary: true) {
            record(.webhookSecret)
        }
        if containsPrefixedToken(in: text, prefix: "dante_", minBodyLength: 16, requireBoundary: true) {
            record(.danteAPIKey)
        }
        if containsQueryAPIKey(text) {
            record(.queryAPIKey)
        }
        if containsRawJWT(text) {
            record(.jwtToken)
        }
        if containsBearerToken(text) {
            record(.bearerToken)
        }

        return detectedKinds.map { kind in
            CloudSyncSecretViolation(kind: kind, fieldName: fieldName, recordID: recordID)
        }
    }

    /// Recursively scans every key and string value inside a `CloudSyncJSONValue` directly
    /// without lossy JSON re-encoding (which escapes `/` to `\/` and fails open on `try?`).
    nonisolated static func scan(
        jsonValue: CloudSyncJSONValue,
        fieldPath: String = "payload",
        recordID: String? = nil
    ) -> [CloudSyncSecretViolation] {
        var violations: [CloudSyncSecretViolation] = []
        scanJSONValueRecursive(jsonValue, fieldPath: fieldPath, recordID: recordID, into: &violations)
        return violations
    }

    private nonisolated static func scanJSONValueRecursive(
        _ value: CloudSyncJSONValue,
        fieldPath: String,
        recordID: String?,
        into violations: inout [CloudSyncSecretViolation]
    ) {
        switch value {
        case .string(let text):
            violations.append(contentsOf: scan(text: text, fieldName: fieldPath, recordID: recordID))
        case .object(let dict):
            for key in dict.keys.sorted() {
                let childPath = "\(fieldPath).\(key)"
                violations.append(contentsOf: scan(text: key, fieldName: childPath, recordID: recordID))
                if let child = dict[key] {
                    scanJSONValueRecursive(child, fieldPath: childPath, recordID: recordID, into: &violations)
                }
            }
        case .array(let items):
            for (index, item) in items.enumerated() {
                scanJSONValueRecursive(item, fieldPath: "\(fieldPath)[\(index)]", recordID: recordID, into: &violations)
            }
        case .number, .bool, .null:
            break
        }
    }

    /// Scans all fields of a single outbound sync mutation.
    /// Parses `payloadJSON` into `CloudSyncJSONValue` so JSON-escaped sequences are decoded
    /// prior to scanning, falling back to raw text scanning if `payloadJSON` is malformed.
    nonisolated static func scan(mutation: CloudSyncRecordMutation) -> [CloudSyncSecretViolation] {
        var violations: [CloudSyncSecretViolation] = []
        violations.append(contentsOf: scan(text: mutation.recordID, fieldName: "id", recordID: mutation.recordID))
        violations.append(contentsOf: scan(text: mutation.idempotencyKey, fieldName: "idempotencyKey", recordID: mutation.recordID))
        if let parsedPayload = try? CloudSyncJSONValue.parse(jsonString: mutation.payloadJSON) {
            violations.append(contentsOf: scan(jsonValue: parsedPayload, fieldPath: "payload", recordID: mutation.recordID))
        } else {
            violations.append(contentsOf: scan(text: mutation.payloadJSON, fieldName: "payload", recordID: mutation.recordID))
        }
        return violations
    }

    /// Scans a wire record matching `backend/internal/sync.Record` by traversing `record.payload`
    /// directly (fail-closed, zero `try?` JSON re-encoding).
    nonisolated static func scan(record: CloudSyncWireRecord) -> [CloudSyncSecretViolation] {
        var violations: [CloudSyncSecretViolation] = []
        violations.append(contentsOf: scan(text: record.id, fieldName: "id", recordID: record.id))
        violations.append(contentsOf: scan(text: record.kind, fieldName: "kind", recordID: record.id))
        if let deviceID = record.deviceID {
            violations.append(contentsOf: scan(text: deviceID, fieldName: "deviceId", recordID: record.id))
        }
        if let checksum = record.checksum {
            violations.append(contentsOf: scan(text: checksum, fieldName: "checksum", recordID: record.id))
        }
        violations.append(contentsOf: scan(jsonValue: record.payload, fieldPath: "payload", recordID: record.id))
        return violations
    }

    /// Scans an entire delta sync request prior to serialization/transmission.
    nonisolated static func scan(request: CloudSyncDeltaRequest) -> [CloudSyncSecretViolation] {
        var violations: [CloudSyncSecretViolation] = []
        for record in request.records {
            violations.append(contentsOf: scan(record: record))
        }
        return violations
    }

    nonisolated static func validate(mutation: CloudSyncRecordMutation) throws {
        let violations = scan(mutation: mutation)
        if !violations.isEmpty {
            throw DanteCloudSyncError.secretFirewallBlocked(violations)
        }
    }

    nonisolated static func validate(request: CloudSyncDeltaRequest) throws {
        let violations = scan(request: request)
        if !violations.isEmpty {
            throw DanteCloudSyncError.secretFirewallBlocked(violations)
        }
    }

    // MARK: Deterministic ReDoS-Free Scanners

    private nonisolated static func isIdentifierBoundary(_ byte: UInt8) -> Bool {
        let isAlphaNum = (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x5F
        return !isAlphaNum
    }

    private nonisolated static func isKeyBodyByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x2D || byte == 0x5F
    }

    private nonisolated static func isBearerTokenByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x2D || byte == 0x2E || byte == 0x5F
            || byte == 0x7E || byte == 0x2B || byte == 0x2F || byte == 0x3D
    }

    private nonisolated static func containsPrefixedToken(
        in text: String,
        prefix: String,
        minBodyLength: Int,
        requireBoundary: Bool
    ) -> Bool {
        let bytes = Array(text.utf8)
        let prefixBytes = Array(prefix.utf8)
        let pLen = prefixBytes.count
        guard bytes.count >= pLen + minBodyLength else { return false }

        var i = 0
        let limit = bytes.count - pLen
        while i <= limit {
            var matched = true
            for j in 0..<pLen where bytes[i + j] != prefixBytes[j] {
                matched = false
                break
            }
            if matched {
                let boundaryOK = !requireBoundary || i == 0 || isIdentifierBoundary(bytes[i - 1])
                if boundaryOK {
                    var bodyCount = 0
                    var k = i + pLen
                    while k < bytes.count && isKeyBodyByte(bytes[k]) {
                        bodyCount += 1
                        k += 1
                    }
                    if bodyCount >= minBodyLength {
                        return true
                    }
                }
            }
            i += 1
        }
        return false
    }

    private nonisolated static func containsBearerToken(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        // ASCII "bearer"
        let needle: [UInt8] = [0x62, 0x65, 0x61, 0x72, 0x65, 0x72]
        guard bytes.count > needle.count + 8 else { return false }

        var i = 0
        let limit = bytes.count - needle.count
        while i < limit {
            var matched = true
            for j in 0..<needle.count {
                let b = bytes[i + j]
                let lower = (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
                if lower != needle[j] {
                    matched = false
                    break
                }
            }
            if matched && (i == 0 || isIdentifierBoundary(bytes[i - 1])) {
                var k = i + needle.count
                var spaces = 0
                while k < bytes.count && (bytes[k] == 0x20 || bytes[k] == 0x09) {
                    spaces += 1
                    k += 1
                }
                if spaces >= 1 {
                    let tokenStart = k
                    var hasDigitOrSymbol = false
                    while k < bytes.count && isBearerTokenByte(bytes[k]) {
                        let b = bytes[k]
                        if (b >= 0x30 && b <= 0x39)
                            || b == 0x2E || b == 0x5F || b == 0x2D
                            || b == 0x2B || b == 0x2F || b == 0x3D {
                            hasDigitOrSymbol = true
                        }
                        k += 1
                    }
                    let tokenLen = k - tokenStart
                    if tokenLen >= 16 || (tokenLen >= 8 && hasDigitOrSymbol) {
                        return true
                    }
                }
            }
            i += 1
        }
        return false
    }

    /// Detects raw JWT strings (`eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}`)
    /// using a linear, ReDoS-free byte scanner.
    private nonisolated static func containsRawJWT(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        // ASCII "eyJ" (base64url prefix for '{"')
        let prefix: [UInt8] = [0x65, 0x79, 0x4A]
        // Minimum length: "eyJ" (3) + 8 + "." (1) + 8 + "." (1) + 8 = 29 bytes
        guard bytes.count >= 29 else { return false }

        var i = 0
        let limit = bytes.count - 29
        while i <= limit {
            if bytes[i] == prefix[0]
                && bytes[i + 1] == prefix[1]
                && bytes[i + 2] == prefix[2]
                && (i == 0 || isIdentifierBoundary(bytes[i - 1])) {
                var k = i + 3
                var seg1Len = 0
                while k < bytes.count && isKeyBodyByte(bytes[k]) {
                    seg1Len += 1
                    k += 1
                }
                if seg1Len >= 8 && k < bytes.count && bytes[k] == 0x2E {
                    k += 1
                    var seg2Len = 0
                    while k < bytes.count && isKeyBodyByte(bytes[k]) {
                        seg2Len += 1
                        k += 1
                    }
                    if seg2Len >= 8 && k < bytes.count && bytes[k] == 0x2E {
                        k += 1
                        var seg3Len = 0
                        while k < bytes.count && isKeyBodyByte(bytes[k]) {
                            seg3Len += 1
                            k += 1
                        }
                        if seg3Len >= 8 {
                            return true
                        }
                    }
                }
            }
            i += 1
        }
        return false
    }

    /// Detects query-string API keys (`?key=`, `&key=`, `api_key=`, `apikey=`, `access_token=`)
    /// matching Go `security.DetectSecretRule` using a linear, ReDoS-free byte scanner.
    private nonisolated static func containsQueryAPIKey(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count >= 6 else { return false }

        // Lowercased ASCII byte patterns paired with whether a '?' or '&' delimiter is required.
        let patterns: [(needle: [UInt8], requiresQueryDelimiter: Bool)] = [
            ([0x6B, 0x65, 0x79, 0x3D], true), // "key=" -> must follow '?' or '&'
            ([0x61, 0x70, 0x69, 0x5F, 0x6B, 0x65, 0x79, 0x3D], false), // "api_key="
            ([0x61, 0x70, 0x69, 0x6B, 0x65, 0x79, 0x3D], false), // "apikey="
            ([0x61, 0x63, 0x63, 0x65, 0x73, 0x73, 0x5F, 0x74, 0x6F, 0x6B, 0x65, 0x6E, 0x3D], false) // "access_token="
        ]
        // ASCII "[redacted]"
        let redactedBytes: [UInt8] = [0x5B, 0x72, 0x65, 0x64, 0x61, 0x63, 0x74, 0x65, 0x64, 0x5D]

        func isQueryValueStopByte(_ b: UInt8) -> Bool {
            b == 0x26 // '&'
                || b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
                || b == 0x22 || b == 0x27 || b == 0x23 // '"', '\'', '#'
        }

        var i = 0
        while i < bytes.count {
            for (needle, requiresQueryDelimiter) in patterns {
                let nLen = needle.count
                guard i + nLen < bytes.count else { continue }

                if requiresQueryDelimiter {
                    guard i > 0, bytes[i - 1] == 0x3F || bytes[i - 1] == 0x26 else { continue }
                } else if i > 0 {
                    let prev = bytes[i - 1]
                    guard prev == 0x3F || prev == 0x26 || isIdentifierBoundary(prev) else { continue }
                }

                var matched = true
                for j in 0..<nLen {
                    let b = bytes[i + j]
                    let lower = (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
                    if lower != needle[j] {
                        matched = false
                        break
                    }
                }
                if matched {
                    let valueStart = i + nLen
                    var k = valueStart
                    while k < bytes.count && !isQueryValueStopByte(bytes[k]) {
                        k += 1
                    }
                    let valueLen = k - valueStart
                    if valueLen > 0 {
                        var isRedacted = (valueLen == redactedBytes.count)
                        if isRedacted {
                            for j in 0..<redactedBytes.count {
                                let b = bytes[valueStart + j]
                                let lower = (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
                                if lower != redactedBytes[j] {
                                    isRedacted = false
                                    break
                                }
                            }
                        }
                        if !isRedacted {
                            return true
                        }
                    }
                }
            }
            i += 1
        }
        return false
    }

    private nonisolated static func containsPEMPrivateKey(_ text: String) -> Bool {
        let upper = text.uppercased()
        var searchStart = upper.startIndex
        while let beginRange = upper.range(of: "-----BEGIN ", range: searchStart..<upper.endIndex) {
            let tail = upper[beginRange.upperBound..<upper.endIndex]
            if let endMarker = tail.range(of: "PRIVATE KEY-----") {
                let headerBody = upper[beginRange.upperBound..<endMarker.lowerBound]
                if headerBody.count <= 32,
                   headerBody.unicodeScalars.allSatisfy({ scalar in
                       let v = scalar.value
                       return (v >= 0x41 && v <= 0x5A) || (v >= 0x30 && v <= 0x39) || v == 0x20
                   }) {
                    return true
                }
            }
            searchStart = beginRange.upperBound
        }
        return false
    }
}

// MARK: - 4. Wire Schema DTOs (Exact Parity with Go `backend/internal/sync`)

/// Pure Foundation value-type JSON representation matching Go `json.RawMessage` on the wire.
nonisolated enum CloudSyncJSONValue: Codable, Equatable, Hashable, Sendable {
    case object([String: CloudSyncJSONValue])
    case array([CloudSyncJSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .number(Double(intValue))
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .number(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([CloudSyncJSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: CloudSyncJSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value in CloudSync payload."
            )
        }
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let dict):
            try container.encode(dict)
        case .array(let array):
            try container.encode(array)
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    nonisolated static func parse(jsonString: String) throws -> CloudSyncJSONValue {
        guard let data = jsonString.data(using: .utf8) else {
            throw DanteCloudSyncError.invalidRecordPayloadJSON
        }
        do {
            return try JSONDecoder().decode(CloudSyncJSONValue.self, from: data)
        } catch {
            throw DanteCloudSyncError.invalidRecordPayloadJSON
        }
    }

    /// Recursively searches every object key and string value across nested objects and arrays
    /// for restricted media/thumbnail/audio/video payload keys or inline `data:image/`,
    /// `data:video/`, `data:audio/` URIs under `EnterpriseNDAPolicy`.
    nonisolated func firstRestrictedMediaKey() -> String? {
        switch self {
        case .object(let dict):
            for key in dict.keys.sorted() {
                if EnterpriseNDAPolicy.isRestrictedMediaPayloadKey(key) {
                    return key
                }
                if let child = dict[key], let nested = child.firstRestrictedMediaKey() {
                    return nested
                }
            }
            return nil
        case .array(let items):
            for item in items {
                if let nested = item.firstRestrictedMediaKey() {
                    return nested
                }
            }
            return nil
        case .string(let text):
            return EnterpriseNDAPolicy.inlineMediaDataURIScheme(in: text)
        case .number, .bool, .null:
            return nil
        }
    }
}

nonisolated enum CloudSyncRecordType: String, Codable, Equatable, Hashable, Sendable {
    case script
    case project
    case snippet
    case pronunciation
    case brandKit = "brand_kit"
    case thumbnail
    case media
}

/// Composite key uniquely identifying a sync record by both `(recordType, recordID)`.
nonisolated struct CloudSyncRecordKey: Codable, Equatable, Hashable, Sendable {
    let recordType: CloudSyncRecordType
    let recordID: String

    nonisolated init(recordType: CloudSyncRecordType, recordID: String) {
        self.recordType = recordType
        self.recordID = recordID
    }
}

/// Outbound record mutation queued in `CloudSyncOfflineOutbox`.
nonisolated struct CloudSyncRecordMutation: Codable, Equatable, Hashable, Sendable {
    let recordType: CloudSyncRecordType
    let recordID: String
    let payloadJSON: String
    let baseRevisionSeq: Int64
    let clientUpdatedAt: Date
    let deletedAt: Date?
    let idempotencyKey: String

    enum CodingKeys: String, CodingKey {
        case recordType = "record_type"
        case recordID = "record_id"
        case payloadJSON = "payload_json"
        case baseRevisionSeq = "base_revision_seq"
        case clientUpdatedAt = "client_updated_at"
        case deletedAt = "deleted_at"
        case idempotencyKey = "idempotency_key"
    }

    nonisolated init(
        recordType: CloudSyncRecordType,
        recordID: String,
        payloadJSON: String,
        baseRevisionSeq: Int64 = 0,
        clientUpdatedAt: Date = Date(),
        deletedAt: Date? = nil,
        idempotencyKey: String = UUID().uuidString.lowercased()
    ) {
        self.recordType = recordType
        self.recordID = recordID
        self.payloadJSON = payloadJSON
        self.baseRevisionSeq = max(0, baseRevisionSeq)
        self.clientUpdatedAt = clientUpdatedAt
        self.deletedAt = deletedAt
        self.idempotencyKey = idempotencyKey
    }

    nonisolated var compositeKey: String {
        "\(recordType.rawValue)::\(recordID)"
    }

    nonisolated var isMediaOrAssetRecord: Bool {
        recordType == .thumbnail || recordType == .media
    }

    /// Converts this queued local mutation into a Go `backend/internal/sync.Record` wire DTO.
    nonisolated func toWireRecord(deviceID: String) throws -> CloudSyncWireRecord {
        let parsedPayload = try CloudSyncJSONValue.parse(jsonString: payloadJSON)
        return CloudSyncWireRecord(
            id: recordID,
            kind: recordType.rawValue,
            payload: parsedPayload,
            updatedAt: clientUpdatedAt,
            deleted: deletedAt != nil,
            deviceID: deviceID,
            revisionSeq: baseRevisionSeq,
            checksum: nil
        )
    }
}

/// Wire record matching Go `backend/internal/sync.Record` JSON fields 1:1.
nonisolated struct CloudSyncWireRecord: Codable, Equatable, Hashable, Sendable {
    let id: String
    let kind: String
    let payload: CloudSyncJSONValue
    let updatedAt: Date
    let deleted: Bool?
    let deviceID: String?
    let revisionSeq: Int64
    let checksum: String?

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case payload
        case updatedAt
        case deleted
        case deviceID = "deviceId"
        case revisionSeq
        case checksum
    }

    nonisolated init(
        id: String,
        kind: String,
        payload: CloudSyncJSONValue,
        updatedAt: Date,
        deleted: Bool? = nil,
        deviceID: String? = nil,
        revisionSeq: Int64 = 0,
        checksum: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.payload = payload
        self.updatedAt = updatedAt
        self.deleted = deleted
        self.deviceID = deviceID
        self.revisionSeq = max(0, revisionSeq)
        self.checksum = checksum
    }

    nonisolated var compositeKey: String {
        "\(kind)::\(id)"
    }
}

/// Push request envelope for `POST /v1/sync` matching Go `backend/internal/sync.PushRequest`
/// (strict `DisallowUnknownFields()` parity: encodes ONLY `{"records": [...]}`).
nonisolated struct CloudSyncDeltaRequest: Codable, Equatable, Sendable {
    let records: [CloudSyncWireRecord]

    nonisolated init(records: [CloudSyncWireRecord]) {
        self.records = records
    }
}

/// Push response envelope for `POST /v1/sync` matching Go `backend/internal/sync.PushResponse`.
nonisolated struct CloudSyncDeltaResponse: Codable, Equatable, Sendable {
    let savedIDs: [String]
    let serverWinners: [CloudSyncWireRecord]
    let nextRevisionSeq: Int64

    enum CodingKeys: String, CodingKey {
        case savedIDs
        case serverWinners
        case nextRevisionSeq
    }

    nonisolated init(
        savedIDs: [String] = [],
        serverWinners: [CloudSyncWireRecord] = [],
        nextRevisionSeq: Int64
    ) {
        self.savedIDs = savedIDs
        self.serverWinners = serverWinners
        self.nextRevisionSeq = max(0, nextRevisionSeq)
    }
}

/// Pull response envelope for `GET /v1/sync?since=<revision_seq>` matching Go
/// `backend/internal/sync.PullResponse`.
nonisolated struct CloudSyncPullResponse: Codable, Equatable, Sendable {
    let records: [CloudSyncWireRecord]
    let nextRevisionSeq: Int64
    let hasMore: Bool
    let serverTime: Date

    nonisolated init(
        records: [CloudSyncWireRecord] = [],
        nextRevisionSeq: Int64,
        hasMore: Bool = false,
        serverTime: Date = Date()
    ) {
        self.records = records
        self.nextRevisionSeq = max(0, nextRevisionSeq)
        self.hasMore = hasMore
        self.serverTime = serverTime
    }
}

/// Canonical ISO-8601 JSON codec matching Go `encoding/json` RFC3339 timestamps.
nonisolated enum DanteCloudSyncCodec {
    nonisolated static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    nonisolated static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - 5. Offline-First Dirty Outbox

nonisolated enum CloudSyncOutboxState: String, Codable, Equatable, Hashable, Sendable {
    case active
    case pausedOffline = "paused_offline"
    case pausedSignedOut = "paused_signed_out"
}

/// Auditable disposition returned when a creator signs out of Dante Cloud.
/// Structurally guarantees logout clears auth state and pauses sync while NEVER
/// deleting local scripts, `.dante` bundles, or linked Markdown files.
nonisolated struct CloudSyncLogoutDisposition: Equatable, Hashable, Sendable {
    let authTokenCleared: Bool
    let syncPaused: Bool
    let localScriptsDeleted: Bool
    let localFilesDeleted: Bool
    let preservedPendingMutationCount: Int

    nonisolated init(
        authTokenCleared: Bool,
        syncPaused: Bool,
        localScriptsDeleted: Bool,
        localFilesDeleted: Bool,
        preservedPendingMutationCount: Int
    ) {
        self.authTokenCleared = authTokenCleared
        self.syncPaused = syncPaused
        self.localScriptsDeleted = localScriptsDeleted
        self.localFilesDeleted = localFilesDeleted
        self.preservedPendingMutationCount = preservedPendingMutationCount
    }
}

/// Deterministic offline-first dirty queue for Dante Cloud synchronization.
/// Local editing and filming NEVER block on Wi-Fi or server reachability.
nonisolated struct CloudSyncOfflineOutbox: Codable, Equatable, Sendable {
    private(set) var state: CloudSyncOutboxState
    private(set) var lastSyncedRevisionSeq: Int64
    private(set) var pendingMutations: [CloudSyncRecordMutation]

    nonisolated init(
        state: CloudSyncOutboxState = .active,
        lastSyncedRevisionSeq: Int64 = 0,
        pendingMutations: [CloudSyncRecordMutation] = []
    ) {
        self.state = state
        self.lastSyncedRevisionSeq = max(0, lastSyncedRevisionSeq)
        self.pendingMutations = pendingMutations
    }

    /// Filming and prompter playback NEVER block on cloud sync connectivity or sign-in state.
    nonisolated var isFilmingBlocked: Bool {
        false
    }

    nonisolated var pendingCount: Int {
        pendingMutations.count
    }

    /// Enqueues a local mutation after enforcing `CloudSyncSecretFirewall` (`INV-17`).
    /// Never requires network connectivity; safe to invoke while offline or filming.
    nonisolated mutating func enqueue(_ mutation: CloudSyncRecordMutation) throws {
        try CloudSyncSecretFirewall.validate(mutation: mutation)
        pendingMutations.append(mutation)
    }

    /// Deterministically coalesces multiple queued edits targeting the same `(recordType, recordID)`.
    /// Retains the earliest `baseRevisionSeq` and the newest `clientUpdatedAt` payload (breaking ties
    /// in favor of the later enqueued mutation) while preserving first-seen deterministic ordering.
    nonisolated mutating func coalesce() {
        guard pendingMutations.count > 1 else { return }

        var order: [String] = []
        var mergedByKey: [String: CloudSyncRecordMutation] = [:]

        for mutation in pendingMutations {
            let key = mutation.compositeKey
            if let existing = mergedByKey[key] {
                let earliestBase = min(existing.baseRevisionSeq, mutation.baseRevisionSeq)
                let winner = mutation.clientUpdatedAt >= existing.clientUpdatedAt ? mutation : existing
                mergedByKey[key] = CloudSyncRecordMutation(
                    recordType: winner.recordType,
                    recordID: winner.recordID,
                    payloadJSON: winner.payloadJSON,
                    baseRevisionSeq: earliestBase,
                    clientUpdatedAt: winner.clientUpdatedAt,
                    deletedAt: winner.deletedAt,
                    idempotencyKey: winner.idempotencyKey
                )
            } else {
                order.append(key)
                mergedByKey[key] = mutation
            }
        }

        pendingMutations = order.compactMap { mergedByKey[$0] }
    }

    /// Builds a validated `CloudSyncDeltaRequest` batch matching `backend/internal/sync.PushRequest`
    /// after coalescing and running defense-in-depth `CloudSyncSecretFirewall` verification.
    nonisolated mutating func makeDeltaRequest(
        deviceID: String,
        ndaPolicy: EnterpriseNDAPolicy = .standardDefault,
        maxBatchSize: Int = 50
    ) throws -> (request: CloudSyncDeltaRequest, includedIdempotencyKeys: Set<String>) {
        coalesce()
        let clampedLimit = max(1, min(maxBatchSize, 500))
        let batch = Array(pendingMutations.prefix(clampedLimit))

        var wireRecords: [CloudSyncWireRecord] = []
        wireRecords.reserveCapacity(batch.count)
        var includedKeys: Set<String> = []

        for mutation in batch {
            try CloudSyncSecretFirewall.validate(mutation: mutation)
            let enforceLocalOnlyNDA = ndaPolicy.localOnlyNDAMode || !ndaPolicy.isCloudAssetUploadPermitted
            if enforceLocalOnlyNDA && mutation.isMediaOrAssetRecord {
                throw DanteCloudSyncError.ndaLocalOnlyMediaBlocked(recordID: mutation.recordID)
            }
            let wireRecord = try mutation.toWireRecord(deviceID: deviceID)
            if enforceLocalOnlyNDA && wireRecord.payload.firstRestrictedMediaKey() != nil {
                throw DanteCloudSyncError.ndaLocalOnlyMediaBlocked(recordID: mutation.recordID)
            }
            wireRecords.append(wireRecord)
            includedKeys.insert(mutation.idempotencyKey)
        }

        let request = CloudSyncDeltaRequest(records: wireRecords)
        try CloudSyncSecretFirewall.validate(request: request)
        return (request, includedKeys)
    }

    /// Marks server-acknowledged `(recordType, recordID)` pairs as synced and advances
    /// `lastSyncedRevisionSeq` monotonically.
    nonisolated mutating func markAcked(
        recordKeys: Set<CloudSyncRecordKey>,
        ackedIdempotencyKeys: Set<String>? = nil,
        latestRevisionSeq: Int64
    ) {
        if latestRevisionSeq > lastSyncedRevisionSeq {
            lastSyncedRevisionSeq = latestRevisionSeq
        }
        guard !recordKeys.isEmpty else { return }
        pendingMutations.removeAll { mutation in
            let key = CloudSyncRecordKey(recordType: mutation.recordType, recordID: mutation.recordID)
            guard recordKeys.contains(key) else {
                return false
            }
            if let ackedKeys = ackedIdempotencyKeys {
                return ackedKeys.contains(mutation.idempotencyKey)
            }
            return true
        }
    }

    /// Marks server-acknowledged record IDs as synced and advances `lastSyncedRevisionSeq`
    /// monotonically. If `ackedIdempotencyKeys` is supplied, newer local edits queued while a
    /// previous batch was in flight remain queued instead of being lost. When
    /// `ackedIdempotencyKeys` is `nil`, requires `recordType` so identical IDs across distinct
    /// record types (e.g. `.script` vs `.project`) are never accidentally dropped.
    nonisolated mutating func markAcked(
        recordIDs: Set<String>,
        recordType: CloudSyncRecordType? = nil,
        ackedIdempotencyKeys: Set<String>? = nil,
        latestRevisionSeq: Int64
    ) {
        if latestRevisionSeq > lastSyncedRevisionSeq {
            lastSyncedRevisionSeq = latestRevisionSeq
        }
        guard !recordIDs.isEmpty else { return }
        pendingMutations.removeAll { mutation in
            guard recordIDs.contains(mutation.recordID) else {
                return false
            }
            if let ackedKeys = ackedIdempotencyKeys {
                return ackedKeys.contains(mutation.idempotencyKey)
            }
            guard let expectedType = recordType else {
                return false
            }
            return mutation.recordType == expectedType
        }
    }

    /// Applies authoritative server LWW conflict winners:
    /// - Advances `lastSyncedRevisionSeq` monotonically.
    /// - Drops any queued local mutation for the same `(kind, id)` whose
    ///   `clientUpdatedAt <= winner.updatedAt` (while preserving strictly newer local edits).
    /// - Returns the deterministically sorted list of server winners for local library merge.
    @discardableResult
    nonisolated mutating func applyServerWinners(
        _ winners: [CloudSyncWireRecord]
    ) -> [CloudSyncWireRecord] {
        guard !winners.isEmpty else { return [] }

        var winnerByKey: [String: CloudSyncWireRecord] = [:]
        for winner in winners {
            if winner.revisionSeq > lastSyncedRevisionSeq {
                lastSyncedRevisionSeq = winner.revisionSeq
            }
            let key = winner.compositeKey
            if let existing = winnerByKey[key] {
                if winner.revisionSeq > existing.revisionSeq
                    || (winner.revisionSeq == existing.revisionSeq && winner.updatedAt >= existing.updatedAt) {
                    winnerByKey[key] = winner
                }
            } else {
                winnerByKey[key] = winner
            }
        }

        pendingMutations.removeAll { mutation in
            guard let winner = winnerByKey[mutation.compositeKey] else {
                return false
            }
            return mutation.clientUpdatedAt <= winner.updatedAt
        }

        return winnerByKey.values.sorted { lhs, rhs in
            if lhs.revisionSeq != rhs.revisionSeq {
                return lhs.revisionSeq < rhs.revisionSeq
            }
            return lhs.compositeKey < rhs.compositeKey
        }
    }

    nonisolated mutating func setOfflinePaused(_ paused: Bool) {
        if state == .pausedSignedOut { return }
        state = paused ? .pausedOffline : .active
    }

    nonisolated mutating func resumeAfterSignIn() {
        state = .active
    }

    nonisolated mutating func pauseSignedOut() {
        state = .pausedSignedOut
    }

    /// Clears cloud session state on logout and pauses sync.
    /// NEVER deletes local scripts, `.dante` files, or linked Markdown files; resets server
    /// sync cursor to `0` and preserves local dirty queue by default so offline edits survive.
    @discardableResult
    nonisolated mutating func clearSessionOnLogout(
        preservePendingLocalDirtyQueue: Bool = true
    ) -> CloudSyncLogoutDisposition {
        state = .pausedSignedOut
        lastSyncedRevisionSeq = 0
        if !preservePendingLocalDirtyQueue {
            pendingMutations.removeAll()
        }
        return CloudSyncLogoutDisposition(
            authTokenCleared: true,
            syncPaused: true,
            localScriptsDeleted: false,
            localFilesDeleted: false,
            preservedPendingMutationCount: pendingMutations.count
        )
    }
}

// MARK: - 6. Transport Errors & Async Actor

nonisolated enum DanteCloudSyncError: Error, Equatable, Sendable {
    case backendNotDanteCloud
    case invalidEndpoint
    case missingAccessToken
    case invalidAccessToken
    case syncPausedSignedOut
    case staleSessionResponse
    case invalidRecordPayloadJSON
    case ndaLocalOnlyMediaBlocked(recordID: String)
    case secretFirewallBlocked([CloudSyncSecretViolation])
    case httpStatusError(Int)
    case invalidResponsePayload
}

/// Injectable Foundation HTTP executor so tests can verify transport behavior deterministically
/// via dependency injection without test-environment branching.
typealias CloudSyncHTTPExecutor = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

/// Pure Foundation actor coordinating offline-first delta sync against `backend/internal/sync`.
nonisolated actor DanteCloudSyncTransport {
    nonisolated static let defaultOrgPolicyCacheTTL: TimeInterval = 15 * 60

    private(set) var backend: ScriptSyncBackend
    private(set) var endpointOrigin: String
    private(set) var allowLoopbackForTesting: Bool
    private(set) var outbox: CloudSyncOfflineOutbox
    private(set) var ndaPolicy: EnterpriseNDAPolicy
    private var accessToken: String?
    private(set) var tokenRefresher: (@Sendable () async throws -> String?)?
    private(set) var sessionEpoch: UInt64 = 0
    private var cachedOrgPolicy: (orgID: String, policy: EnterpriseNDAPolicy, fetchedAt: Date)?
    private let httpExecutor: CloudSyncHTTPExecutor

    init(
        backend: ScriptSyncBackend = .localOnly,
        endpointOrigin: String = CloudSyncEndpointValidator.defaultProductionOrigin,
        allowLoopbackForTesting: Bool = false,
        outbox: CloudSyncOfflineOutbox = CloudSyncOfflineOutbox(),
        ndaPolicy: EnterpriseNDAPolicy = .standardDefault,
        accessToken: String? = nil,
        tokenRefresher: (@Sendable () async throws -> String?)? = nil,
        httpExecutor: CloudSyncHTTPExecutor? = nil
    ) {
        self.backend = backend
        self.endpointOrigin = endpointOrigin
        self.allowLoopbackForTesting = allowLoopbackForTesting
        self.outbox = outbox
        self.ndaPolicy = ndaPolicy
        self.accessToken = accessToken.flatMap { Self.validatedAccessToken($0) }
        self.tokenRefresher = tokenRefresher
        self.httpExecutor = httpExecutor ?? Self.defaultHTTPExecutor
    }

    /// Validates an outbound Bearer access token (non-empty printable non-whitespace ASCII,
    /// zero CR/LF/control characters, bounded length).
    nonisolated static func validatedAccessToken(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= DanteCloudAuthSession.maxTokenBytes else {
            return nil
        }
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x21 || scalar.value >= 0x7F {
                return nil
            }
        }
        return raw
    }

    private nonisolated static let sharedNoRedirectDelegate = NoRedirectURLSessionDelegate()
    private nonisolated static let sharedEphemeralSession: URLSession = NoRedirectURLSessionDelegate.makeEphemeralSession(
        delegate: sharedNoRedirectDelegate
    )

    private nonisolated static let defaultHTTPExecutor: CloudSyncHTTPExecutor = { request in
        let (data, response) = try await sharedEphemeralSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw DanteCloudSyncError.invalidResponsePayload
        }
        return (data, httpResponse)
    }

    func updateBackend(_ newBackend: ScriptSyncBackend) {
        sessionEpoch &+= 1
        backend = newBackend
    }

    /// Validates and updates the active Bearer access token.
    /// - Rejects invalid non-nil tokens (CR/LF, control chars, whitespace, non-ASCII, oversized).
    /// - Increments `sessionEpoch` whenever `accessToken` changes so stale in-flight responses are discarded.
    /// - Pauses the outbox (`pausedSignedOut`) when set to `nil`.
    func updateAccessToken(_ token: String?) throws {
        guard let token else {
            if accessToken != nil {
                sessionEpoch &+= 1
            }
            accessToken = nil
            outbox.pauseSignedOut()
            return
        }

        guard let validated = Self.validatedAccessToken(token) else {
            throw DanteCloudSyncError.invalidAccessToken
        }

        if accessToken != validated {
            sessionEpoch &+= 1
            accessToken = validated
        }
        outbox.resumeAfterSignIn()
    }

    func updateNDAPolicy(_ policy: EnterpriseNDAPolicy) {
        ndaPolicy = policy
    }

    func updateTokenRefresher(_ refresher: (@Sendable () async throws -> String?)?) {
        tokenRefresher = refresher
    }

    /// Dispatches an authorized sync request and, on HTTP `401` when `tokenRefresher` is
    /// configured, refreshes the short-lived JWT once in place (validating the new token
    /// without bumping `sessionEpoch` for this active session) and retries the request once.
    private func executeAuthorizedRequestWithSingleRefreshRetry(
        _ initialRequest: URLRequest,
        sentToken: String,
        epoch: UInt64
    ) async throws -> (Data, HTTPURLResponse) {
        var request = initialRequest
        var (responseData, httpResponse) = try await httpExecutor(request)
        guard sessionEpoch == epoch else {
            throw DanteCloudSyncError.staleSessionResponse
        }

        if httpResponse.statusCode == 401, let refresher = tokenRefresher {
            let retryToken: String?
            if let currentToken = accessToken, currentToken != sentToken {
                retryToken = currentToken
            } else {
                let refreshedToken = try await refresher()
                guard sessionEpoch == epoch, outbox.state != .pausedSignedOut else {
                    throw DanteCloudSyncError.staleSessionResponse
                }
                if let refreshedToken {
                    guard let validatedToken = Self.validatedAccessToken(refreshedToken) else {
                        throw DanteCloudSyncError.invalidAccessToken
                    }
                    accessToken = validatedToken
                    retryToken = validatedToken
                } else {
                    retryToken = nil
                }
            }

            if let retryToken {
                request.setValue("Bearer \(retryToken)", forHTTPHeaderField: "Authorization")
                (responseData, httpResponse) = try await httpExecutor(request)
                guard sessionEpoch == epoch else {
                    throw DanteCloudSyncError.staleSessionResponse
                }
            }
        }

        return (responseData, httpResponse)
    }

    /// Fetches the authoritative organization security policy from `GET /v1/orgs/<orgID>/security`.
    /// - Validates `orgID` and endpoint origin via `CloudSyncEndpointValidator` (`INV-01`).
    /// - Caches the decoded `EnterpriseNDAPolicy` per org for `cacheTTL` seconds.
    /// - Fails closed to `enforceLocalOnlyMedia = true, allowHostedAI = false` whenever the
    ///   network is unreachable (or 5xx) and the cached org policy is missing or expired.
    @discardableResult
    func fetchOrganizationSecurityPolicy(
        orgID: String,
        accessToken tokenOverride: String? = nil,
        now: Date = Date(),
        cacheTTL: TimeInterval = DanteCloudSyncTransport.defaultOrgPolicyCacheTTL
    ) async throws -> EnterpriseNDAPolicy {
        guard CloudSyncEndpointValidator.isValidIdentifier(orgID) else {
            throw DanteCloudSyncError.invalidEndpoint
        }

        let resolvedToken: String
        if let tokenOverride {
            guard let validOverride = Self.validatedAccessToken(tokenOverride) else {
                throw DanteCloudSyncError.invalidAccessToken
            }
            resolvedToken = validOverride
        } else if let current = accessToken, let validCurrent = Self.validatedAccessToken(current) {
            resolvedToken = validCurrent
        } else {
            throw DanteCloudSyncError.missingAccessToken
        }

        guard let url = CloudSyncEndpointValidator.validatedSyncURL(
            origin: endpointOrigin,
            path: "/v1/orgs/\(orgID)/security",
            allowLoopbackForTesting: allowLoopbackForTesting
        ) else {
            throw DanteCloudSyncError.invalidEndpoint
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = 15
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("Bearer \(resolvedToken)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue(orgID, forHTTPHeaderField: "X-Dante-Org-ID")

        let epoch = sessionEpoch
        let responseData: Data
        let httpResponse: HTTPURLResponse
        do {
            if tokenOverride == nil {
                (responseData, httpResponse) = try await executeAuthorizedRequestWithSingleRefreshRetry(
                    urlRequest,
                    sentToken: resolvedToken,
                    epoch: epoch
                )
            } else {
                (responseData, httpResponse) = try await httpExecutor(urlRequest)
            }
        } catch let error as DanteCloudSyncError where error == .staleSessionResponse {
            throw error
        } catch {
            guard sessionEpoch == epoch else {
                throw DanteCloudSyncError.staleSessionResponse
            }
            return resolveOfflineOrgPolicy(orgID: orgID, now: now, cacheTTL: cacheTTL)
        }

        guard sessionEpoch == epoch else {
            throw DanteCloudSyncError.staleSessionResponse
        }

        if (500...599).contains(httpResponse.statusCode) {
            return resolveOfflineOrgPolicy(orgID: orgID, now: now, cacheTTL: cacheTTL)
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            throw DanteCloudSyncError.httpStatusError(httpResponse.statusCode)
        }

        let decoded: EnterpriseNDAPolicy
        do {
            decoded = try DanteCloudSyncCodec.makeDecoder().decode(EnterpriseNDAPolicy.self, from: responseData)
        } catch {
            throw DanteCloudSyncError.invalidResponsePayload
        }

        cachedOrgPolicy = (orgID: orgID, policy: decoded, fetchedAt: now)
        ndaPolicy = decoded
        return decoded
    }

    private func resolveOfflineOrgPolicy(
        orgID: String,
        now: Date,
        cacheTTL: TimeInterval
    ) -> EnterpriseNDAPolicy {
        if let cached = cachedOrgPolicy,
           cached.orgID == orgID,
           cacheTTL > 0,
           now.timeIntervalSince(cached.fetchedAt) < cacheTTL {
            ndaPolicy = cached.policy
            return cached.policy
        }

        let failClosed = EnterpriseNDAPolicy(
            orgID: orgID,
            enforceLocalOnlyMedia: true,
            allowHostedAI: false,
            orgName: (cachedOrgPolicy?.orgID == orgID) ? (cachedOrgPolicy?.policy.orgName ?? "") : "",
            policyHash: "fail-closed-policy-unreachable"
        )
        ndaPolicy = failClosed
        return failClosed
    }

    func hasActiveAccessToken() -> Bool {
        accessToken != nil
    }

    func enqueueMutation(_ mutation: CloudSyncRecordMutation) throws {
        try outbox.enqueue(mutation)
    }

    /// Executes one validated delta push (`POST /v1/sync`):
    /// 1. Ensures active backend is `.danteCloud(orgID:workspaceID:)` (never CloudKit split-brain).
    /// 2. Ensures outbox is not paused signed-out and an in-memory Bearer token exists.
    /// 3. Validates outbound URL via `CloudSyncEndpointValidator` (`INV-01`).
    /// 4. Enforces `CloudSyncSecretFirewall` (`INV-17`) and `EnterpriseNDAPolicy` BEFORE any I/O.
    /// 5. Sends `POST /v1/sync` (`PushRequest`), decodes `CloudSyncDeltaResponse` (`PushResponse`),
    ///    and applies acks + LWW server winners deterministically.
    func syncOnce(deviceID: String, maxBatchSize: Int = 50) async throws -> CloudSyncDeltaResponse {
        guard let scope = backend.danteWorkspaceScope,
              CloudSyncEndpointValidator.isValidIdentifier(scope.orgID),
              CloudSyncEndpointValidator.isValidIdentifier(scope.workspaceID) else {
            throw DanteCloudSyncError.backendNotDanteCloud
        }

        if outbox.state == .pausedSignedOut {
            throw DanteCloudSyncError.syncPausedSignedOut
        }

        guard let token = accessToken, !token.isEmpty else {
            throw DanteCloudSyncError.missingAccessToken
        }

        guard let url = CloudSyncEndpointValidator.validatedSyncURL(
            origin: endpointOrigin,
            path: CloudSyncEndpointValidator.defaultSyncPath,
            allowLoopbackForTesting: allowLoopbackForTesting
        ) else {
            throw DanteCloudSyncError.invalidEndpoint
        }

        let (deltaRequest, sentIdempotencyKeys) = try outbox.makeDeltaRequest(
            deviceID: deviceID,
            ndaPolicy: ndaPolicy,
            maxBatchSize: maxBatchSize
        )

        let bodyData = try DanteCloudSyncCodec.makeEncoder().encode(deltaRequest)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = bodyData
        urlRequest.timeoutInterval = 20
        urlRequest.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue(scope.orgID, forHTTPHeaderField: "X-Dante-Org-ID")
        urlRequest.setValue(scope.workspaceID, forHTTPHeaderField: "X-Dante-Workspace-ID")

        let epoch = sessionEpoch
        let (responseData, httpResponse) = try await executeAuthorizedRequestWithSingleRefreshRetry(
            urlRequest,
            sentToken: token,
            epoch: epoch
        )
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw DanteCloudSyncError.httpStatusError(httpResponse.statusCode)
        }

        let decoded: CloudSyncDeltaResponse
        do {
            decoded = try DanteCloudSyncCodec.makeDecoder().decode(CloudSyncDeltaResponse.self, from: responseData)
        } catch {
            throw DanteCloudSyncError.invalidResponsePayload
        }

        outbox.markAcked(
            recordIDs: Set(decoded.savedIDs),
            ackedIdempotencyKeys: sentIdempotencyKeys,
            latestRevisionSeq: decoded.nextRevisionSeq
        )
        _ = outbox.applyServerWinners(decoded.serverWinners)
        return decoded
    }

    /// Executes one validated delta pull (`GET /v1/sync?since=<lastSyncedRevisionSeq>&limit=<limit>`).
    func pullChanges(limit: Int = 500) async throws -> CloudSyncPullResponse {
        guard let scope = backend.danteWorkspaceScope,
              CloudSyncEndpointValidator.isValidIdentifier(scope.orgID),
              CloudSyncEndpointValidator.isValidIdentifier(scope.workspaceID) else {
            throw DanteCloudSyncError.backendNotDanteCloud
        }

        if outbox.state == .pausedSignedOut {
            throw DanteCloudSyncError.syncPausedSignedOut
        }

        guard let token = accessToken, !token.isEmpty else {
            throw DanteCloudSyncError.missingAccessToken
        }

        let clampedLimit = max(1, min(limit, 1000))
        guard let url = CloudSyncEndpointValidator.validatedSyncURL(
            origin: endpointOrigin,
            path: CloudSyncEndpointValidator.defaultSyncPath,
            queryItems: [
                URLQueryItem(name: "since", value: String(outbox.lastSyncedRevisionSeq)),
                URLQueryItem(name: "limit", value: String(clampedLimit))
            ],
            allowLoopbackForTesting: allowLoopbackForTesting
        ) else {
            throw DanteCloudSyncError.invalidEndpoint
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = 20
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue(scope.orgID, forHTTPHeaderField: "X-Dante-Org-ID")
        urlRequest.setValue(scope.workspaceID, forHTTPHeaderField: "X-Dante-Workspace-ID")

        let epoch = sessionEpoch
        let (responseData, httpResponse) = try await executeAuthorizedRequestWithSingleRefreshRetry(
            urlRequest,
            sentToken: token,
            epoch: epoch
        )
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw DanteCloudSyncError.httpStatusError(httpResponse.statusCode)
        }

        let decoded: CloudSyncPullResponse
        do {
            decoded = try DanteCloudSyncCodec.makeDecoder().decode(CloudSyncPullResponse.self, from: responseData)
        } catch {
            throw DanteCloudSyncError.invalidResponsePayload
        }

        _ = outbox.applyServerWinners(decoded.records)
        outbox.markAcked(recordIDs: [], latestRevisionSeq: decoded.nextRevisionSeq)
        return decoded
    }

    /// Signs out of Dante Cloud by clearing the in-memory auth token and pausing sync.
    /// NEVER deletes local scripts, `.dante` files, or linked Markdown files.
    @discardableResult
    func logout(preservePendingLocalDirtyQueue: Bool = true) -> CloudSyncLogoutDisposition {
        sessionEpoch &+= 1
        accessToken = nil
        cachedOrgPolicy = nil
        return outbox.clearSessionOnLogout(
            preservePendingLocalDirtyQueue: preservePendingLocalDirtyQueue
        )
    }
}
