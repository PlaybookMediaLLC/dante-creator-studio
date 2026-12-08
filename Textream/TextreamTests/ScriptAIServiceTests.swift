//
//  ScriptAIServiceTests.swift
//  TextreamTests
//
//  Unit tests for Phase 2 Teleprompter AI Copilot (`ScriptAIService` & `AIScriptDiffEngine`):
//  - Zero-cloud-by-default refusal across all 5 service entrypoints
//  - Draft from Brief (prose sanitization, stage cue count, input bounds)
//  - Script transforms (Tighten, Stage Cues, Shorts, Translate, Rewrite Hard Lines)
//  - Byte-for-byte `[LOCKED: ...]` block preservation & tamper rejection
//  - A/B/C Hook Variant suggestions (3-pack, sanitization, duration clamp)
//  - Auto-Extract Pronunciations (dedup against existing dictionary & PronunciationEntry conversion)
//  - Pre-Shoot Pacing Critique (enum clamping, hotspot cap)
//  - Deterministic LCS line diff & >180-line linear fallback
//

import Foundation
import os
import XCTest
@testable import Textream

private nonisolated final class ScriptAISpyTransport: GeminiTransport, Sendable {
    private nonisolated struct State: Sendable {
        var requests: [GeminiTransportRequest] = []
        var handler: @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse
    }

    let providerMode: GeminiProviderMode = .byok
    private let state: OSAllocatedUnfairLock<State>

    nonisolated init(handler: @escaping @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse) {
        self.state = OSAllocatedUnfairLock(initialState: State(handler: handler))
    }

    nonisolated var requestCount: Int {
        state.withLock { $0.requests.count }
    }

    nonisolated var recordedRequests: [GeminiTransportRequest] {
        state.withLock { $0.requests }
    }

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        let handler = state.withLock { s -> (@Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse) in
            s.requests.append(request)
            return s.handler
        }
        return try handler(request)
    }
}

final class ScriptAIServiceTests: XCTestCase {

    private var enabledSnapshot: GeminiSettingsSnapshot {
        GeminiSettingsSnapshot(
            isEnabled: true,
            providerMode: .byok,
            modelTier: .balanced
        )
    }

