//
//  GeminiFoundationTests.swift
//  TextreamTests
//
//  Unit tests for Phase 1 Gemini API Foundation:
//  - Model catalog routing & strict validation
//  - Hosted Backend Proxy HTTPS-only URL validator (inet_pton IPv4/IPv6 + FQDN + trailing dot)
//  - Secret redaction & Keychain test double
//  - BYOK & Hosted Proxy request building (header-only auth, anti-override, no ?key=)
//  - HardenedGeminiURLSessionDelegate (URLProtocol redirect blocking & response byte cap)
//  - Thought-part filtering, Structured Outputs, 429 Retry-After, 14-reference image cap,
//    probeConnection safety, `[LOCKED: ...]` complex block verbatim preservation, and NotchSettings
//

import Foundation
import os
import XCTest
@testable import Textream

private nonisolated final class MockGeminiTransport: GeminiTransport, Sendable {
    private nonisolated struct State: Sendable {
        var recordedRequests: [GeminiTransportRequest] = []
        var queuedResponses: [Result<GeminiTransportResponse, Error>]
    }

    let providerMode: GeminiProviderMode
    private let state: OSAllocatedUnfairLock<State>

    nonisolated init(
        providerMode: GeminiProviderMode = .byok,
        responses: [Result<GeminiTransportResponse, Error>]
    ) {
        self.providerMode = providerMode
        self.state = OSAllocatedUnfairLock(initialState: State(queuedResponses: responses))
    }

    nonisolated var recordedRequests: [GeminiTransportRequest] {
        state.withLock { $0.recordedRequests }
    }

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        let next: Result<GeminiTransportResponse, Error> = state.withLock { s in
            s.recordedRequests.append(request)
            if s.queuedResponses.isEmpty {
                return .failure(GeminiAPIError.networkFailure("No mock response queued"))
            }
            return s.queuedResponses.removeFirst()
        }
        return try next.get()
    }
}

private nonisolated struct TestTitlePack: Decodable, Equatable, Sendable {
    let titles: [String]
}

private nonisolated final class EchoLockedBlockTransport: GeminiTransport, Sendable {
    let providerMode: GeminiProviderMode = .byok

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        let bodyText = String(data: request.body ?? Data(), encoding: .utf8) ?? ""
        let regex = try NSRegularExpression(pattern: "DANTELOCKED[0-9a-f]+IDX0END")
        let range = NSRange(bodyText.startIndex..<bodyText.endIndex, in: bodyText)
        let match = regex.firstMatch(in: bodyText, range: range)
        let token = match.flatMap { Range($0.range, in: bodyText).map { String(bodyText[$0]) } } ?? ""
        let payload = """
        {"candidates":[{"content":{"role":"model","parts":[{"text":"Today we test a faster workflow. \(token) It works cleanly."}]}}]}
        """
        return GeminiTransportResponse(statusCode: 200, headers: [:], body: Data(payload.utf8), latencyMilliseconds: 40)
    }
}

private nonisolated final class HardenedDelegateTestURLProtocol: URLProtocol {
    nonisolated enum Mode: Sendable {
        case redirect302
        case oversizedBody
    }

    private static let modeLock = OSAllocatedUnfairLock<Mode>(initialState: .redirect302)

    nonisolated static func setMode(_ mode: Mode) {
        modeLock.withLock { $0 = mode }
    }

    nonisolated override class func canInit(with request: URLRequest) -> Bool { true }
    nonisolated override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    nonisolated override func startLoading() {
        guard let url = request.url else { return }
        let mode = Self.modeLock.withLock { $0 }
        switch mode {
        case .redirect302:
            if let redirectURL = URL(string: "https://evil.example.net/steal"),
               let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": redirectURL.absoluteString]
               ) {
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirectURL), redirectResponse: response)
            }
        case .oversizedBody:
            if let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ) {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(repeating: 0x41, count: 4096))
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    nonisolated override func stopLoading() {}
}

final class GeminiFoundationTests: XCTestCase {

    // MARK: - Model Catalog & Configuration

