//
//  GeminiFoundationIOSTests.swift
//  TextreamiOSTests
//
//  Swift 6 strict-concurrency tests for Phase 1 Gemini API Foundation on iOS/iPadOS.
//

import Foundation
import XCTest
@testable import TextreamiOS

private nonisolated final class IOSStatusMockTransport: GeminiTransport, Sendable {
    let providerMode: GeminiProviderMode = .hostedProxy

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        let body = #"{"ok":true,"status":"ready","quotaRemaining":850,"quotaLimit":1000,"planName":"Studio"}"#
        return GeminiTransportResponse(
            statusCode: 200,
            headers: [:],
            body: Data(body.utf8),
            latencyMilliseconds: 32
        )
    }
}

final class GeminiFoundationIOSTests: XCTestCase {

    @MainActor
    func testAppModelGeminiPreferencesDefaultOffAndPersist() {
        let suiteName = "dante.ios.tests.gemini.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        XCTAssertFalse(model.geminiEnabled)
        XCTAssertEqual(model.geminiProviderMode, .byok)
        XCTAssertEqual(model.geminiModelTier, .balanced)
        XCTAssertFalse(model.geminiAllowSearchGrounding)
        XCTAssertFalse(model.geminiAllowMediaUpload)
        XCTAssertFalse(model.geminiDisclosureAccepted)

        model.geminiEnabled = true
        model.geminiProviderMode = .hostedProxy
        model.geminiModelTier = .studioPro
        model.geminiHostedProxyBaseURL = "https://proxy.example.com/api/v1/ai"
        model.geminiAllowSearchGrounding = true
        model.geminiAllowMediaUpload = true
        model.geminiDisclosureAccepted = true

        let reloaded = AppModel(defaults: defaults)
        XCTAssertTrue(reloaded.geminiEnabled)
        XCTAssertEqual(reloaded.geminiProviderMode, .hostedProxy)
        XCTAssertEqual(reloaded.geminiModelTier, .studioPro)
        XCTAssertEqual(reloaded.geminiHostedProxyBaseURL, "https://proxy.example.com/api/v1/ai")
        XCTAssertTrue(reloaded.geminiAllowSearchGrounding)
        XCTAssertTrue(reloaded.geminiAllowMediaUpload)
        XCTAssertTrue(reloaded.geminiDisclosureAccepted)
    }

    func testIOSSettingsConnectionsGroupMatchesGeminiSearchKeywords() {
        let matches = IOSSettingsGroup.matching(query: "gemini")
        XCTAssertTrue(matches.contains(.connections))
        XCTAssertEqual(IOSSettingsGroup.allCases.count, 5)
    }

    func testGeminiClientProbeAndLockedVaultUnderSwift6StrictConcurrency() async throws {
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: IOSStatusMockTransport(),
            usageTracker: GeminiSessionUsageTracker()
        )

        // Disabled snapshot refuses probe
        do {
            _ = try await client.probeConnection(snapshot: .disabledDefault)
            XCTFail("Expected disabled error")
        } catch let error as GeminiAPIError {
            XCTAssertEqual(error, .disabled)
        }

        let probe = try await client.probeConnection(
            snapshot: GeminiSettingsSnapshot(isEnabled: true, providerMode: .hostedProxy)
        )
        XCTAssertTrue(probe.reachable)
        XCTAssertEqual(probe.providerMode, .hostedProxy)
        XCTAssertEqual(probe.quotaSummary, "850 / 1000 credits remaining")

        let vault = GeminiLockedBlockVault.protect(in: "Hello [LOCKED: Keep verbatim] world.", nonce: "abcd1234")
        XCTAssertEqual(try vault.restore(in: vault.protectedText), "Hello [LOCKED: Keep verbatim] world.")
    }
}
