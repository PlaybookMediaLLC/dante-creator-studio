//
//  ScriptAIServiceIOSTests.swift
//  TextreamiOSTests
//
//  Swift 6 strict-concurrency Swift Testing suite for Phase 2 Teleprompter AI Copilot on iOS/iPadOS.
//

import Foundation
import Testing
@testable import TextreamiOS

private nonisolated final class IOSScriptMockTransport: GeminiTransport, Sendable {
    let providerMode: GeminiProviderMode = .byok
    private let responder: @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse

    nonisolated init(responder: @escaping @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse) {
        self.responder = responder
    }

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        try responder(request)
    }
}

private nonisolated func makeIOSGeminiTextResponse(_ text: String) throws -> GeminiTransportResponse {
    let payload: [String: Any] = [
        "candidates": [
            [
                "content": [
                    "role": "model",
                    "parts": [["text": text]]
                ]
            ]
        ]
    ]
    let data = try JSONSerialization.data(withJSONObject: payload)
    return GeminiTransportResponse(statusCode: 200, headers: [:], body: data, latencyMilliseconds: 20)
}

@Suite("Gemini Teleprompter AI Copilot (iOS)")
struct ScriptAIServiceIOSTests {

    private var enabledSnapshot: GeminiSettingsSnapshot {
        GeminiSettingsSnapshot(isEnabled: true, providerMode: .byok, modelTier: .balanced)
    }

    @Test
    func disabledSnapshotRefusesScriptCopilotUnderSwift6() async {
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: IOSScriptMockTransport { _ in
                Issue.record("Transport must not run while Gemini is disabled")
                return GeminiTransportResponse(statusCode: 500, headers: [:], body: Data(), latencyMilliseconds: 0)
            },
            usageTracker: GeminiSessionUsageTracker()
        )
        let service = ScriptAIService(client: client)

        do {
            _ = try await service.draftFromBrief(
                brief: "Quick mobile studio setup",
                presetName: "Shorts / Reels",
                targetSeconds: 60,
                targetWPM: 150,
                snapshot: .disabledDefault
            )
            Issue.record("Expected GeminiAPIError.disabled")
        } catch let err as GeminiAPIError {
            #expect(err == .disabled)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test
    func transformScriptPreservesLockedBlockAndDetectsTampering() async throws {
        let locked = "[LOCKED: Exact sponsor CTA at https://usedante.app]"
        let original = "Long intro sentence.\n\(locked)\nClosing beat."

        let preservingClient = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: IOSScriptMockTransport { request in
                let body = String(data: request.body ?? Data(), encoding: .utf8) ?? ""
                let regex = try NSRegularExpression(pattern: "DANTELOCKED[0-9a-f]+IDX0END")
                let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..<body.endIndex, in: body))
                let token = match.flatMap { Range($0.range, in: body).map { String(body[$0]) } } ?? ""
                return try makeIOSGeminiTextResponse("Crisp intro.\n\(token)\nDone.")
            },
            usageTracker: GeminiSessionUsageTracker()
        )
        let service = ScriptAIService(client: preservingClient)
        let result = try await service.transformScript(
            action: .tightenToBudget,
            scriptText: original,
            targetWordBudget: 15,
            snapshot: enabledSnapshot
        )
        #expect(result.lockedBlockCount == 1)
        #expect(result.proposedText.contains(locked))
        #expect(result.lineDiffs.contains(where: { $0.kind == .added }))

        let tamperingClient = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: IOSScriptMockTransport { _ in
                try makeIOSGeminiTextResponse("Crisp intro without locked token.")
            },
            usageTracker: GeminiSessionUsageTracker()
        )
        let tamperService = ScriptAIService(client: tamperingClient)
        do {
            _ = try await tamperService.transformScript(
                action: .rewriteHardLines,
                scriptText: original,
                snapshot: enabledSnapshot
            )
            Issue.record("Expected lockedBlockIntegrityFailed")
        } catch let err as GeminiAPIError {
            #expect(err == .lockedBlockIntegrityFailed)
        }
    }

    @Test
    func hooksPronunciationsAndPacingCritiqueDecodeCleanlyOnIOS() async throws {
        let hooksJSON = """
        {"hooks":[{"angle":"Curiosity","hookText":"Stop losing viewers in the first three seconds.","rationale":"Direct hook.","estimatedSeconds":4}]}
        """
        let hookService = ScriptAIService(
            client: GeminiAPIClient(
                credentialStore: InMemoryGeminiCredentialStore(),
                transport: IOSScriptMockTransport { _ in try makeIOSGeminiTextResponse(hooksJSON) },
                usageTracker: GeminiSessionUsageTracker()
            )
        )
        let hookPack = try await hookService.suggestHooks(
            scriptText: "Here is how to hook your viewers.",
            scriptTitle: "Hooks",
            snapshot: enabledSnapshot
        )
        #expect(hookPack.hooks.count == 1)

        let pronJSON = """
        {"entries":[{"term":"DaVinci","displayPhoneticHint":"dah-VIN-chee","spokenAlias":"da vin chee","asrAliases":["da vinci"],"notes":"Color grading app"}]}
        """
        let pronService = ScriptAIService(
            client: GeminiAPIClient(
                credentialStore: InMemoryGeminiCredentialStore(),
                transport: IOSScriptMockTransport { _ in try makeIOSGeminiTextResponse(pronJSON) },
                usageTracker: GeminiSessionUsageTracker()
            )
        )
        let pronPack = try await pronService.extractPronunciations(
            scriptText: "We color grade in DaVinci Resolve.",
            localeIdentifier: "en-US",
            snapshot: enabledSnapshot
        )
        #expect(pronPack.suggestions.count == 1)
        var dict = PronunciationDictionary()
        let entry = try #require(pronPack.suggestions.first).toPronunciationEntry(
            localeIdentifier: "en-US",
            scope: .project(UUID())
        )
        dict.upsert(entry)
        #expect(dict.activeEntries.count == 1)

        let pacingJSON = """
        {"overallVerdict":"Smooth pacing.","energyArcSummary":"Balanced arc.","estimatedDifficulty":"Easy","hotspots":[{"excerpt":"Opening line","issue":"Fast start","coachingTip":"Add [breath]"}]}
        """
        let pacingService = ScriptAIService(
            client: GeminiAPIClient(
                credentialStore: InMemoryGeminiCredentialStore(),
                transport: IOSScriptMockTransport { _ in try makeIOSGeminiTextResponse(pacingJSON) },
                usageTracker: GeminiSessionUsageTracker()
            )
        )
        let critique = try await pacingService.critiquePacing(
            scriptText: "Opening line for our iOS test.",
            targetWPM: 150,
            speakabilitySummary: "Great",
            snapshot: enabledSnapshot
        )
        #expect(critique.estimatedDifficulty == "Easy")
        #expect(critique.hotspots.count == 1)
        #expect(ScriptAIService.spokenWordCount("Hello [pause] world") == 2)
    }
}