    func testModelCatalogRoutesAcrossTiersAndValidatesStrictly() {
        XCTAssertEqual(GeminiModelCatalog.modelID(for: .fastStructured, tier: .economy), "gemini-3.5-flash-lite")
        XCTAssertEqual(GeminiModelCatalog.modelID(for: .fastStructured, tier: .balanced), "gemini-4-hydrogen")
        XCTAssertEqual(GeminiModelCatalog.modelID(for: .fastStructured, tier: .studioPro), "gemini-4-neon")

        XCTAssertEqual(GeminiModelCatalog.modelID(for: .multimodalAudit, tier: .balanced), "gemini-4-neon")
        XCTAssertEqual(GeminiModelCatalog.modelID(for: .multimodalAudit, tier: .studioPro), "gemini-4-carbon")

        XCTAssertEqual(GeminiModelCatalog.modelID(for: .thumbnailGeneration, tier: .economy), "gemini-3.1-flash-lite-image")
        XCTAssertEqual(GeminiModelCatalog.modelID(for: .thumbnailGeneration, tier: .balanced), "gemini-nano-banana-2.1")
        XCTAssertEqual(GeminiModelCatalog.modelID(for: .thumbnailGeneration, tier: .studioPro), "gemini-3-pro-image")

        XCTAssertEqual(GeminiModelCatalog.validateModelID("gemini-4-hydrogen"), "gemini-4-hydrogen")
        XCTAssertNil(GeminiModelCatalog.validateModelID("../evil"))
        XCTAssertNil(GeminiModelCatalog.validateModelID("a..b"))
        XCTAssertNil(GeminiModelCatalog.validateModelID(".hidden"))
        XCTAssertNil(GeminiModelCatalog.validateModelID("trailing."))
        XCTAssertNil(GeminiModelCatalog.validateModelID("-leading-dash"))
        XCTAssertNil(GeminiModelCatalog.validateModelID("model?key=123"))
        XCTAssertNil(GeminiModelCatalog.validateModelID(""))
    }

    // MARK: - Hosted Backend Proxy URL Validator

    func testHostedProxyValidatorAllowsValidPublicHostsAndBlocksSSRFBypasses() {
        // Standard valid HTTPS endpoint
        let valid = GeminiProxyEndpointValidator.validate("https://creators.usedante.app/api/v1/ai/")
        if case .success(let endpoint) = valid {
            XCTAssertEqual(endpoint.normalizedHost, "creators.usedante.app")
            XCTAssertEqual(endpoint.baseURL.host, "creators.usedante.app")
            XCTAssertEqual(
                endpoint.endpointURL(appendingRelativePath: "/generate")?.absoluteString,
                "https://creators.usedante.app/api/v1/ai/generate"
            )
        } else {
            XCTFail("Expected valid HTTPS proxy URL to succeed")
        }

        // Public FQDNs starting with "fc" / "fd" MUST NOT be false-positived as IPv6 ULA
        XCTAssertFalse(isFailure(GeminiProxyEndpointValidator.validate("https://fc.example.com/api/v1/ai")))
        XCTAssertFalse(isFailure(GeminiProxyEndpointValidator.validate("https://fd-proxy.usedante.app/api/v1/ai")))

        // Trailing dot in FQDN must normalize baseURL.host to match normalizedHost
        if case .success(let trailingDot) = GeminiProxyEndpointValidator.validate("https://creators.usedante.app./api/v1/ai") {
            XCTAssertEqual(trailingDot.normalizedHost, "creators.usedante.app")
            XCTAssertEqual(trailingDot.baseURL.host, "creators.usedante.app")
        } else {
            XCTFail("Expected trailing-dot FQDN to normalize cleanly")
        }

        // Reject HTTP, embedded credentials, query/fragment, loopback, RFC1918, CGNAT, multicast,
        // IPv4-mapped IPv6, IPv6 ULA/link-local, shorthand/octal/decimal IPv4, and internal TLDs.
        let blockedURLs = [
            "",
            "http://creators.usedante.app/api/v1/ai",
            "https://user:pass@creators.usedante.app/api",
            "https://creators.usedante.app/api?key=secret",
            "https://creators.usedante.app/api#frag",
            "https://localhost/api",
            "https://foo.localhost/api",
            "https://studio.local/api",
            "https://proxy.internal/api",
            "https://127.0.0.1/api",
            "https://127.1/api",
            "https://0177.0.0.1/api",
            "https://2130706433/api",
            "https://0x7f000001/api",
            "https://10.0.0.5/api",
            "https://100.64.0.1/api",
            "https://169.254.169.254/latest",
            "https://172.16.0.1/api",
            "https://192.168.1.50/api",
            "https://224.0.0.1/api",
            "https://[::1]/api",
            "https://[::]/api",
            "https://[fe80::1]/api",
            "https://[fc00::1]/api",
            "https://[fd12:3456::1]/api",
            "https://[::ffff:127.0.0.1]/api",
            "https://[::ffff:169.254.169.254]/api"
        ]
        for bad in blockedURLs {
            XCTAssertTrue(
                isFailure(GeminiProxyEndpointValidator.validate(bad)),
                "Expected unsafe proxy URL to be rejected: \(bad)"
            )
        }

        // Empty hostedProxyBaseURL in snapshot must NOT silently fall back to default host
        let clearedSnapshot = GeminiSettingsSnapshot(
            isEnabled: true,
            providerMode: .hostedProxy,
            hostedProxyBaseURL: "   "
        )
        XCTAssertEqual(clearedSnapshot.hostedProxyBaseURL, "")
    }

