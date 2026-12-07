//
//  GeminiTransport.swift
//  Dante for Creators
//
//  Hardened dual-transport networking layer for Gemini API:
//  - `BYOKGeminiTransport`: pinned to `https://generativelanguage.googleapis.com`
//    with Apple Keychain `x-goog-api-key` header (never query string).
//  - `HostedProxyGeminiTransport`: validated HTTPS hosted backend proxy with
//    Bearer token + optional client attestation header.
//  - Ephemeral cookieless URLSession, strict redirect blocking, streaming byte caps,
//    full Swift Task cancellation, bounded 429/503 retry, zero `@unchecked Sendable`.
//

import Foundation
import os

// MARK: - Transport Protocol & Wire Types

nonisolated struct GeminiTransportRequest: Equatable, Sendable {
    static let defaultMaxJSONBytes = 4 * 1024 * 1024       // 4 MB
    static let defaultMaxImageBytes = 32 * 1024 * 1024     // 32 MB
    static let defaultTimeoutSeconds: TimeInterval = 45

    let method: String
    let path: String
    let queryItems: [URLQueryItem]
    let headers: [String: String]
    let body: Data?
    let maxResponseBytes: Int
    let timeoutSeconds: TimeInterval

    nonisolated init(
        method: String = "POST",
        path: String,
        queryItems: [URLQueryItem] = [],
        headers: [String: String] = [:],
        body: Data? = nil,
        maxResponseBytes: Int = GeminiTransportRequest.defaultMaxJSONBytes,
        timeoutSeconds: TimeInterval = GeminiTransportRequest.defaultTimeoutSeconds
    ) {
        self.method = method
        self.path = path
        self.queryItems = queryItems
        self.headers = headers
        self.body = body
        self.maxResponseBytes = max(1024, maxResponseBytes)
        self.timeoutSeconds = max(5, min(180, timeoutSeconds))
    }
}

nonisolated struct GeminiTransportResponse: Equatable, Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data
    let latencyMilliseconds: Int

    nonisolated func headerValue(forCaseInsensitiveName name: String) -> String? {
        let lower = name.lowercased()
        for (k, v) in headers where k.lowercased() == lower {
            return v
        }
        return nil
    }
}

nonisolated protocol GeminiTransport: Sendable {
    var providerMode: GeminiProviderMode { get }
    func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse
}

nonisolated protocol GeminiAttestationProviding: Sendable {
    func attestationHeaderValue(for requestBodyHashHex: String) async -> String?
}

nonisolated struct NoOpGeminiAttestationProvider: GeminiAttestationProviding {
    nonisolated init() {}
    nonisolated func attestationHeaderValue(for requestBodyHashHex: String) async -> String? {
        nil
    }
}

// MARK: - Hardened Ephemeral URLSession Delegate (Zero `@unchecked Sendable`)

