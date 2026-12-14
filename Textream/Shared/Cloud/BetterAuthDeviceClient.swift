//
//  BetterAuthDeviceClient.swift
//  Dante for Creators
//
//  Pure Foundation RFC 8628 Better Auth Device Authorization wire client and
//  deterministic state machine for native macOS & iOS sign-in.
//  Creators receive a short 6-character user code and approve the device inside
//  `https://creators.usedante.app/app/security` without embedding web views or
//  custom URL-scheme token leaks.
//
//  Security invariants (INV-01, INV-17):
//  - Strictly pinned to `https://creators.usedante.app/api/auth/device/*` (port 443
//    or default only; exact `http://127.0.0.1` loopback override for tests only).
//  - Server-returned `verification_uri` values are verified against `creators.usedante.app`
//    to block open-redirect/phishing payloads.
//  - Access tokens are redacted in `CustomStringConvertible` / `CustomDebugStringConvertible`.
//
//  Strictly Foundation-only, `nonisolated`, `Sendable`, zero `@unchecked Sendable`,
//  zero test-environment branching (ADR-003, ADR-014).
//

import Foundation

// MARK: - 1. Strict Endpoint Validator (`INV-01`)

/// Validates Better Auth RFC 8628 Device Authorization endpoints strictly against
/// `https://creators.usedante.app/api/auth/device/*` (port 443 / default only).
nonisolated enum BetterAuthDeviceAuthEndpointValidator {
    nonisolated static let defaultOrigin = "https://creators.usedante.app"
    nonisolated static let allowedHost = "creators.usedante.app"
    nonisolated static let requiredDevicePathPrefix = "/api/auth/device/"
    nonisolated static let codeEndpointPath = "/api/auth/device/code"
    nonisolated static let tokenEndpointPath = "/api/auth/device/token"
    nonisolated static let signOutEndpointPath = "/api/auth/sign-out"
    nonisolated static let getSessionEndpointPath = "/api/auth/get-session"
    nonisolated static let jwtTokenEndpointPath = "/api/auth/token"

    /// Validates an allowed Better Auth session endpoint (`/api/auth/sign-out`,
    /// `/api/auth/get-session`, `/api/auth/token`) on the strictly pinned origin and returns
    /// both the target URL and canonical `Origin` header.
    nonisolated static func validatedAuthSessionEndpoint(
        origin: String = defaultOrigin,
        path: String,
        allowLoopbackForTesting: Bool = false
    ) -> (url: URL, originHeader: String)? {
        guard path == signOutEndpointPath
            || path == getSessionEndpointPath
            || path == jwtTokenEndpointPath else {
            return nil
        }
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty,
              !containsUnsafeURLTokens(trimmedOrigin),
              var components = URLComponents(string: trimmedOrigin),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            return nil
        }

        if !components.path.isEmpty && components.path != "/" {
            return nil
        }

        if scheme == "https" {
            guard host == allowedHost,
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

        let originHeader: String
        if let port = components.port,
           !((scheme == "https" && port == 443) || (scheme == "http" && port == 80)) {
            originHeader = "\(scheme)://\(host):\(port)"
        } else {
            originHeader = "\(scheme)://\(host)"
        }

        components.path = path
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { return nil }
        return (url: url, originHeader: originHeader)
    }

    /// Validates the Better Auth session sign-out endpoint (`POST /api/auth/sign-out`)
    /// on the strictly pinned origin and returns both the target URL and canonical `Origin` header.
    nonisolated static func validatedSignOutEndpoint(
        origin: String = defaultOrigin,
        allowLoopbackForTesting: Bool = false
    ) -> (url: URL, originHeader: String)? {
        validatedAuthSessionEndpoint(
            origin: origin,
            path: signOutEndpointPath,
            allowLoopbackForTesting: allowLoopbackForTesting
        )
    }

    /// Validates an endpoint URL under `https://creators.usedante.app/api/auth/device/*`.
    nonisolated static func validatedDeviceEndpointURL(
        origin: String = defaultOrigin,
        path: String,
        allowLoopbackForTesting: Bool = false
    ) -> URL? {
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty,
              !containsUnsafeURLTokens(trimmedOrigin),
              !containsUnsafeURLTokens(path),
              isAllowedDevicePath(path) else {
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

        if !components.path.isEmpty && components.path != "/" {
            return nil
        }

        if scheme == "https" {
            guard host == allowedHost,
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
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// Validates a full URL string pointing to `https://creators.usedante.app/api/auth/device/*`.
    nonisolated static func validatedDeviceURLString(
        _ rawURL: String,
        allowLoopbackForTesting: Bool = false
    ) -> URL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !containsUnsafeURLTokens(trimmed),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              isAllowedDevicePath(components.path) else {
            return nil
        }

        if scheme == "https" {
            guard host == allowedHost,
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

        return components.url
    }

    /// Validates a server-returned `verification_uri` or `verification_uri_complete`
    /// (e.g. `https://creators.usedante.app/app/security`) so a compromised response
    /// can never redirect creators to a phishing origin or arbitrary path.
    nonisolated static func validatedVerificationURI(
        _ rawURI: String,
        allowLoopbackForTesting: Bool = false
    ) -> URL? {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !containsUnsafeURLTokens(trimmed),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              components.user == nil,
              components.password == nil else {
            return nil
        }

        if scheme == "https" {
            guard host == allowedHost,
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

        let rawPath = components.percentEncodedPath
        guard isAllowedVerificationPath(rawPath) else {
            return nil
        }
        guard components.fragment == nil
            || (rawPath == "/app/security"
                && components.path == "/app/security"
                && components.fragment == "device-auth"
                && components.percentEncodedFragment == "device-auth") else {
            return nil
        }
        return components.url
    }

    private nonisolated static func isAllowedVerificationPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"),
              !path.hasPrefix("//"),
              !path.contains("?"),
              !path.contains("#") else {
            return false
        }
        let rawSegments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !rawSegments.isEmpty else { return false }

        var segments: [String] = []
        segments.reserveCapacity(rawSegments.count)
        for segment in rawSegments {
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
            segments.append(String(segment))
        }

        let allowedSegmentPaths: [[String]] = [
            ["app", "security"],
            ["handoff", "device"],
            ["device"],
            ["api", "auth", "device"]
        ]
        return allowedSegmentPaths.contains(segments)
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

    private nonisolated static func isAllowedDevicePath(_ path: String) -> Bool {
        guard path.hasPrefix(requiredDevicePathPrefix),
              !path.hasPrefix("//"),
              !path.contains("?"),
              !path.contains("#") else {
            return false
        }
        let remainder = String(path.dropFirst(requiredDevicePathPrefix.count))
        guard !remainder.isEmpty else { return false }
        let segments = remainder.split(separator: "/", omittingEmptySubsequences: false)
        for segment in segments {
            if segment.isEmpty || segment == "." || segment == ".." {
                return false
            }
            let valid = segment.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return (v >= 0x30 && v <= 0x39)
                    || (v >= 0x41 && v <= 0x5A)
                    || (v >= 0x61 && v <= 0x7A)
                    || v == 0x2D || v == 0x5F
            }
            if !valid {
                return false
            }
        }
        return true
    }
}

// MARK: - 2. RFC 8628 Wire DTOs

/// Response returned by `POST /api/auth/device/code` (RFC 8628 §3.2).
/// Redacts `deviceCode` in `CustomStringConvertible` / `CustomDebugStringConvertible` (`INV-17`).
nonisolated struct DeviceAuthCodeResponse: Codable, Equatable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let deviceCode: String
    let userCode: String
    let verificationURI: String
    let verificationURIComplete: String?
    let expiresIn: Int
    let interval: Int

    enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code"
        case userCode = "user_code"
        case verificationURI = "verification_uri"
        case verificationURIComplete = "verification_uri_complete"
        case expiresIn = "expires_in"
        case interval
    }

    nonisolated init(
        deviceCode: String,
        userCode: String,
        verificationURI: String,
        verificationURIComplete: String? = nil,
        expiresIn: Int,
        interval: Int = 5
    ) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verificationURI = verificationURI
        self.verificationURIComplete = verificationURIComplete
        self.expiresIn = max(1, expiresIn)
        self.interval = max(5, interval)
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.deviceCode = try container.decode(String.self, forKey: .deviceCode)
        self.userCode = try container.decode(String.self, forKey: .userCode)
        self.verificationURI = try container.decode(String.self, forKey: .verificationURI)
        self.verificationURIComplete = try container.decodeIfPresent(String.self, forKey: .verificationURIComplete)
        self.expiresIn = max(1, try container.decode(Int.self, forKey: .expiresIn))
        let rawInterval = try container.decodeIfPresent(Int.self, forKey: .interval) ?? 5
        self.interval = max(5, rawInterval)
    }

    /// Uppercase alphanumeric user code with dashes/spaces stripped (e.g. `"AB3-K9Q"` -> `"AB3K9Q"`).
    nonisolated var normalizedUserCode: String {
        userCode
            .uppercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    nonisolated var description: String {
        "DeviceAuthCodeResponse(deviceCode=<redacted>, userCode=\(userCode), verificationURI=\(verificationURI), verificationURIComplete=\(verificationURIComplete == nil ? "nil" : "<present>"), expiresIn=\(expiresIn), interval=\(interval))"
    }

    nonisolated var debugDescription: String {
        description
    }
}

nonisolated struct BetterAuthUserSummary: Codable, Equatable, Hashable, Sendable {
    let id: String
    let email: String
    let name: String?

    nonisolated init(id: String, email: String, name: String? = nil) {
        self.id = id
        self.email = email
        self.name = name
    }
}

/// Authorized session payload returned when the creator approves the device code in `/app/security`.
/// Conforms to `CustomStringConvertible` & `CustomDebugStringConvertible` with mandatory token
/// redaction so session secrets can never leak into logs (`INV-17`).
nonisolated struct BetterAuthSessionEnvelope: Codable, Equatable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let accessToken: String
    let refreshToken: String?
    let tokenType: String
    let expiresIn: Int?
    let refreshTokenExpiresIn: Int?
    let scope: String?
    let sessionID: String?
    let user: BetterAuthUserSummary?
    let orgID: String?
    let workspaceID: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case refreshTokenExpiresIn = "refresh_token_expires_in"
        case scope
        case sessionID = "session_id"
        case user
        case orgID = "org_id"
        case workspaceID = "workspace_id"
    }

    nonisolated init(
        accessToken: String,
        refreshToken: String? = nil,
        tokenType: String = "Bearer",
        expiresIn: Int? = nil,
        refreshTokenExpiresIn: Int? = nil,
        scope: String? = nil,
        sessionID: String? = nil,
        user: BetterAuthUserSummary? = nil,
        orgID: String? = nil,
        workspaceID: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.tokenType = tokenType
        self.expiresIn = expiresIn
        self.refreshTokenExpiresIn = refreshTokenExpiresIn
        self.scope = scope
        self.sessionID = sessionID
        self.user = user
        self.orgID = orgID
        self.workspaceID = workspaceID
    }

    nonisolated var description: String {
        let refreshDisplay = refreshToken == nil ? "nil" : "<redacted>"
        return "BetterAuthSessionEnvelope(tokenType=\(tokenType), accessToken=<redacted>, refreshToken=\(refreshDisplay), sessionID=\(sessionID ?? "nil"), orgID=\(orgID ?? "nil"), workspaceID=\(workspaceID ?? "nil"))"
    }

    nonisolated var debugDescription: String {
        description
    }
}