    // MARK: - Credential Store & Redaction

    func testInMemoryCredentialStoreAndSecretRedactor() throws {
        let store = InMemoryGeminiCredentialStore()
        let fakeKey = "AIzaSyTestFakeKey1234567890abcdef"
        try store.save("  \(fakeKey)\n", for: .byokAPIKey)
        XCTAssertTrue(store.hasSecret(for: .byokAPIKey))
        XCTAssertEqual(try store.load(for: .byokAPIKey), fakeKey)
        XCTAssertEqual(GeminiSecretRedactor.maskedPreview(for: fakeKey), "AIza••••••••cdef")

        let leaked = "Request failed for https://example.com?key=abc123 using \(fakeKey) and Bearer tok_secret_987654"
        let redacted = GeminiSecretRedactor.redact(leaked, knownSecrets: [fakeKey])
        XCTAssertFalse(redacted.contains(fakeKey))
        XCTAssertFalse(redacted.contains("tok_secret_987654"))
        XCTAssertFalse(redacted.contains("abc123"))

        XCTAssertThrowsError(try store.save("   ", for: .byokAPIKey))
        XCTAssertThrowsError(try store.save("key with spaces", for: .byokAPIKey))

        try store.delete(for: .byokAPIKey)
        XCTAssertFalse(store.hasSecret(for: .byokAPIKey))
    }

    // MARK: - Transport Request Building & Hardened URLSession Delegate

    func testBYOKTransportUsesHeaderAuthBlocksQueryKeyAndCannotBeOverridden() throws {
        let transport = BYOKGeminiTransport(credentialStore: InMemoryGeminiCredentialStore())
        let req = GeminiTransportRequest(
            method: "POST",
            path: "/v1beta/models/gemini-4-hydrogen:generateContent",
            headers: ["x-goog-api-key": "attacker-override"],
            body: Data("{}".utf8)
        )
        let built = try transport.buildURLRequest(for: req, apiKey: "AIzaSyHeaderOnlyTest1234567890")
        XCTAssertEqual(built.url?.host, "generativelanguage.googleapis.com")
        XCTAssertEqual(built.url?.scheme, "https")
        XCTAssertNil(built.url?.query)
        XCTAssertEqual(built.value(forHTTPHeaderField: "x-goog-api-key"), "AIzaSyHeaderOnlyTest1234567890")
        XCTAssertFalse(built.httpShouldHandleCookies)

        let badQueryReq = GeminiTransportRequest(
            method: "GET",
            path: "/v1beta/models",
            queryItems: [URLQueryItem(name: "key", value: "AIzaShouldBeBlocked")]
        )
        XCTAssertThrowsError(try transport.buildURLRequest(for: badQueryReq, apiKey: "AIzaSyHeaderOnlyTest1234567890"))
    }