nonisolated final class HardenedGeminiURLSessionDelegate: NSObject, URLSessionDataDelegate, Sendable {
    private nonisolated struct State: Sendable {
        var receivedData = Data()
        var httpResponse: HTTPURLResponse?
        var terminalError: GeminiAPIError?
        var continuation: CheckedContinuation<GeminiTransportResponse, Error>?
        var activeTask: URLSessionDataTask?
        var isCancelled = false
        var hasCompleted = false
        var startedAt: Date = Date()
    }

    private let maxResponseBytes: Int
    private let expectedHost: String
    private let knownSecrets: [String]
    private let enforcePublicRemoteAddress: Bool
    private let state: OSAllocatedUnfairLock<State>

    nonisolated init(
        maxResponseBytes: Int,
        expectedHost: String,
        knownSecrets: [String] = [],
        enforcePublicRemoteAddress: Bool = false
    ) {
        self.maxResponseBytes = max(1024, maxResponseBytes)
        self.expectedHost = expectedHost.lowercased()
        self.knownSecrets = knownSecrets
        self.enforcePublicRemoteAddress = enforcePublicRemoteAddress
        self.state = OSAllocatedUnfairLock(initialState: State())
        super.init()
    }

    nonisolated static func makeEphemeralConfiguration(timeoutSeconds: TimeInterval) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds + 15
        config.waitsForConnectivity = false
        return config
    }

    nonisolated func perform(request: URLRequest, session: URLSession) async throws -> GeminiTransportResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let taskToResume: URLSessionDataTask? = state.withLock { s in
                    if s.isCancelled || s.hasCompleted {
                        s.hasCompleted = true
                        return nil
                    }
                    s.startedAt = Date()
                    s.continuation = continuation
                    let task = session.dataTask(with: request)
                    s.activeTask = task
                    return task
                }
                if let taskToResume {
                    taskToResume.resume()
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let (taskToCancel, contToResume): (URLSessionDataTask?, CheckedContinuation<GeminiTransportResponse, Error>?) = state.withLock { s in
                s.isCancelled = true
                let active = s.activeTask
                if !s.hasCompleted, active == nil, let pending = s.continuation {
                    s.hasCompleted = true
                    s.continuation = nil
                    return (nil, pending)
                }
                return (active, nil)
            }
            taskToCancel?.cancel()
            contToResume?.resume(throwing: CancellationError())
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        state.withLock { s in
            if s.terminalError == nil {
                s.terminalError = .redirectBlocked
            }
        }
        completionHandler(nil)
        task.cancel()
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let challengeHost = challenge.protectionSpace.host.lowercased()
        let normalizedChallengeHost = challengeHost.hasSuffix(".") ? String(challengeHost.dropLast()) : challengeHost
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           normalizedChallengeHost == expectedHost {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        guard enforcePublicRemoteAddress else { return }
        for metric in metrics.transactionMetrics {
            if let remoteAddress = metric.remoteAddress, !remoteAddress.isEmpty {
                if !GeminiProxyEndpointValidator.isPublicIPAddress(remoteAddress) {
                    state.withLock { s in
                        if s.terminalError == nil {
                            s.terminalError = .invalidEndpoint(
                                "Hosted proxy resolved to a private or loopback network address."
                            )
                        }
                    }
                    break
                }
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            state.withLock { s in
                if s.terminalError == nil {
                    s.terminalError = .invalidResponse("Non-HTTP response received.")
                }
            }
            completionHandler(.cancel)
            return
        }

        if (300...399).contains(http.statusCode) {
            state.withLock { s in
                if s.terminalError == nil {
                    s.terminalError = .redirectBlocked
                }
            }
            completionHandler(.cancel)
            return
        }

        if let rawURLHost = http.url?.host?.lowercased() {
            let urlHost = rawURLHost.hasSuffix(".") ? String(rawURLHost.dropLast()) : rawURLHost
            if urlHost != expectedHost {
                state.withLock { s in
                    if s.terminalError == nil {
                        s.terminalError = .redirectBlocked
                    }
                }
                completionHandler(.cancel)
                return
            }
        }

        let expectedLen = http.expectedContentLength
        if expectedLen > 0 && expectedLen > Int64(maxResponseBytes) {
            state.withLock { s in
                if s.terminalError == nil {
                    s.terminalError = .responseTooLarge(maxBytes: maxResponseBytes)
                }
            }
            completionHandler(.cancel)
            return
        }

        state.withLock { s in
            s.httpResponse = http
        }
        completionHandler(.allow)
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded: Bool = state.withLock { s in
            guard s.terminalError == nil else { return true }
            if s.receivedData.count + data.count > maxResponseBytes {
                s.terminalError = .responseTooLarge(maxBytes: maxResponseBytes)
                return true
            }
            s.receivedData.append(data)
            return false
        }
        if exceeded {
            dataTask.cancel()
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: (CheckedContinuation<GeminiTransportResponse, Error>?, Result<GeminiTransportResponse, Error>) = state.withLock { s in
            guard !s.hasCompleted, let continuation = s.continuation else {
                return (nil, .failure(CancellationError()))
            }
            s.hasCompleted = true
            s.continuation = nil
            s.activeTask = nil

            if let terminalError = s.terminalError {
                return (continuation, .failure(terminalError))
            }
            if s.isCancelled {
                return (continuation, .failure(CancellationError()))
            }
            if let error {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                    return (continuation, .failure(CancellationError()))
                }
                let redacted = GeminiSecretRedactor.redact(error.localizedDescription, knownSecrets: knownSecrets)
                return (continuation, .failure(GeminiAPIError.networkFailure(redacted)))
            }
            guard let http = s.httpResponse else {
                return (continuation, .failure(GeminiAPIError.invalidResponse("Missing HTTP response headers.")))
            }

            var headerMap: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                headerMap[String(describing: k)] = String(describing: v)
            }
            let elapsedMs = max(0, Int((Date().timeIntervalSince(s.startedAt) * 1000.0).rounded()))
            let response = GeminiTransportResponse(
                statusCode: http.statusCode,
                headers: headerMap,
                body: s.receivedData,
                latencyMilliseconds: elapsedMs
            )
            return (continuation, .success(response))
        }

        if let continuation = outcome.0 {
            continuation.resume(with: outcome.1)
        }
    }
}