/// Outcome of a single RFC 8628 token-polling request to `POST /api/auth/device/token`.
nonisolated enum DeviceAuthPollResult: Equatable, Hashable, Sendable {
    case authorizationPending
    case slowDown(newIntervalSeconds: Int)
    case approved(BetterAuthSessionEnvelope)
    case accessDenied
    case expiredToken
    case failed(code: String, description: String?)
}

/// Errors produced by `BetterAuthDeviceAuthStateMachine` and `BetterAuthDeviceClient`.
nonisolated enum BetterAuthDeviceAuthError: Error, Equatable, Sendable {
    case invalidEndpoint
    case invalidVerificationURI
    case invalidDeviceCodeResponse
    case invalidClientID
    case staleSessionResponse
    case accessDenied
    case expiredToken
    case authorizationFailed(String)
    case maxPollAttemptsExceeded
    case httpStatusError(Int)
    case invalidResponsePayload
}

// MARK: - 3. Deterministic RFC 8628 State Machine

nonisolated enum BetterAuthDeviceAuthState: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case idle
    case awaitingUserApproval(
        deviceCode: String,
        userCode: String,
        verificationURI: URL,
        expiresAt: Date,
        pollIntervalSeconds: Int
    )
    case authorized(BetterAuthSessionEnvelope)
    case denied
    case expired
    case failed(String)

    nonisolated var activeDeviceCode: String? {
        if case .awaitingUserApproval(let deviceCode, _, _, _, _) = self {
            return deviceCode
        }
        return nil
    }

    nonisolated var description: String {
        switch self {
        case .idle:
            return "BetterAuthDeviceAuthState.idle"
        case .awaitingUserApproval(_, let userCode, let verificationURI, let expiresAt, let pollIntervalSeconds):
            return "BetterAuthDeviceAuthState.awaitingUserApproval(deviceCode=<redacted>, userCode=\(userCode), verificationURI=\(verificationURI.absoluteString), expiresAt=\(expiresAt), pollIntervalSeconds=\(pollIntervalSeconds))"
        case .authorized(let session):
            return "BetterAuthDeviceAuthState.authorized(\(session.description))"
        case .denied:
            return "BetterAuthDeviceAuthState.denied"
        case .expired:
            return "BetterAuthDeviceAuthState.expired"
        case .failed(let message):
            return "BetterAuthDeviceAuthState.failed(\(message))"
        }
    }

    nonisolated var debugDescription: String {
        description
    }
}