    func testHostedProxyTransportSetsBearerHeadersAndCannotBeOverridden() throws {
        let transport = HostedProxyGeminiTransport(
            proxyBaseURLString: "https://creators.usedante.app/api/v1/ai",
            credentialStore: InMemoryGeminiCredentialStore(),
            clientVersion: "1.20.0",
            platformName: "macOS"
        )
        let req = GeminiTransportRequest(
            method: "POST",
            path: "/generate",
            headers: ["Authorization": "Bearer attacker-override"],
            body: Data("{}".utf8)
        )
        let built = try transport.buildURLRequest(
            for: req,
            bearerToken: "proxy-secret-token",
            attestationValue: "attest-123"
        )
        XCTAssertEqual(built.expectedHost, "creators.usedante.app")
        XCTAssertEqual(built.urlRequest.url?.absoluteString, "https://creators.usedante.app/api/v1/ai/generate")
        XCTAssertEqual(built.urlRequest.value(forHTTPHeaderField: "Authorization"), "Bearer proxy-secret-token")
        XCTAssertEqual(built.urlRequest.value(forHTTPHeaderField: "X-Dante-Platform"), "macOS")
        XCTAssertEqual(built.urlRequest.value(forHTTPHeaderField: "X-Dante-App-Attest"), "attest-123")
    }

    func testHardenedURLSessionDelegateBlocksRedirectsAndOversizedResponses() async throws {
        let config = HardenedGeminiURLSessionDelegate.makeEphemeralConfiguration(timeoutSeconds: 10)
        config.protocolClasses = [HardenedDelegateTestURLProtocol.self]

        // 1. Redirect blocked
        HardenedDelegateTestURLProtocol.setMode(.redirect302)
        let redirectDelegate = HardenedGeminiURLSessionDelegate(
            maxResponseBytes: 2048,
            expectedHost: "generativelanguage.googleapis.com"
        )
        let redirectSession = URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
        defer { redirectSession.finishTasksAndInvalidate() }
        do {
            let req = URLRequest(url: try XCTUnwrap(URL(string: "https://generativelanguage.googleapis.com/v1beta/models")))
            _ = try await redirectDelegate.perform(request: req, session: redirectSession)
            XCTFail("Expected redirectBlocked error")
        } catch let error as GeminiAPIError {
            XCTAssertEqual(error, .redirectBlocked)
        }

        // 2. Oversized streaming response rejected
        HardenedDelegateTestURLProtocol.setMode(.oversizedBody)
        let capDelegate = HardenedGeminiURLSessionDelegate(
            maxResponseBytes: 1024,
            expectedHost: "generativelanguage.googleapis.com"
        )
        let capSession = URLSession(configuration: config, delegate: capDelegate, delegateQueue: nil)
        defer { capSession.finishTasksAndInvalidate() }
        do {
            let req = URLRequest(url: try XCTUnwrap(URL(string: "https://generativelanguage.googleapis.com/v1beta/models")))
            _ = try await capDelegate.perform(request: req, session: capSession)
            XCTFail("Expected responseTooLarge error")
        } catch let error as GeminiAPIError {
            XCTAssertEqual(error, .responseTooLarge(maxBytes: 1024))
        }
    }

    // MARK: - Client Structured Outputs, Thought Filtering, Retry, Image Cap & Probe

    func testClientRetriesRateLimitFiltersThoughtPartsAndDecodesStructuredJSON() async throws {
        let rateLimited = GeminiTransportResponse(
            statusCode: 429,
            headers: ["Retry-After": "1"],
            body: Data("{}".utf8),
            latencyMilliseconds: 15
        )
        let successJSON = """
        {
          "candidates": [{
            "content": {
              "role": "model",
              "parts": [
                {"text": "Let me think carefully about two crisp non-clickbait titles...", "thought": true},
                {"text": "{\\"titles\\": [\\"Clear Title A\\", \\"Clear Title B\\"]}"}
              ]
            },
            "finishReason": "STOP"
          }],
          "usageMetadata": {
            "promptTokenCount": 42,
            "candidatesTokenCount": 18,
            "totalTokenCount": 60
          }
        }
        """
        let mock = MockGeminiTransport(responses: [
            .success(rateLimited),
            .success(GeminiTransportResponse(statusCode: 200, headers: [:], body: Data(successJSON.utf8), latencyMilliseconds: 85))
        ])
        let tracker = GeminiSessionUsageTracker()
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: mock,
            usageTracker: tracker,
            sleepFunction: { _ in }
        )

        let snapshot = GeminiSettingsSnapshot(
            isEnabled: true,
            providerMode: .byok,
            modelTier: .balanced,
            allowSearchGrounding: false
        )
        let schema = GeminiJSONSchema.object(
            properties: ["titles": .array(items: .string())],
            required: ["titles"]
        )
        let decoded = try await client.generateStructured(
            snapshot: snapshot,
            task: .fastStructured,
            systemInstruction: "Return titles",
            userParts: [.text("Script text")],
            responseSchema: schema,
            responseType: TestTitlePack.self,
            enableSearchGrounding: true
        )