// MARK: - Retry & Backoff Policy

nonisolated enum GeminiRetryPolicy {
    static let maxRetryAttempts = 2
    static let maxRetryAfterSeconds: TimeInterval = 5.0

    nonisolated static func shouldRetry(statusCode: Int) -> Bool {
        statusCode == 429 || statusCode == 503
    }

    nonisolated static func retryDelaySeconds(
        attemptIndex: Int,
        retryAfterHeader: String?
    ) -> TimeInterval {
        if let raw = retryAfterHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = Double(raw),
           parsed.isFinite,
           parsed > 0 {
            return min(parsed, maxRetryAfterSeconds)
        }
        let exponential = 0.6 * pow(2.0, Double(max(0, attemptIndex)))
        return min(exponential, maxRetryAfterSeconds)
    }
}

// MARK: - BYOK Direct Google Gemini Transport

nonisolated final class BYOKGeminiTransport: GeminiTransport, Sendable {
    static let officialHost = "generativelanguage.googleapis.com"
    static let officialBaseURLString = "https://generativelanguage.googleapis.com"

    let providerMode: GeminiProviderMode = .byok
    private let credentialStore: any GeminiCredentialStoring
    private let sessionConfigurationFactory: @Sendable (TimeInterval) -> URLSessionConfiguration

    nonisolated init(
        credentialStore: any GeminiCredentialStoring = GeminiKeychainStore.shared,
        sessionConfigurationFactory: @escaping @Sendable (TimeInterval) -> URLSessionConfiguration = HardenedGeminiURLSessionDelegate.makeEphemeralConfiguration
    ) {
        self.credentialStore = credentialStore
        self.sessionConfigurationFactory = sessionConfigurationFactory
    }

    nonisolated func buildURLRequest(
        for request: GeminiTransportRequest,
        apiKey: String
    ) throws -> URLRequest {
        if request.queryItems.contains(where: { $0.name.lowercased() == "key" }) {
            throw GeminiAPIError.invalidConfiguration("API keys must never be sent in URL query parameters.")
        }
        guard var components = URLComponents(string: Self.officialBaseURLString) else {
            throw GeminiAPIError.invalidEndpoint("Could not construct Google Gemini API URL.")
        }
        components.path = request.path.hasPrefix("/") ? request.path : "/\(request.path)"
        if !request.queryItems.isEmpty {
            components.queryItems = request.queryItems
        }
        guard let url = components.url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == Self.officialHost else {
            throw GeminiAPIError.invalidEndpoint("Refused request outside \(Self.officialHost).")
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = request.timeoutSeconds
        urlRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        urlRequest.httpShouldHandleCookies = false
        // Apply caller headers first so transport-owned auth/content headers cannot be overridden.
        for (header, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: header)
        }
        // Strictly send key in header — NEVER in URL query parameters.
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body = request.body {
            urlRequest.httpBody = body
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return urlRequest
    }

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        guard let apiKey = try credentialStore.load(for: .byokAPIKey), !apiKey.isEmpty else {
            throw GeminiAPIError.missingCredential(.byok)
        }
        let urlRequest = try buildURLRequest(for: request, apiKey: apiKey)
        let config = sessionConfigurationFactory(request.timeoutSeconds)
        let delegate = HardenedGeminiURLSessionDelegate(
            maxResponseBytes: request.maxResponseBytes,
            expectedHost: Self.officialHost,
            knownSecrets: [apiKey],
            enforcePublicRemoteAddress: false
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await delegate.perform(request: urlRequest, session: session)
    }
}

// MARK: - Hosted Backend Proxy Transport

nonisolated final class HostedProxyGeminiTransport: GeminiTransport, Sendable {
    let providerMode: GeminiProviderMode = .hostedProxy
    private let proxyBaseURLString: String
    private let allowLoopbackForTesting: Bool
    private let credentialStore: any GeminiCredentialStoring
    private let attestationProvider: any GeminiAttestationProviding
    private let clientVersion: String
    private let platformName: String
    private let sessionConfigurationFactory: @Sendable (TimeInterval) -> URLSessionConfiguration

    nonisolated init(
        proxyBaseURLString: String,
        credentialStore: any GeminiCredentialStoring = GeminiKeychainStore.shared,
        attestationProvider: any GeminiAttestationProviding = NoOpGeminiAttestationProvider(),
        clientVersion: String = "1.20.0",
        platformName: String = HostedProxyGeminiTransport.currentPlatformName,
        allowLoopbackForTesting: Bool = false,
        sessionConfigurationFactory: @escaping @Sendable (TimeInterval) -> URLSessionConfiguration = HardenedGeminiURLSessionDelegate.makeEphemeralConfiguration
    ) {
        self.proxyBaseURLString = proxyBaseURLString
        self.credentialStore = credentialStore
        self.attestationProvider = attestationProvider
        self.clientVersion = clientVersion
        self.platformName = platformName
        self.allowLoopbackForTesting = allowLoopbackForTesting
        self.sessionConfigurationFactory = sessionConfigurationFactory
    }

    nonisolated static var currentPlatformName: String {
        #if os(iOS)
        return "iOS"
        #elseif os(macOS)
        return "macOS"
        #else
        return "Apple"
        #endif
    }

    nonisolated func buildURLRequest(
        for request: GeminiTransportRequest,
        bearerToken: String,
        attestationValue: String? = nil
    ) throws -> (urlRequest: URLRequest, expectedHost: String) {
        let validated: ValidatedGeminiProxyEndpoint
        switch GeminiProxyEndpointValidator.validate(proxyBaseURLString, allowLoopbackForTesting: allowLoopbackForTesting) {
        case .success(let endpoint):
            validated = endpoint
        case .failure(let error):
            throw error
        }

        guard var targetURL = validated.endpointURL(appendingRelativePath: request.path) else {
            throw GeminiAPIError.invalidEndpoint("Could not construct hosted backend proxy endpoint URL.")
        }
        if !request.queryItems.isEmpty,
           var components = URLComponents(url: targetURL, resolvingAgainstBaseURL: false) {
            components.queryItems = request.queryItems
            if let withQuery = components.url {
                targetURL = withQuery
            }
        }

        var urlRequest = URLRequest(url: targetURL)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = request.timeoutSeconds
        urlRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        urlRequest.httpShouldHandleCookies = false
        // Apply caller headers first so transport-owned auth/attestation headers cannot be overridden.
        for (header, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: header)
        }
        urlRequest.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue(clientVersion, forHTTPHeaderField: "X-Dante-Client-Version")
        urlRequest.setValue(platformName, forHTTPHeaderField: "X-Dante-Platform")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let attestationValue, !attestationValue.isEmpty {
            urlRequest.setValue(attestationValue, forHTTPHeaderField: "X-Dante-App-Attest")
        }
        if let body = request.body {
            urlRequest.httpBody = body
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return (urlRequest, validated.normalizedHost)
    }

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        guard let token = try credentialStore.load(for: .hostedProxyToken), !token.isEmpty else {
            throw GeminiAPIError.missingCredential(.hostedProxy)
        }
        let attestation = await attestationProvider.attestationHeaderValue(
            for: "\(request.method):\(request.path):\(request.body?.count ?? 0)"
        )
        let built = try buildURLRequest(for: request, bearerToken: token, attestationValue: attestation)
        let config = sessionConfigurationFactory(request.timeoutSeconds)
        let delegate = HardenedGeminiURLSessionDelegate(
            maxResponseBytes: request.maxResponseBytes,
            expectedHost: built.expectedHost,
            knownSecrets: [token],
            enforcePublicRemoteAddress: !allowLoopbackForTesting
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await delegate.perform(request: built.urlRequest, session: session)
    }
}