/// Pure, deterministic RFC 8628 device-authorization state machine.
nonisolated struct BetterAuthDeviceAuthStateMachine: Equatable, Sendable {
    nonisolated static let rfc8628SlowDownIncrementSeconds: Int = 5
    nonisolated static let minimumPollIntervalSeconds: Int = 5
    nonisolated static let maximumPollIntervalSeconds: Int = 60

    private(set) var state: BetterAuthDeviceAuthState

    nonisolated init(state: BetterAuthDeviceAuthState = .idle) {
        self.state = state
    }

    /// Transitions from `.idle` (or any prior terminal state) into `.awaitingUserApproval`
    /// after validating the server's `DeviceAuthCodeResponse`, `verification_uri`, and
    /// optional `verification_uri_complete`.
    @discardableResult
    nonisolated mutating func beginAuthorization(
        response: DeviceAuthCodeResponse,
        now: Date = Date(),
        allowLoopbackForTesting: Bool = false
    ) throws -> BetterAuthDeviceAuthState {
        let trimmedDeviceCode = response.deviceCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCode = response.normalizedUserCode
        guard !trimmedDeviceCode.isEmpty,
              normalizedCode.count >= 6,
              normalizedCode.count <= 12,
              response.expiresIn > 0 else {
            throw BetterAuthDeviceAuthError.invalidDeviceCodeResponse
        }

        guard let verifiedURL = BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
            response.verificationURI,
            allowLoopbackForTesting: allowLoopbackForTesting
        ) else {
            throw BetterAuthDeviceAuthError.invalidVerificationURI
        }

        if let completeURI = response.verificationURIComplete {
            guard BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                completeURI,
                allowLoopbackForTesting: allowLoopbackForTesting
            ) != nil else {
                throw BetterAuthDeviceAuthError.invalidVerificationURI
            }
        }

        let safeInterval = min(
            Self.maximumPollIntervalSeconds,
            max(Self.minimumPollIntervalSeconds, response.interval)
        )
        let expiresAt = now.addingTimeInterval(TimeInterval(response.expiresIn))
        let nextState = BetterAuthDeviceAuthState.awaitingUserApproval(
            deviceCode: trimmedDeviceCode,
            userCode: normalizedCode,
            verificationURI: verifiedURL,
            expiresAt: expiresAt,
            pollIntervalSeconds: safeInterval
        )
        state = nextState
        return nextState
    }

    /// Applies one RFC 8628 poll result and returns the next deterministic state.
    @discardableResult
    nonisolated mutating func applyPollResult(
        _ result: DeviceAuthPollResult,
        now: Date = Date()
    ) -> BetterAuthDeviceAuthState {
        guard case .awaitingUserApproval(
            let deviceCode,
            let userCode,
            let verificationURI,
            let expiresAt,
            let currentInterval
        ) = state else {
            return state
        }

        if now >= expiresAt {
            state = .expired
            return state
        }

        switch result {
        case .authorizationPending:
            return state

        case .slowDown(let suggestedInterval):
            let updatedInterval = min(
                Self.maximumPollIntervalSeconds,
                max(
                    currentInterval + Self.rfc8628SlowDownIncrementSeconds,
                    suggestedInterval
                )
            )
            state = .awaitingUserApproval(
                deviceCode: deviceCode,
                userCode: userCode,
                verificationURI: verificationURI,
                expiresAt: expiresAt,
                pollIntervalSeconds: updatedInterval
            )
            return state

        case .approved(let session):
            guard !session.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                state = .failed("empty_access_token")
                return state
            }
            state = .authorized(session)
            return state

        case .accessDenied:
            state = .denied
            return state

        case .expiredToken:
            state = .expired
            return state

        case .failed(let code, let description):
            let message = description.map { "\(code): \($0)" } ?? code
            state = .failed(message)
            return state
        }
    }

    nonisolated mutating func reset() {
        state = .idle
    }
}