        XCTAssertEqual(decoded.titles, ["Clear Title A", "Clear Title B"])
        XCTAssertEqual(mock.recordedRequests.count, 2)
        // Search grounding disabled in snapshot => `google_search` MUST NOT appear in encoded body
        let encodedRequest = String(data: mock.recordedRequests.first?.body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertFalse(encodedRequest.contains("google_search"))
        XCTAssertEqual(tracker.snapshot().requestCount, 1)
        XCTAssertEqual(tracker.snapshot().totalTokens, 60)
    }

    func testClientRejectsInvalidOverrideModelIDAndSurfacesRetryAfterAndRedactsCustomSecrets() async throws {
        let customSecret = "custom-proxy-token-xyz-998877"
        let store = InMemoryGeminiCredentialStore(initial: [.hostedProxyToken: customSecret])

        // 1. Invalid overrideModelID throws .invalidConfiguration (no silent fallback)
        let emptyMock = MockGeminiTransport(providerMode: .hostedProxy, responses: [])
        let client1 = GeminiAPIClient(credentialStore: store, transport: emptyMock, usageTracker: GeminiSessionUsageTracker())
        let enabledSnapshot = GeminiSettingsSnapshot(isEnabled: true, providerMode: .hostedProxy)
        do {
            _ = try await client1.generateText(
                snapshot: enabledSnapshot,
                systemInstruction: "Hi",
                userParts: [.text("Hello")],
                overrideModelID: "../evil-model"
            )
            XCTFail("Expected invalidConfiguration error")
        } catch let error as GeminiAPIError {
            if case .invalidConfiguration = error {
                // expected
            } else {
                XCTFail("Unexpected GeminiAPIError: \(error)")
            }
            XCTAssertTrue(emptyMock.recordedRequests.isEmpty)
        }

        // 2. Non-AIza custom proxy token echoed in HTTP 500 body is redacted
        let leakyBody = #"{"error":{"code":500,"message":"Failed authenticating \#(customSecret)"}}"#
        let leakMock = MockGeminiTransport(providerMode: .hostedProxy, responses: [
            .success(GeminiTransportResponse(statusCode: 500, headers: [:], body: Data(leakyBody.utf8), latencyMilliseconds: 20))
        ])
        let client2 = GeminiAPIClient(credentialStore: store, transport: leakMock, usageTracker: GeminiSessionUsageTracker())
        do {
            _ = try await client2.generateText(snapshot: enabledSnapshot, systemInstruction: "Hi", userParts: [.text("Test")])
            XCTFail("Expected httpError")
        } catch let error as GeminiAPIError {
            XCTAssertFalse(error.localizedDescription.contains(customSecret))
            XCTAssertTrue(error.localizedDescription.contains("[REDACTED]"))
        }

        // 3. Exhausted 429 forwards parsed Retry-After seconds
        let rlResp = GeminiTransportResponse(statusCode: 429, headers: ["Retry-After": "12"], body: Data(), latencyMilliseconds: 5)
        let rlMock = MockGeminiTransport(providerMode: .hostedProxy, responses: [.success(rlResp), .success(rlResp), .success(rlResp)])
        let client3 = GeminiAPIClient(
            credentialStore: store,
            transport: rlMock,
            usageTracker: GeminiSessionUsageTracker(),
            sleepFunction: { _ in }
        )
        do {
            _ = try await client3.generateText(snapshot: enabledSnapshot, systemInstruction: "Hi", userParts: [.text("Test")])
            XCTFail("Expected rateLimited error")
        } catch let error as GeminiAPIError {
            XCTAssertEqual(error, .rateLimited(retryAfterSeconds: 12))
        }
    }

