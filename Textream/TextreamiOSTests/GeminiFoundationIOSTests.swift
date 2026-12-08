//
//  GeminiFoundationIOSTests.swift
//  TextreamiOSTests
//
//  Swift 6 strict-concurrency Swift Testing suite for Phase 1 Gemini API Foundation on iOS/iPadOS.
//

import Foundation
import Testing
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

@Suite("Gemini AI Foundation (iOS)")
struct GeminiFoundationIOSTests {

    @MainActor
    @Test
    func appModelGeminiPreferencesDefaultOffAndPersist() throws {
        let suiteName = "dante.ios.tests.gemini.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        #expect(!model.geminiEnabled)
        #expect(model.geminiProviderMode == .byok)
        #expect(model.geminiModelTier == .balanced)
        #expect(!model.geminiAllowSearchGrounding)
        #expect(!model.geminiAllowMediaUpload)
        #expect(!model.geminiDisclosureAccepted)

        model.geminiEnabled = true
        model.geminiProviderMode = .hostedProxy
        model.geminiModelTier = .studioPro
        model.geminiHostedProxyBaseURL = "https://proxy.example.com/api/v1/ai"
        model.geminiAllowSearchGrounding = true
        model.geminiAllowMediaUpload = true
        model.geminiDisclosureAccepted = true

        let reloaded = AppModel(defaults: defaults)
        #expect(reloaded.geminiEnabled)
        #expect(reloaded.geminiProviderMode == .hostedProxy)
        #expect(reloaded.geminiModelTier == .studioPro)
        #expect(reloaded.geminiHostedProxyBaseURL == "https://proxy.example.com/api/v1/ai")
        #expect(reloaded.geminiAllowSearchGrounding)
        #expect(reloaded.geminiAllowMediaUpload)
        #expect(reloaded.geminiDisclosureAccepted)
    }

    @Test
    func iosSettingsConnectionsGroupMatchesGeminiSearchKeywords() {
        let matches = IOSSettingsGroup.matching(query: "gemini")
        #expect(matches.contains(.connections))
        #expect(IOSSettingsGroup.allCases.count == 5)
    }

    @Test
    func geminiClientProbeAndLockedVaultUnderSwift6StrictConcurrency() async throws {
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: IOSStatusMockTransport(),
            usageTracker: GeminiSessionUsageTracker()
        )

        // Disabled snapshot refuses probe
        do {
            _ = try await client.probeConnection(snapshot: .disabledDefault)
            Issue.record("Expected disabled error")
        } catch let error as GeminiAPIError {
            #expect(error == .disabled)
        }

        let probe = try await client.probeConnection(
            snapshot: GeminiSettingsSnapshot(isEnabled: true, providerMode: .hostedProxy)
        )
        #expect(probe.reachable)
        #expect(probe.providerMode == .hostedProxy)
        #expect(probe.quotaSummary == "850 / 1000 credits remaining")

        let vault = GeminiLockedBlockVault.protect(in: "Hello [LOCKED: Keep verbatim] world.", nonce: "abcd1234")
        #expect(try vault.restore(in: vault.protectedText) == "Hello [LOCKED: Keep verbatim] world.")
    }
}