// MARK: - 4. Pure Foundation Wire Client Actor

private nonisolated struct DeviceCodeWireRequest: Codable, Sendable {
    let clientID: String
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case scope
    }
}

private nonisolated struct DeviceTokenWireRequest: Codable, Sendable {
    let grantType: String
    let deviceCode: String
    let clientID: String

    enum CodingKeys: String, CodingKey {
        case grantType = "grant_type"
        case deviceCode = "device_code"
        case clientID = "client_id"
    }
}

private nonisolated struct DeviceOAuthErrorPayload: Codable, Sendable {
    let error: String
    let errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case error
        case errorDescription = "error_description"
    }
}

private nonisolated struct BetterAuthGetSessionWirePayload: Decodable, Sendable {
    struct UserDetail: Decodable, Sendable {
        let id: String?
        let email: String?
        let name: String?
    }

    struct SessionDetail: Decodable, Sendable {
        let id: String?
        let activeOrganizationID: String?
        let orgID: String?
        let expiresAt: String?

        enum CodingKeys: String, CodingKey {
            case id
            case activeOrganizationID = "activeOrganizationId"
            case activeOrganizationIDSnake = "active_organization_id"
            case orgID = "org_id"
            case expiresAt
            case expiresAtSnake = "expires_at"
        }

        nonisolated init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try container.decodeIfPresent(String.self, forKey: .id)
            self.activeOrganizationID =
                try container.decodeIfPresent(String.self, forKey: .activeOrganizationID)
                ?? container.decodeIfPresent(String.self, forKey: .activeOrganizationIDSnake)
            self.orgID = try container.decodeIfPresent(String.self, forKey: .orgID)
            self.expiresAt =
                try container.decodeIfPresent(String.self, forKey: .expiresAt)
                ?? container.decodeIfPresent(String.self, forKey: .expiresAtSnake)
        }
    }

    let user: UserDetail?
    let session: SessionDetail?
}

private nonisolated struct BetterAuthJWTTokenWirePayload: Decodable, Sendable {
    let token: String?
}

private nonisolated struct BetterAuthJWTExpirationClaim: Decodable, Sendable {
    let exp: Double
}

/// Injectable HTTP executor for `BetterAuthDeviceClient`.
typealias BetterAuthHTTPExecutor = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