    func testProbeConnectionRespectsDisabledRejectsHTMLAndHandlesUnhealthyProxy() async throws {
        let disabledMock = MockGeminiTransport(providerMode: .hostedProxy, responses: [])
        let disabledClient = GeminiAPIClient(credentialStore: InMemoryGeminiCredentialStore(), transport: disabledMock)
        do {
            _ = try await disabledClient.probeConnection(snapshot: .disabledDefault)
            XCTFail("Expected disabled error")
        } catch let error as GeminiAPIError {
            XCTAssertEqual(error, .disabled)
            XCTAssertTrue(disabledMock.recordedRequests.isEmpty)
        }

        // 200 OK HTML landing page must NOT report Connected
        let htmlMock = MockGeminiTransport(providerMode: .hostedProxy, responses: [
            .success(GeminiTransportResponse(statusCode: 200, headers: [:], body: Data("<html>Login</html>".utf8), latencyMilliseconds: 10))
        ])
        let htmlClient = GeminiAPIClient(credentialStore: InMemoryGeminiCredentialStore(), transport: htmlMock)
        let proxySnapshot = GeminiSettingsSnapshot(isEnabled: true, providerMode: .hostedProxy)
        do {
            _ = try await htmlClient.probeConnection(snapshot: proxySnapshot)
            XCTFail("Expected invalidResponse for HTML status body")
        } catch let error as GeminiAPIError {
            if case .invalidResponse = error {
                // expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // {"ok": false} returns reachable: false with accurate summary
        let unhealthyMock = MockGeminiTransport(providerMode: .hostedProxy, responses: [
            .success(GeminiTransportResponse(statusCode: 200, headers: [:], body: Data(#"{"ok":false,"status":"degraded"}"#.utf8), latencyMilliseconds: 15))
        ])
        let unhealthyClient = GeminiAPIClient(credentialStore: InMemoryGeminiCredentialStore(), transport: unhealthyMock)
        let probe = try await unhealthyClient.probeConnection(snapshot: proxySnapshot)
        XCTAssertFalse(probe.reachable)
        XCTAssertTrue(probe.summary.contains("unhealthy"))
    }

    func testClientExtractsNanoBananaImageDataAndCapsReferencesAt14InRequestBody() async throws {
        let fakeImageBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let b64 = fakeImageBytes.base64EncodedString()
        let responseJSON = """
        {
          "candidates": [{
            "content": {
              "role": "model",
              "parts": [{"inlineData": {"mimeType": "image/png", "data": "\(b64)"}}]
            }
          }],
          "usageMetadata": {"promptTokenCount": 100, "candidatesTokenCount": 1290}
        }
        """
        let mock = MockGeminiTransport(providerMode: .hostedProxy, responses: [
            .success(GeminiTransportResponse(statusCode: 200, headers: [:], body: Data(responseJSON.utf8), latencyMilliseconds: 210))
        ])
        let tracker = GeminiSessionUsageTracker()
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: mock,
            usageTracker: tracker,
            sleepFunction: { _ in }
        )
        let snapshot = GeminiSettingsSnapshot(isEnabled: true, providerMode: .hostedProxy, modelTier: .balanced)
        let refs = (0..<18).map { _ in (mimeType: "image/jpeg", data: Data([0xFF, 0xD8, 0xFF])) }
        let images = try await client.generateImages(
            snapshot: snapshot,
            prompt: "Studio creator thumbnail",
            referenceImages: refs,
            aspectRatio: "16:9"
        )

        XCTAssertEqual(images, [fakeImageBytes])
        XCTAssertEqual(mock.recordedRequests.first?.path, "/image")
        XCTAssertEqual(tracker.snapshot().generatedImageCount, 1)

        // Verify actual request body contains 1 text prompt + 14 reference images = 15 parts total
        let bodyData = try XCTUnwrap(mock.recordedRequests.first?.body)
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        let requestObj = try XCTUnwrap(jsonObject["request"] as? [String: Any])
        let contents = try XCTUnwrap(requestObj["contents"] as? [[String: Any]])
        let parts = try XCTUnwrap(contents.first?["parts"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 15)
    }

    func testDisabledSnapshotRefusesNetworkCall() async {
        let mock = MockGeminiTransport(responses: [])
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: mock
        )
        do {
            _ = try await client.generateText(
                snapshot: .disabledDefault,
                systemInstruction: "Test",
                userParts: [.text("Hello")]
            )
            XCTFail("Expected disabled error")
        } catch let error as GeminiAPIError {
            XCTAssertEqual(error, .disabled)
            XCTAssertTrue(mock.recordedRequests.isEmpty)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Locked Block Vault & Ramble Gemini Tier

    func testLockedBlockVaultPreservesVerbatimAndRejectsTampering() throws {
        let script = "Intro line. [LOCKED: Sponsor Read — Use code DANTE for 15% off.] Outro line."
        let vault = GeminiLockedBlockVault.protect(in: script, nonce: "deadbeef")
        XCTAssertTrue(vault.hasLockedBlocks)
        XCTAssertTrue(vault.protectedText.contains("DANTELOCKEDdeadbeefIDX0END"))
        XCTAssertFalse(vault.protectedText.contains("Sponsor Read"))

        let tightened = "Crisp intro. DANTELOCKEDdeadbeefIDX0END Crisp outro."
        let restored = try vault.restore(in: tightened)
        XCTAssertEqual(restored, "Crisp intro. [LOCKED: Sponsor Read — Use code DANTE for 15% off.] Crisp outro.")

        XCTAssertThrowsError(try vault.restore(in: "Crisp intro. Sponsor deleted. Crisp outro.")) { error in
            XCTAssertEqual(error as? GeminiAPIError, .lockedBlockIntegrityFailed)
        }
    }

    func testRambleRefinementServiceTightenWithGeminiPreservesComplexLockedBlocksVerbatim() async throws {
        let lockedSponsor = "[LOCKED: **Acme Audio** — Use code DANTE_15 at acme.example/promo for 15% off!]"
        let raw = "Um so basically today we are testing a workflow \(lockedSponsor) and it really works."

        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: EchoLockedBlockTransport(),
            usageTracker: GeminiSessionUsageTracker()
        )
        let service = RambleRefinementService()
        let refined = try await service.tightenWithGemini(
            text: raw,
            format: RambleTargetFormat(presetID: .shortsReels, targetDurationSeconds: 60),
            options: RambleCleanupOptions(),
            snapshot: GeminiSettingsSnapshot(isEnabled: true),
            client: client
        )
        XCTAssertTrue(refined.contains(lockedSponsor), "Expected complex [LOCKED: ...] block to survive verbatim, got: \(refined)")
        XCTAssertFalse(refined.contains("DANTELOCKED"))
    }

    // MARK: - NotchSettings Defaults & Factory Reset

    @MainActor
    func testNotchSettingsGeminiPreferencesDefaultOffPersistAndReset() {
        let suiteName = "dante.tests.gemini.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertFalse(settings.geminiEnabled)
        XCTAssertEqual(settings.geminiProviderMode, .byok)
        XCTAssertEqual(settings.geminiModelTier, .balanced)
        XCTAssertFalse(settings.geminiAllowSearchGrounding)
        XCTAssertFalse(settings.geminiAllowMediaUpload)
        XCTAssertFalse(settings.geminiDisclosureAccepted)

        settings.geminiEnabled = true
        settings.geminiProviderMode = .hostedProxy
        settings.geminiModelTier = .studioPro
        settings.geminiHostedProxyBaseURL = "https://proxy.example.com/v1/ai"
        settings.geminiAllowSearchGrounding = true
        settings.geminiAllowMediaUpload = true
        settings.geminiDisclosureAccepted = true

        let reloaded = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertTrue(reloaded.geminiEnabled)
        XCTAssertEqual(reloaded.geminiProviderMode, .hostedProxy)
        XCTAssertEqual(reloaded.geminiModelTier, .studioPro)
        XCTAssertEqual(reloaded.geminiHostedProxyBaseURL, "https://proxy.example.com/v1/ai")
        XCTAssertTrue(reloaded.geminiAllowSearchGrounding)
        XCTAssertTrue(reloaded.geminiAllowMediaUpload)
        XCTAssertTrue(reloaded.geminiDisclosureAccepted)

        reloaded.resetToDefaults()
        XCTAssertFalse(reloaded.geminiEnabled)
        XCTAssertEqual(reloaded.geminiProviderMode, .byok)
        XCTAssertEqual(reloaded.geminiModelTier, .balanced)
        XCTAssertEqual(reloaded.geminiHostedProxyBaseURL, GeminiProxyEndpointValidator.defaultHostedProxyBaseURL)
        XCTAssertFalse(reloaded.geminiAllowSearchGrounding)
        XCTAssertFalse(reloaded.geminiAllowMediaUpload)
        XCTAssertFalse(reloaded.geminiDisclosureAccepted)
    }

    private func isFailure<T, E>(_ result: Result<T, E>) -> Bool {
        if case .failure = result { return true }
        return false
    }
}