    private func makeService(
        handler: @escaping @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse
    ) -> (ScriptAIService, ScriptAISpyTransport) {
        let transport = ScriptAISpyTransport(handler: handler)
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: transport,
            usageTracker: GeminiSessionUsageTracker()
        )
        return (ScriptAIService(client: client), transport)
    }

    private nonisolated static func geminiTextResponse(_ text: String) throws -> GeminiTransportResponse {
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
        return GeminiTransportResponse(statusCode: 200, headers: [:], body: data, latencyMilliseconds: 25)
    }

    // MARK: - Zero-Cloud-By-Default Enforcement

    func testDisabledSnapshotRefusesAllEntrypointsWithZeroNetworkCalls() async {
        let (service, transport) = makeService { _ in
            XCTFail("Transport must never be called when Gemini is disabled")
            return GeminiTransportResponse(statusCode: 500, headers: [:], body: Data(), latencyMilliseconds: 0)
        }

        let disabled = GeminiSettingsSnapshot.disabledDefault

        do {
            _ = try await service.draftFromBrief(
                brief: "Three camera lighting tips",
                presetName: "YouTube Video",
                targetSeconds: 180,
                targetWPM: 150,
                snapshot: disabled
            )
            XCTFail("Expected disabled error")
        } catch let err as GeminiAPIError {
            XCTAssertEqual(err, .disabled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await service.transformScript(
                action: .tightenToBudget,
                scriptText: "Hello creators today we discuss audio setup.",
                snapshot: disabled
            )
            XCTFail("Expected disabled error")
        } catch let err as GeminiAPIError {
            XCTAssertEqual(err, .disabled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await service.suggestHooks(
                scriptText: "Hello creators today we discuss audio setup.",
                scriptTitle: "Audio Setup",
                snapshot: disabled
            )
            XCTFail("Expected disabled error")
        } catch let err as GeminiAPIError {
            XCTAssertEqual(err, .disabled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await service.extractPronunciations(
                scriptText: "We deploy Kubernetes on macOS.",
                snapshot: disabled
            )
            XCTFail("Expected disabled error")
        } catch let err as GeminiAPIError {
            XCTAssertEqual(err, .disabled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await service.critiquePacing(
                scriptText: "Hello creators today we discuss audio setup.",
                targetWPM: 150,
                speakabilitySummary: "Good",
                snapshot: disabled
            )
            XCTFail("Expected disabled error")
        } catch let err as GeminiAPIError {
            XCTAssertEqual(err, .disabled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(transport.requestCount, 0)
    }

    // MARK: - Draft From Brief

    func testDraftFromBriefStripsCodeFencesAndCountsStageCues() async throws {
        let (service, transport) = makeService { _ in
            try Self.geminiTextResponse("```\nWelcome back to the studio.\n[pause]\nLet us dial in your key light in sixty seconds.\n```")
        }

        let result = try await service.draftFromBrief(
            brief: "- Key light angle\n- Fill bounce\n- Exposure check",
            presetName: "YouTube Video",
            targetSeconds: 60,
            targetWPM: 150,
            includeStageCues: true,
            snapshot: enabledSnapshot
        )

        XCTAssertEqual(transport.requestCount, 1)
        XCTAssertEqual(result.action, .draftFromBrief)
        XCTAssertFalse(result.proposedText.contains("```"))
        XCTAssertEqual(result.stageCueCount, 1)
        XCTAssertEqual(result.proposedWordCount, 15)
        XCTAssertEqual(result.originalWordCount, 0)
        XCTAssertTrue(result.hasChanges)
    }

    func testDraftFromBriefRejectsEmptyOversizedCueOnlyAndUnclosedBracket() async {
        let (service, transport) = makeService { _ in
            try Self.geminiTextResponse("Unused")
        }

        do {
            _ = try await service.draftFromBrief(
                brief: "   \n  ",
                presetName: "Shorts",
                targetSeconds: 60,
                targetWPM: 150,
                snapshot: enabledSnapshot
            )
            XCTFail("Expected invalidConfiguration for empty brief")
        } catch let err as GeminiAPIError {
            if case .invalidConfiguration = err { /* expected */ } else {
                XCTFail("Expected invalidConfiguration, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let hugeBrief = String(repeating: "a", count: ScriptAIService.maxBriefInputBytes + 64)
        do {
            _ = try await service.draftFromBrief(
                brief: hugeBrief,
                presetName: "Shorts",
                targetSeconds: 60,
                targetWPM: 150,
                snapshot: enabledSnapshot
            )
            XCTFail("Expected invalidConfiguration for oversized brief")
        } catch let err as GeminiAPIError {
            if case .invalidConfiguration = err { /* expected */ } else {
                XCTFail("Expected invalidConfiguration, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(transport.requestCount, 0)

        let (cueOnlyService, _) = makeService { _ in
            try Self.geminiTextResponse("[pause] [breath]")
        }
        do {
            _ = try await cueOnlyService.draftFromBrief(
                brief: "Audio checklist",
                presetName: "YouTube Video",
                targetSeconds: 60,
                targetWPM: 150,
                snapshot: enabledSnapshot
            )
            XCTFail("Expected invalidResponse for stage-cue-only draft")
        } catch let err as GeminiAPIError {
            if case .invalidResponse = err { /* expected */ } else {
                XCTFail("Expected invalidResponse, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let (brokenBracketService, _) = makeService { _ in
            try Self.geminiTextResponse("Hello creators [pause this bracket never closes.")
        }
        do {
            _ = try await brokenBracketService.draftFromBrief(
                brief: "Audio checklist",
                presetName: "YouTube Video",
                targetSeconds: 60,
                targetWPM: 150,
                snapshot: enabledSnapshot
            )
            XCTFail("Expected invalidResponse for unclosed stage-cue bracket")
        } catch let err as GeminiAPIError {
            if case .invalidResponse = err { /* expected */ } else {
                XCTFail("Expected invalidResponse, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Script Transform & Locked Block Integrity

    func testTransformPreservesComplexLockedBlockByteForByteAndUsesIndependentNonces() async throws {
        let lockedBlock = "[LOCKED: Visit **https://usedante.app** — terms & disclaimer #42 apply verbatim.]"
        let original = "Today we are going to spend a little bit of time looking at an updated filming workflow.\n\(lockedBlock)\nLet us jump right into it."

        let (service, transport) = makeService { request in
            let bodyText = String(data: request.body ?? Data(), encoding: .utf8) ?? ""
            let regex = try NSRegularExpression(pattern: "DANTELOCKED([0-9a-f]+)IDX0END")
            let nsRange = NSRange(bodyText.startIndex..<bodyText.endIndex, in: bodyText)
            let match = regex.firstMatch(in: bodyText, range: nsRange)
            let sentinel = match.flatMap { Range($0.range, in: bodyText).map { String(bodyText[$0]) } } ?? ""
            return try Self.geminiTextResponse("```\nToday we test a faster filming workflow.\n\(sentinel)\nLet us jump in.\n```")
        }

        let result = try await service.transformScript(
            action: .tightenToBudget,
            scriptText: original,
            targetWordBudget: 20,
            snapshot: enabledSnapshot
        )

        XCTAssertEqual(result.lockedBlockCount, 1)
        XCTAssertTrue(result.proposedText.contains(lockedBlock))
        XCTAssertFalse(result.proposedText.contains("```"))
        XCTAssertLessThan(result.proposedWordCount, result.originalWordCount)
        XCTAssertTrue(result.lineDiffs.contains(where: { $0.kind == .removed }))
        XCTAssertTrue(result.lineDiffs.contains(where: { $0.kind == .added }))

        // Verify locked-block sentinel nonce and XML tag nonce are independent
        let requestBody = String(data: transport.recordedRequests.first?.body ?? Data(), encoding: .utf8) ?? ""
        let lockedRegex = try NSRegularExpression(pattern: "DANTELOCKED([0-9a-f]+)IDX0END")
        let xmlRegex = try NSRegularExpression(pattern: "<script_([0-9a-f]+)>")
        let bodyRange = NSRange(requestBody.startIndex..<requestBody.endIndex, in: requestBody)
        let lockedMatch = lockedRegex.firstMatch(in: requestBody, range: bodyRange)
        let xmlMatch = xmlRegex.firstMatch(in: requestBody, range: bodyRange)
        let lockedNonce = lockedMatch.flatMap { Range($0.range(at: 1), in: requestBody).map { String(requestBody[$0]) } }
        let xmlNonce = xmlMatch.flatMap { Range($0.range(at: 1), in: requestBody).map { String(requestBody[$0]) } }
        XCTAssertNotNil(lockedNonce)
        XCTAssertNotNil(xmlNonce)
        XCTAssertNotEqual(lockedNonce, xmlNonce)
    }

    func testTransformRejectsTamperedInjectedLockedBlocksUnclosedBracketsAndRunawayExpansion() async {
        let original = "Intro line.\n[LOCKED: Sponsor reads this exact line.]\nOutro line."

        // 1. Dropped locked block
        let (dropService, _) = makeService { _ in
            try Self.geminiTextResponse("Intro line rewritten.\nSponsor read dropped.\nOutro line.")
        }
        do {
            _ = try await dropService.transformScript(
                action: .rewriteHardLines,
                scriptText: original,
                snapshot: enabledSnapshot
            )
            XCTFail("Expected lockedBlockIntegrityFailed")
        } catch let err as GeminiAPIError {
            XCTAssertEqual(err, .lockedBlockIntegrityFailed)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 2. LLM-injected fake [LOCKED: ...] block when original had none
        let (injectService, _) = makeService { _ in
            try Self.geminiTextResponse("Clean intro.\n[LOCKED: Injected fake legal disclaimer]\nClean outro.")
        }
        do {
            _ = try await injectService.transformScript(
                action: .insertStageCues,
                scriptText: "Clean intro.\nClean outro.",
                snapshot: enabledSnapshot
            )
            XCTFail("Expected lockedBlockIntegrityFailed for injected locked block")
        } catch let err as GeminiAPIError {
            XCTAssertEqual(err, .lockedBlockIntegrityFailed)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 3. Unclosed stage-cue bracket
        let (bracketService, _) = makeService { _ in
            try Self.geminiTextResponse("Clean intro [pause.\nClean outro.")
        }
        do {
            _ = try await bracketService.transformScript(
                action: .insertStageCues,
                scriptText: "Clean intro.\nClean outro.",
                snapshot: enabledSnapshot
            )
            XCTFail("Expected invalidResponse for unclosed stage-cue bracket")
        } catch let err as GeminiAPIError {
            if case .invalidResponse = err { /* expected */ } else {
                XCTFail("Expected invalidResponse, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 4. Runaway expansion bound
        let (runawayService, _) = makeService { _ in
            try Self.geminiTextResponse(String(repeating: "filler ", count: 400))
        }
        do {
            _ = try await runawayService.transformScript(
                action: .tightenToBudget,
                scriptText: "Short ten word script for our runaway expansion test.",
                targetWordBudget: 10,
                snapshot: enabledSnapshot
            )
            XCTFail("Expected invalidResponse for runaway output expansion")
        } catch let err as GeminiAPIError {
            if case .invalidResponse = err { /* expected */ } else {
                XCTFail("Expected invalidResponse, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testTransformSupportsStageCuesShortsCutdownTranslateAndSpeakabilityDiagnostics() async throws {
        // Insert stage cues
        let (cueService, _) = makeService { _ in
            try Self.geminiTextResponse("Welcome creators. [pause] Today we dial in audio. [breath]")
        }
        let cueResult = try await cueService.transformScript(
            action: .insertStageCues,
            scriptText: "Welcome creators. Today we dial in audio.",
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(cueResult.stageCueCount, 2)

        // Shorts cutdown
        let (shortsService, _) = makeService { _ in
            try Self.geminiTextResponse("Stop losing viewers to bad audio. Place your mic six inches away and hit record.")
        }
        let shortsResult = try await shortsService.transformScript(
            action: .shortsCutdown,
            scriptText: "Today we will spend five minutes exploring microphone distance and room acoustics.",
            targetWordBudget: 120,
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(shortsResult.action, .shortsCutdown)
        XCTAssertGreaterThan(shortsResult.proposedWordCount, 0)

        // Translate spoken (positive + empty targetLanguage negative)
        let (translateService, translateTransport) = makeService { _ in
            try Self.geminiTextResponse("Hola creadores. [pause] Hoy mejoramos el sonido.")
        }
        let translated = try await translateService.transformScript(
            action: .translateSpoken,
            scriptText: "Hello creators. [pause] Today we improve sound.",
            targetLanguage: "Spanish",
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(translated.action, .translateSpoken)
        XCTAssertEqual(translated.stageCueCount, 1)

        do {
            _ = try await translateService.transformScript(
                action: .translateSpoken,
                scriptText: "Hello creators.",
                targetLanguage: "   ",
                snapshot: enabledSnapshot
            )
            XCTFail("Expected invalidConfiguration for blank target language")
        } catch let err as GeminiAPIError {
            if case .invalidConfiguration = err { /* expected */ } else {
                XCTFail("Expected invalidConfiguration, got \(err)")
            }
        }
        XCTAssertEqual(translateTransport.requestCount, 1)

        // Rewrite hard lines with SpeakabilityDiagnostics passed into prompt
        let diag = SpeakabilityDiagnostic(
            id: "diag-1",
            kind: .breathTrap,
            severity: .warning,
            utf16Range: NSRange(location: 0, length: 40),
            headline: "28-word sentence exceeds one breath",
            explanation: "Split into two crisp sentences.",
            suggestion: "Add a period after clause one.",
            spokenWordCount: 28,
            estimatedLineCount: 3,
            suggestedSplitUTF16Offset: 20
        )
        let (rewriteService, rewriteTransport) = makeService { _ in
            try Self.geminiTextResponse("Keep sentences crisp. Your audience stays locked in.")
        }
        let rewritten = try await rewriteService.transformScript(
            action: .rewriteHardLines,
            scriptText: "This is a very long sentence that keeps going and going without giving the presenter any natural breath break.",
            speakabilityDiagnostics: [diag],
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(rewritten.action, .rewriteHardLines)
        let rewriteBody = String(data: rewriteTransport.recordedRequests.first?.body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(rewriteBody.contains("28-word sentence exceeds one breath"))
    }

    func testTransformRejectsInvalidActionAndOversizedScript() async {
        let (service, transport) = makeService { _ in
            try Self.geminiTextResponse("Unused")
        }

        do {
            _ = try await service.transformScript(
                action: .draftFromBrief,
                scriptText: "Existing text",
                snapshot: enabledSnapshot
            )
            XCTFail("Expected invalidConfiguration")
        } catch let err as GeminiAPIError {
            if case .invalidConfiguration = err { /* expected */ } else {
                XCTFail("Wrong error: \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let hugeScript = String(repeating: "word ", count: 30_000)
        do {
            _ = try await service.transformScript(
                action: .shortsCutdown,
                scriptText: hugeScript,
                snapshot: enabledSnapshot
            )
            XCTFail("Expected invalidConfiguration for oversized script")
        } catch let err as GeminiAPIError {
            if case .invalidConfiguration = err { /* expected */ } else {
                XCTFail("Wrong error: \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(transport.requestCount, 0)
    }

    // MARK: - Suggest Hooks

    func testSuggestHooksDecodesCapsToThreeIncludesExistingHooksAndSanitizesControlChars() async throws {
        let jsonBody = """
        {
          "hooks": [
            {"angle": "Curiosity Gap\\u202E", "hookText": "Most creators lose half their viewers before second five.", "rationale": "Opens with a concrete stakes tension.", "estimatedSeconds": 5},
            {"angle": "Bold Claim", "hookText": "One audio tweak doubles perceived video quality.", "rationale": "Direct value promise.", "estimatedSeconds": 99},
            {"angle": "Story Cold Open", "hookText": "Last Tuesday I scrapped an entire shoot after hearing one echo.", "rationale": "Relatable studio story.", "estimatedSeconds": 1},
            {"angle": "Extra Fourth", "hookText": "Should be ignored because we cap at 3.", "rationale": "Overflow item.", "estimatedSeconds": 8}
          ]
        }
        """
        let (service, transport) = makeService { _ in
            try Self.geminiTextResponse(jsonBody)
        }

        let pack = try await service.suggestHooks(
            scriptText: "Today we fix room echo with simple acoustic placement and microphone gain staging.",
            scriptTitle: "Studio Audio Guide",
            existingHooks: ["Already tried this opening hook."],
            targetWPM: 150,
            snapshot: enabledSnapshot
        )

        XCTAssertEqual(pack.hooks.count, 3)
        XCTAssertEqual(pack.hooks[0].angle, "Curiosity Gap") // bidi override stripped
        XCTAssertEqual(pack.hooks[1].estimatedSeconds, 30)   // upper clamp
        XCTAssertEqual(pack.hooks[2].estimatedSeconds, 3)    // lower clamp
        let reqBody = String(data: transport.recordedRequests.first?.body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(reqBody.contains("Already tried this opening hook."))

        // Empty hooks array throws invalidResponse
        let (emptyHookService, _) = makeService { _ in
            try Self.geminiTextResponse(#"{"hooks":[]}"#)
        }
        do {
            _ = try await emptyHookService.suggestHooks(
                scriptText: "Body text here.",
                scriptTitle: "Title",
                snapshot: enabledSnapshot
            )
            XCTFail("Expected invalidResponse for empty hooks")
        } catch let err as GeminiAPIError {
            if case .invalidResponse = err { /* expected */ } else {
                XCTFail("Expected invalidResponse, got \(err)")
            }
        }
    }

    // MARK: - Auto-Extract Pronunciations

    func testExtractPronunciationsDeduplicatesAndConvertsToDictionaryEntries() async throws {
        let jsonBody = """
        {
          "entries": [
            {"term": "Kubernetes", "displayPhoneticHint": "KOO-ber-NET-eez", "spokenAlias": "koo ber net eez", "asrAliases": ["cooper netties", "kube net ease"], "ipa": "ˌkuːbərˈnɛtiːz", "notes": "Stress on third syllable"},
            {"term": "kubernetes", "displayPhoneticHint": "duplicate ignored", "spokenAlias": "", "asrAliases": [], "notes": ""},
            {"term": "SQLite", "displayPhoneticHint": "ESS-kyoo-EL-ite", "spokenAlias": "sequel lite", "asrAliases": ["see quill light"], "notes": "Already in dictionary"},
            {"term": "PostgreSQL", "displayPhoneticHint": "POST-gres-kyoo-EL", "spokenAlias": "post gress cue el", "asrAliases": ["post grass"], "notes": "Open source DB"}
          ]
        }
        """
        let (service, _) = makeService { _ in
            try Self.geminiTextResponse(jsonBody)
        }

        let pack = try await service.extractPronunciations(
            scriptText: "We run Kubernetes with SQLite locally and PostgreSQL in production.",
            localeIdentifier: "en-US",
            existingTerms: ["sqlite"],
            snapshot: enabledSnapshot
        )

        XCTAssertEqual(pack.suggestions.count, 2)
        XCTAssertEqual(pack.suggestions.map(\.term), ["Kubernetes", "PostgreSQL"])

        let scriptID = UUID()
        var dict = PronunciationDictionary()
        for item in pack.suggestions {
            dict.upsert(item.toPronunciationEntry(localeIdentifier: "en-US", scope: .project(scriptID)))
        }
        XCTAssertEqual(dict.activeEntries.count, 2)
        XCTAssertEqual(dict.activeEntries.first(where: { $0.term == "Kubernetes" })?.displayPhoneticHint, "KOO-ber-NET-eez")
    }

    // MARK: - Pre-Shoot Pacing Critique

    func testCritiquePacingClampsUnknownDifficultyAndCapsHotspots() async throws {
        let jsonBody = """
        {
          "overallVerdict": "Strong conversational rhythm with two dense mid-section sentences.",
          "energyArcSummary": "Punchy opening hook, steady instructional middle, crisp CTA close.",
          "estimatedDifficulty": "Extreme",
          "hotspots": [
            {"excerpt": "Line 1", "issue": "Long breath span", "coachingTip": "Split after comma"},
            {"excerpt": "Line 2", "issue": "Sibilance cluster", "coachingTip": "Swap phrasing"},
            {"excerpt": "Line 3", "issue": "Fast transition", "coachingTip": "Add [pause]"},
            {"excerpt": "Line 4", "issue": "Abrupt close", "coachingTip": "Slow last 4 words"},
            {"excerpt": "Line 5", "issue": "Overflow", "coachingTip": "Trimmed by cap"}
          ]
        }
        """
        let (service, _) = makeService { _ in
            try Self.geminiTextResponse(jsonBody)
        }

        let critique = try await service.critiquePacing(
            scriptText: "Welcome back creators. Let us test pacing.",
            targetWPM: 150,
            speakabilitySummary: "Good (2 issues)",
            snapshot: enabledSnapshot
        )

        XCTAssertEqual(critique.estimatedDifficulty, "Moderate")
        XCTAssertEqual(critique.hotspots.count, 4)
        XCTAssertFalse(critique.overallVerdict.isEmpty)
    }

    // MARK: - Line Diff & Spoken Word Count

    func testDiffEngineHandlesLCSAndLargeScriptLinearFallback() {
        let diffs = AIScriptDiffEngine.computeLineDiff(
            original: "Line A\nOld Line B\nLine C",
            proposed: "Line A\nNew Line B\nLine C\nLine D"
        )
        XCTAssertEqual(diffs.map(\.kind), [.unchanged, .removed, .added, .unchanged, .added])

        let bigOld = (0..<210).map { "Sentence number \($0)." }.joined(separator: "\n")
        var bigNewLines = (0..<210).map { "Sentence number \($0)." }
        bigNewLines[100] = "Edited middle sentence."
        let bigDiffs = AIScriptDiffEngine.computeLineDiff(
            original: bigOld,
            proposed: bigNewLines.joined(separator: "\n")
        )
        XCTAssertTrue(bigDiffs.contains(where: { $0.kind == .removed && $0.text == "Sentence number 100." }))
        XCTAssertTrue(bigDiffs.contains(where: { $0.kind == .added && $0.text == "Edited middle sentence." }))
        XCTAssertEqual(bigDiffs.filter { $0.kind == .unchanged }.count, 209)
    }

    func testSpokenWordCountExcludesStageCuesButCountsLockedBlockWords() {
        let text = "Hello creators [pause] [smile] [LOCKED: Read these four words] today."
        // Spoken words: Hello, creators, Read, these, four, words, today -> 7
        XCTAssertEqual(ScriptAIService.spokenWordCount(text), 7)
    }
}