/// Pure Foundation RFC 8628 Better Auth Device Authorization client for macOS & iOS native apps.
nonisolated actor BetterAuthDeviceClient {
    nonisolated static let rfc8628DeviceGrantType = "urn:ietf:params:oauth:grant-type:device_code"
    nonisolated static let defaultJWTLifetimeSeconds: Int = 900
    #if os(iOS)
    nonisolated static let defaultNativeClientID = "dante-ios"
    #else
    nonisolated static let defaultNativeClientID = "dante-macos"
    #endif

    private let origin: String
    private let allowLoopbackForTesting: Bool
    private let httpExecutor: BetterAuthHTTPExecutor
    private var sessionEpoch: UInt64 = 0
    private var inFlightRefresh: (id: UUID, refreshToken: String, task: Task<DanteCloudAuthSession, Error>)?
    private(set) var stateMachine: BetterAuthDeviceAuthStateMachine

    init(
        origin: String = BetterAuthDeviceAuthEndpointValidator.defaultOrigin,
        allowLoopbackForTesting: Bool = false,
        httpExecutor: BetterAuthHTTPExecutor? = nil
    ) {
        self.origin = origin
        self.allowLoopbackForTesting = allowLoopbackForTesting
        self.httpExecutor = httpExecutor ?? Self.defaultHTTPExecutor
        self.stateMachine = BetterAuthDeviceAuthStateMachine()
    }

    private nonisolated static let sharedNoRedirectDelegate = NoRedirectURLSessionDelegate()
    private nonisolated static let sharedEphemeralSession: URLSession = NoRedirectURLSessionDelegate.makeEphemeralSession(
        delegate: sharedNoRedirectDelegate
    )

    private nonisolated static let defaultHTTPExecutor: BetterAuthHTTPExecutor = { request in
        let (data, response) = try await sharedEphemeralSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw BetterAuthDeviceAuthError.invalidResponsePayload
        }
        return (data, httpResponse)
    }

    func currentState() -> BetterAuthDeviceAuthState {
        stateMachine.state
    }

    func reset() {
        sessionEpoch &+= 1
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        stateMachine.reset()
    }

    /// Pure-Foundation helper that base64url-decodes the middle payload segment of a 3-part JWS
    /// (`header.payload.signature`) and extracts the numeric Unix-seconds `exp` claim.
    nonisolated static func decodeJWTExpiration(from jwt: String) -> Date? {
        let trimmed = jwt.trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3,
              !segments[0].isEmpty,
              !segments[1].isEmpty,
              !segments[2].isEmpty else {
            return nil
        }

        let payloadSegment = String(segments[1])
        guard let payloadData = decodeBase64URL(payloadSegment),
              let claim = try? JSONDecoder().decode(BetterAuthJWTExpirationClaim.self, from: payloadData),
              claim.exp.isFinite,
              claim.exp > 0,
              claim.exp <= 253_402_300_799 else {
            return nil
        }
        return Date(timeIntervalSince1970: claim.exp)
    }

    private nonisolated static func decodeBase64URL(_ input: String) -> Data? {
        guard !input.isEmpty else { return nil }
        var seenPadding = false
        for scalar in input.unicodeScalars {
            let v = scalar.value
            if v == 0x3D { // '='
                seenPadding = true
                continue
            }
            if seenPadding {
                return nil
            }
            let valid = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D || v == 0x5F
            if !valid {
                return nil
            }
        }

        var base64 = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        switch base64.count % 4 {
        case 0:
            break
        case 2:
            base64.append("==")
        case 3:
            base64.append("=")
        default:
            return nil
        }
        return Data(base64Encoded: base64)
    }

    /// Exchanges a stored 7-day Better Auth opaque session `refreshToken` at `GET /api/auth/token`
    /// for a fresh short-lived JWT, coalescing concurrent callers via a single-flight in-progress task.
    func refreshAccessToken(
        session: DanteCloudAuthSession,
        now: Date = Date()
    ) async throws -> DanteCloudAuthSession {
        guard let rawRefreshToken = session.refreshToken else {
            throw BetterAuthDeviceAuthError.expiredToken
        }
        let trimmedRefreshToken = rawRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidHeaderToken(trimmedRefreshToken) else {
            throw BetterAuthDeviceAuthError.expiredToken
        }
        if let refreshExpiresAt = session.refreshTokenExpiresAt, now >= refreshExpiresAt {
            throw BetterAuthDeviceAuthError.expiredToken
        }

        guard let jwtEndpoint = BetterAuthDeviceAuthEndpointValidator.validatedAuthSessionEndpoint(
            origin: origin,
            path: BetterAuthDeviceAuthEndpointValidator.jwtTokenEndpointPath,
            allowLoopbackForTesting: allowLoopbackForTesting
        ) else {
            throw BetterAuthDeviceAuthError.invalidEndpoint
        }

        if let existing = inFlightRefresh, existing.refreshToken == trimmedRefreshToken {
            return try await existing.task.value
        }

        let refreshID = UUID()
        let executor = httpExecutor
        let task = Task<DanteCloudAuthSession, Error> {
            var request = URLRequest(url: jwtEndpoint.url)
            request.httpMethod = "GET"
            request.timeoutInterval = 15
            request.setValue("Bearer \(trimmedRefreshToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(jwtEndpoint.originHeader, forHTTPHeaderField: "Origin")

            let (data, response) = try await executor(request)
            if response.statusCode == 401 || response.statusCode == 403 {
                throw BetterAuthDeviceAuthError.expiredToken
            }
            guard (200..<300).contains(response.statusCode) else {
                throw BetterAuthDeviceAuthError.httpStatusError(response.statusCode)
            }
            guard let jwtPayload = try? JSONDecoder().decode(BetterAuthJWTTokenWirePayload.self, from: data),
                  let rawJWT = jwtPayload.token,
                  Self.isValidHeaderToken(rawJWT) else {
                throw BetterAuthDeviceAuthError.invalidResponsePayload
            }

            let resolvedExpiresAt: Date
            if let jwtExp = Self.decodeJWTExpiration(from: rawJWT) {
                resolvedExpiresAt = jwtExp
            } else {
                resolvedExpiresAt = now.addingTimeInterval(TimeInterval(Self.defaultJWTLifetimeSeconds))
            }

            return try DanteCloudAuthSession(
                accessToken: rawJWT,
                refreshToken: trimmedRefreshToken,
                userEmail: session.userEmail,
                orgID: session.orgID,
                expiresAt: resolvedExpiresAt,
                refreshTokenExpiresAt: session.refreshTokenExpiresAt
            ).validated()
        }

        inFlightRefresh = (id: refreshID, refreshToken: trimmedRefreshToken, task: task)
        defer {
            if inFlightRefresh?.id == refreshID {
                inFlightRefresh = nil
            }
        }
        return try await task.value
    }

    /// Best-effort server-side Better Auth session revocation via `POST /api/auth/sign-out`.
    /// Ignores network/HTTP errors gracefully so local Keychain clearing always succeeds offline.
    func signOut(accessToken: String) async {
        let trimmedToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty,
              trimmedToken.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value < 0x7F }) else {
            return
        }

        guard let target = BetterAuthDeviceAuthEndpointValidator.validatedSignOutEndpoint(
            origin: origin,
            allowLoopbackForTesting: allowLoopbackForTesting
        ) else {
            return
        }

        var request = URLRequest(url: target.url)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.timeoutInterval = 10
        request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(target.originHeader, forHTTPHeaderField: "Origin")

        _ = try? await httpExecutor(request)
    }

    /// Hydrates a Better Auth opaque session token by calling:
    /// 1. `GET /api/auth/get-session` (`Authorization: Bearer <opaqueToken>`) to populate
    ///    `user.email`, `session.activeOrganizationId`, and `session.id`.
    /// 2. `GET /api/auth/token` (`Authorization: Bearer <opaqueToken>`) to exchange for a
    ///    short-lived ES256/EdDSA JWT accepted by Go `dante-api` (falling back gracefully to
    ///    the opaque token when `/api/auth/token` is unavailable or returns a non-JWT payload).
    func hydrateSession(
        opaqueToken: String,
        baseEnvelope: BetterAuthSessionEnvelope? = nil,
        now: Date = Date()
    ) async -> BetterAuthSessionEnvelope {
        let trimmedToken = opaqueToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackEnvelope = baseEnvelope ?? BetterAuthSessionEnvelope(accessToken: trimmedToken)
        guard Self.isValidHeaderToken(trimmedToken) else {
            return fallbackEnvelope
        }

        var resolvedUser = fallbackEnvelope.user
        var resolvedOrgID = fallbackEnvelope.orgID
        var resolvedSessionID = fallbackEnvelope.sessionID
        var opaqueSessionExpiresIn = fallbackEnvelope.expiresIn
        var resolvedExpiresIn = fallbackEnvelope.expiresIn
        var resolvedRefreshTokenExpiresIn = fallbackEnvelope.refreshTokenExpiresIn

        if let sessionEndpoint = BetterAuthDeviceAuthEndpointValidator.validatedAuthSessionEndpoint(
            origin: origin,
            path: BetterAuthDeviceAuthEndpointValidator.getSessionEndpointPath,
            allowLoopbackForTesting: allowLoopbackForTesting
        ) {
            var request = URLRequest(url: sessionEndpoint.url)
            request.httpMethod = "GET"
            request.timeoutInterval = 10
            request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")

            if let (data, response) = try? await httpExecutor(request),
               (200..<300).contains(response.statusCode),
               let hydrated = try? JSONDecoder().decode(BetterAuthGetSessionWirePayload.self, from: data) {
                if let userDetail = hydrated.user,
                   let rawEmail = userDetail.email?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !rawEmail.isEmpty {
                    let userID = userDetail.id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? resolvedUser?.id ?? ""
                    let userName = userDetail.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                    resolvedUser = BetterAuthUserSummary(
                        id: userID,
                        email: rawEmail,
                        name: (userName?.isEmpty == false) ? userName : resolvedUser?.name
                    )
                }
                if let rawOrg = hydrated.session?.activeOrganizationID ?? hydrated.session?.orgID {
                    let cleanOrg = rawOrg.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanOrg.isEmpty {
                        resolvedOrgID = cleanOrg
                    }
                }
                if let rawSessionID = hydrated.session?.id?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !rawSessionID.isEmpty {
                    resolvedSessionID = rawSessionID
                }
                if opaqueSessionExpiresIn == nil,
                   let rawExpiresAt = hydrated.session?.expiresAt,
                   let parsedExpiry = Self.parseISO8601Date(rawExpiresAt) {
                    let delta = Int(parsedExpiry.timeIntervalSince(now).rounded(.down))
                    if delta > 0 {
                        opaqueSessionExpiresIn = delta
                        resolvedExpiresIn = delta
                    }
                }
            }
        }

        var resolvedAccessToken = trimmedToken
        var resolvedRefreshToken = fallbackEnvelope.refreshToken
        if let jwtEndpoint = BetterAuthDeviceAuthEndpointValidator.validatedAuthSessionEndpoint(
            origin: origin,
            path: BetterAuthDeviceAuthEndpointValidator.jwtTokenEndpointPath,
            allowLoopbackForTesting: allowLoopbackForTesting
        ) {
            var request = URLRequest(url: jwtEndpoint.url)
            request.httpMethod = "GET"
            request.timeoutInterval = 10
            request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(jwtEndpoint.originHeader, forHTTPHeaderField: "Origin")

            if let (data, response) = try? await httpExecutor(request),
               (200..<300).contains(response.statusCode),
               let jwtPayload = try? JSONDecoder().decode(BetterAuthJWTTokenWirePayload.self, from: data),
               let rawJWT = jwtPayload.token,
               Self.isValidHeaderToken(rawJWT) {
                resolvedAccessToken = rawJWT
                if rawJWT != trimmedToken {
                    resolvedRefreshToken = trimmedToken
                    if let opaqueTTL = opaqueSessionExpiresIn, opaqueTTL > 0 {
                        resolvedRefreshTokenExpiresIn = opaqueTTL
                    }
                }
                if let jwtExp = Self.decodeJWTExpiration(from: rawJWT) {
                    let rawSeconds = jwtExp.timeIntervalSince(now)
                    let clampedSeconds = min(Double(Int.max / 2), max(1.0, rawSeconds))
                    resolvedExpiresIn = max(1, Int(clampedSeconds))
                } else {
                    resolvedExpiresIn = Self.defaultJWTLifetimeSeconds
                }
            }
        }

        return BetterAuthSessionEnvelope(
            accessToken: resolvedAccessToken,
            refreshToken: resolvedRefreshToken,
            tokenType: fallbackEnvelope.tokenType,
            expiresIn: resolvedExpiresIn,
            refreshTokenExpiresIn: resolvedRefreshTokenExpiresIn,
            scope: fallbackEnvelope.scope,
            sessionID: resolvedSessionID,
            user: resolvedUser,
            orgID: resolvedOrgID,
            workspaceID: fallbackEnvelope.workspaceID
        )
    }

    private nonisolated static func isValidHeaderToken(_ token: String) -> Bool {
        guard !token.isEmpty, token.utf8.count <= DanteCloudAuthSession.maxTokenBytes else {
            return false
        }
        return token.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value < 0x7F }
    }

    private nonisolated static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    /// Requests a new RFC 8628 device code + 6-character user code from
    /// `POST https://creators.usedante.app/api/auth/device/code`.
    func requestDeviceCode(
        clientID: String = defaultNativeClientID,
        scope: String? = "studio:sync studio:director",
        now: Date = Date()
    ) async throws -> DeviceAuthCodeResponse {
        let trimmedClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClientID.isEmpty, trimmedClientID.count <= 64 else {
            throw BetterAuthDeviceAuthError.invalidClientID
        }

        guard let url = BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
            origin: origin,
            path: BetterAuthDeviceAuthEndpointValidator.codeEndpointPath,
            allowLoopbackForTesting: allowLoopbackForTesting
        ) else {
            throw BetterAuthDeviceAuthError.invalidEndpoint
        }

        let payload = DeviceCodeWireRequest(clientID: trimmedClientID, scope: scope)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(payload)
        request.timeoutInterval = 15
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        sessionEpoch &+= 1
        let epoch = sessionEpoch

        let (data, response) = try await httpExecutor(request)
        guard sessionEpoch == epoch else {
            throw BetterAuthDeviceAuthError.staleSessionResponse
        }
        guard (200..<300).contains(response.statusCode) else {
            throw BetterAuthDeviceAuthError.httpStatusError(response.statusCode)
        }

        let decoded: DeviceAuthCodeResponse
        do {
            decoded = try JSONDecoder().decode(DeviceAuthCodeResponse.self, from: data)
        } catch {
            throw BetterAuthDeviceAuthError.invalidResponsePayload
        }

        try stateMachine.beginAuthorization(
            response: decoded,
            now: now,
            allowLoopbackForTesting: allowLoopbackForTesting
        )
        return decoded
    }

    /// Polls `POST https://creators.usedante.app/api/auth/device/token` once for the active
    /// `device_code` and advances the RFC 8628 state machine.
    func pollTokenOnce(
        deviceCode: String,
        clientID: String = defaultNativeClientID,
        now: Date = Date()
    ) async throws -> DeviceAuthPollResult {
        let trimmedDeviceCode = deviceCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDeviceCode.isEmpty else {
            throw BetterAuthDeviceAuthError.invalidDeviceCodeResponse
        }
        guard !trimmedClientID.isEmpty, trimmedClientID.count <= 64 else {
            throw BetterAuthDeviceAuthError.invalidClientID
        }

        guard let url = BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
            origin: origin,
            path: BetterAuthDeviceAuthEndpointValidator.tokenEndpointPath,
            allowLoopbackForTesting: allowLoopbackForTesting
        ) else {
            throw BetterAuthDeviceAuthError.invalidEndpoint
        }

        let epoch = sessionEpoch
        let activeDeviceCode = stateMachine.state.activeDeviceCode
        if let activeDeviceCode, activeDeviceCode != trimmedDeviceCode {
            throw BetterAuthDeviceAuthError.staleSessionResponse
        }

        let payload = DeviceTokenWireRequest(
            grantType: Self.rfc8628DeviceGrantType,
            deviceCode: trimmedDeviceCode,
            clientID: trimmedClientID
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(payload)
        request.timeoutInterval = 15
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await httpExecutor(request)
        guard sessionEpoch == epoch,
              stateMachine.state.activeDeviceCode == activeDeviceCode else {
            throw BetterAuthDeviceAuthError.staleSessionResponse
        }

        let currentInterval: Int
        if case .awaitingUserApproval(_, _, _, _, let interval) = stateMachine.state {
            currentInterval = interval
        } else {
            currentInterval = BetterAuthDeviceAuthStateMachine.minimumPollIntervalSeconds
        }

        let rawPollResult = try Self.parseTokenPollResponse(
            statusCode: response.statusCode,
            data: data,
            currentIntervalSeconds: currentInterval,
            responseHeaders: response.allHeaderFields
        )
        let pollResult: DeviceAuthPollResult
        if case .approved(let rawSession) = rawPollResult {
            let hydrated = await hydrateSession(
                opaqueToken: rawSession.accessToken,
                baseEnvelope: rawSession,
                now: now
            )
            guard sessionEpoch == epoch,
                  stateMachine.state.activeDeviceCode == activeDeviceCode else {
                throw BetterAuthDeviceAuthError.staleSessionResponse
            }
            pollResult = .approved(hydrated)
        } else {
            pollResult = rawPollResult
        }
        stateMachine.applyPollResult(pollResult, now: now)
        return pollResult
    }

    /// Cooperatively polls until the active device code is approved, denied, expired, cancelled,
    /// or `maxAttempts` is reached. Honors `Task.isCancelled`, deadline expiry, session epoch
    /// invalidation, an initial poll delay (defaulting to `pollIntervalSeconds` in production),
    /// and a 60-second upper cap on RFC 8628 `slow_down` backoff.
    func pollUntilAuthorized(
        clientID: String = defaultNativeClientID,
        maxAttempts: Int = 120,
        initialPollDelaySeconds: TimeInterval? = nil,
        nowProvider: @Sendable () -> Date = { Date() },
        sleepImpl: @Sendable (TimeInterval) async throws -> Void = { seconds in
            let nanos = UInt64(max(0, seconds) * 1_000_000_000)
            try await Task.sleep(nanoseconds: nanos)
        }
    ) async throws -> BetterAuthSessionEnvelope {
        let boundedAttempts = max(1, maxAttempts)
        for attempt in 0..<boundedAttempts {
            if Task.isCancelled {
                throw CancellationError()
            }

            guard case .awaitingUserApproval(
                let deviceCode,
                _,
                _,
                let expiresAt,
                let pollIntervalSeconds
            ) = stateMachine.state else {
                switch stateMachine.state {
                case .authorized(let session):
                    return session
                case .denied:
                    throw BetterAuthDeviceAuthError.accessDenied
                case .expired:
                    throw BetterAuthDeviceAuthError.expiredToken
                case .failed(let reason):
                    throw BetterAuthDeviceAuthError.authorizationFailed(reason)
                case .idle, .awaitingUserApproval:
                    throw BetterAuthDeviceAuthError.invalidDeviceCodeResponse
                }
            }

            let now = nowProvider()
            if now >= expiresAt {
                stateMachine.applyPollResult(.expiredToken, now: now)
                throw BetterAuthDeviceAuthError.expiredToken
            }

            let cappedInterval = TimeInterval(
                min(
                    BetterAuthDeviceAuthStateMachine.maximumPollIntervalSeconds,
                    max(BetterAuthDeviceAuthStateMachine.minimumPollIntervalSeconds, pollIntervalSeconds)
                )
            )
            let delaySeconds: TimeInterval
            if attempt == 0 {
                if let explicitInitial = initialPollDelaySeconds {
                    delaySeconds = min(
                        TimeInterval(BetterAuthDeviceAuthStateMachine.maximumPollIntervalSeconds),
                        max(0, explicitInitial)
                    )
                } else {
                    delaySeconds = cappedInterval
                }
            } else {
                delaySeconds = cappedInterval
            }

            if delaySeconds > 0 {
                let remaining = expiresAt.timeIntervalSince(now)
                if remaining <= 0 {
                    stateMachine.applyPollResult(.expiredToken, now: now)
                    throw BetterAuthDeviceAuthError.expiredToken
                }
                let sleepDuration = min(delaySeconds, remaining)
                let epochBeforeSleep = sessionEpoch
                try await sleepImpl(sleepDuration)
                if Task.isCancelled {
                    throw CancellationError()
                }
                guard sessionEpoch == epochBeforeSleep,
                      stateMachine.state.activeDeviceCode == deviceCode else {
                    throw BetterAuthDeviceAuthError.staleSessionResponse
                }
            }

            let pollNow = nowProvider()
            if pollNow >= expiresAt {
                stateMachine.applyPollResult(.expiredToken, now: pollNow)
                throw BetterAuthDeviceAuthError.expiredToken
            }

            let result = try await pollTokenOnce(
                deviceCode: deviceCode,
                clientID: clientID,
                now: pollNow
            )
            switch result {
            case .approved(let session):
                return session
            case .authorizationPending, .slowDown:
                continue
            case .accessDenied:
                throw BetterAuthDeviceAuthError.accessDenied
            case .expiredToken:
                throw BetterAuthDeviceAuthError.expiredToken
            case .failed(let code, let description):
                let detail = description.map { "\(code): \($0)" } ?? code
                throw BetterAuthDeviceAuthError.authorizationFailed(detail)
            }
        }
        throw BetterAuthDeviceAuthError.maxPollAttemptsExceeded
    }

    /// Pure RFC 8628 response parser mapping HTTP 200 session envelopes, HTTP 429 rate-limit
    /// responses (with or without OAuth error JSON, honoring `X-Retry-After` / `Retry-After`
    /// clamped to `1...60`s), and HTTP 400 OAuth error codes (`authorization_pending`,
    /// `slow_down`, `access_denied`, `expired_token`).
    nonisolated static func parseTokenPollResponse(
        statusCode: Int,
        data: Data,
        currentIntervalSeconds: Int,
        responseHeaders: [AnyHashable: Any] = [:]
    ) throws -> DeviceAuthPollResult {
        if (200..<300).contains(statusCode) {
            guard let session = try? JSONDecoder().decode(BetterAuthSessionEnvelope.self, from: data),
                  !session.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw BetterAuthDeviceAuthError.invalidResponsePayload
            }
            return .approved(session)
        }

        if statusCode == 429 {
            if let retryAfter = parseRetryAfterSeconds(from: responseHeaders) {
                return .slowDown(newIntervalSeconds: retryAfter)
            }
            let fallbackInterval = min(
                BetterAuthDeviceAuthStateMachine.maximumPollIntervalSeconds,
                max(
                    BetterAuthDeviceAuthStateMachine.minimumPollIntervalSeconds,
                    currentIntervalSeconds
                ) + BetterAuthDeviceAuthStateMachine.rfc8628SlowDownIncrementSeconds
            )
            return .slowDown(newIntervalSeconds: fallbackInterval)
        }

        if statusCode == 400 || statusCode == 401 || statusCode == 403 {
            if let oauthError = try? JSONDecoder().decode(DeviceOAuthErrorPayload.self, from: data) {
                switch oauthError.error {
                case "authorization_pending":
                    return .authorizationPending
                case "slow_down":
                    let nextInterval = min(
                        BetterAuthDeviceAuthStateMachine.maximumPollIntervalSeconds,
                        max(
                            BetterAuthDeviceAuthStateMachine.minimumPollIntervalSeconds,
                            currentIntervalSeconds
                        ) + BetterAuthDeviceAuthStateMachine.rfc8628SlowDownIncrementSeconds
                    )
                    return .slowDown(newIntervalSeconds: nextInterval)
                case "access_denied":
                    return .accessDenied
                case "expired_token":
                    return .expiredToken
                default:
                    return .failed(code: oauthError.error, description: oauthError.errorDescription)
                }
            }
        }

        throw BetterAuthDeviceAuthError.httpStatusError(statusCode)
    }

    private nonisolated static func parseRetryAfterSeconds(from headers: [AnyHashable: Any]) -> Int? {
        var xRetryAfterRaw: String?
        var retryAfterRaw: String?
        for (rawKey, rawValue) in headers {
            guard let keyString = rawKey as? String else { continue }
            let lowerKey = keyString.lowercased()
            let stringValue: String?
            if let str = rawValue as? String {
                stringValue = str
            } else if let num = rawValue as? NSNumber {
                stringValue = num.stringValue
            } else {
                stringValue = nil
            }
            guard let value = stringValue else { continue }
            if lowerKey == "x-retry-after" {
                xRetryAfterRaw = value
            } else if lowerKey == "retry-after" {
                retryAfterRaw = value
            }
        }

        guard let candidate = xRetryAfterRaw ?? retryAfterRaw else {
            return nil
        }
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Double(trimmed), parsed.isFinite, parsed > 0 else {
            return nil
        }
        let roundedUp = Int(parsed.rounded(.up))
        return max(1, min(BetterAuthDeviceAuthStateMachine.maximumPollIntervalSeconds, roundedUp))
    }
}
