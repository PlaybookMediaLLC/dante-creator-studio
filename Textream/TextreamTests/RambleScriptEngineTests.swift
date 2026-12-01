//
//  RambleScriptEngineTests.swift
//  TextreamTests
//
//  Comprehensive adversarial unit tests for the Voice-First "Ramble -> Teleprompter Script"
//  engine (Issue #28):
//  - Locale-gated, quote-protected, unit-protected filler stripping + lossless raw diff
//  - Explicit repair markers & anti-anaphora false-start collapsing
//  - Whisper artifact & unbalanced/nested bracket defense + AI output sanitization
//  - Grapheme tokenization, numbers/currency/versions, CJK/RTL, Knuth-Plass DP wrapping
//  - O(1) runtime estimator, truthful Fit/SlightlyOver/OverBudget status, [pause] accounting
//  - Pinned-raw RambleDraftHistory & RambleDraftSession edit preservation
//  - LocalLLMEndpointValidator adversarial CIDR/SSRF matrix + URLProtocol transport security
//  - RambleTokenBudgeter 4,096-token chunking & ScriptLibraryStore atomic targetWPM persistence
//

import Foundation
import XCTest
@testable import Textream

// MARK: - URLProtocol Stub for LocalLLMTransportDelegate Security Tests

private nonisolated final class RambleStubURLProtocol: URLProtocol {
    nonisolated struct ResponsePlan {
        let statusCode: Int
        let headers: [String: String]
        let chunks: [Data]
    }

    nonisolated(unsafe) static var handler: ((URLRequest) -> ResponsePlan)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let plan = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: plan.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: plan.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in plan.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class RambleScriptEngineTests: XCTestCase {

    private let englishFormat = RambleTargetFormat(presetID: .shortsReels, targetWPM: 165, targetDurationSeconds: 60)
    private let noWrapNoCueOptions = RambleCleanupOptions(
        stripFillerWords: true,
        collapseFalseStarts: true,
        breakIntoTeleprompterLines: false,
        insertStageCues: false,
        localeIdentifier: "en-US"
    )

    // MARK: - 1. Filler Precision, Locale, Quote & Unit Safety

    func testFillerPrecisionPreservesUnitsAbbreviationsImperativesQuotesAndNonEnglishLocales() {
        // Units & abbreviations: 50 mm, ER, 100 Ah
        let technical = "Mount the 50 mm lens, check the 100 Ah battery, and visit the ER if needed."
        let techResult = RambleScriptEngine.transform(
            rawTranscript: technical,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertTrue(techResult.cleanedText.contains("50 mm lens"))
        XCTAssertTrue(techResult.cleanedText.contains("100 Ah battery"))
        XCTAssertTrue(techResult.cleanedText.contains("the ER"))
        XCTAssertEqual(techResult.summary.fillersRemovedCount, 0)

        // Creator CTA imperative: "Like, comment, and subscribe"
        let cta = "Like, comment, and subscribe for weekly camera tests."
        let ctaResult = RambleScriptEngine.transform(
            rawTranscript: cta,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertTrue(ctaResult.cleanedText.lowercased().hasPrefix("like, comment, and subscribe"))
        XCTAssertEqual(ctaResult.summary.fillersRemovedCount, 0)

        // Quoted fillers stay untouched
        let quoted = #"Stop saying "um" and "like" on camera."#
        let quotedResult = RambleScriptEngine.transform(
            rawTranscript: quoted,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertTrue(quotedResult.cleanedText.contains(#""um""#))
        XCTAssertTrue(quotedResult.cleanedText.contains(#""like""#))
        XCTAssertEqual(quotedResult.summary.fillersRemovedCount, 0)

        // Semantic "you know" / "I mean" / "actually"
        let semantic = "Do you know how this actually works? I mean it, right now."
        let semanticResult = RambleScriptEngine.transform(
            rawTranscript: semantic,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertTrue(semanticResult.cleanedText.contains("Do you know"))
        XCTAssertTrue(semanticResult.cleanedText.contains("I mean it"))

        // German locale: "Er" ("he") and "um" ("at") are core grammar, NEVER English fillers!
        let german = "Er hat um 10 Uhr angerufen."
        var germanOptions = noWrapNoCueOptions
        germanOptions.localeIdentifier = "de-DE"
        let germanResult = RambleScriptEngine.transform(
            rawTranscript: german,
            format: englishFormat,
            options: germanOptions
        )
        XCTAssertTrue(germanResult.cleanedText.contains("Er hat um 10 Uhr angerufen"))
        XCTAssertEqual(germanResult.summary.fillersRemovedCount, 0)
    }

    func testFillerStrippingRemovesTrueHesitationChainsWithLosslessDiff() {
        let raw = "Um, uh, you know, basically I want to, like, show you this setup."
        let result = RambleScriptEngine.transform(
            rawTranscript: raw,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertEqual(result.rawDiffSegments.map(\.text).joined(), raw, "Raw diff segments must reconstruct the raw transcript losslessly")
        XCTAssertGreaterThanOrEqual(result.summary.fillersRemovedCount, 4)
        XCTAssertFalse(result.cleanedText.lowercased().contains(" um "))
        XCTAssertFalse(result.cleanedText.lowercased().contains(" uh "))
        XCTAssertTrue(result.cleanedText.contains("show you this setup"))
    }

    // MARK: - 2. Repair Markers (Safe vs True Self-Corrections)

    func testRepairMarkersPreserveNormalApologiesAndHooksWhileCollapsingTrueRepairs() {
        let safeApology = "I'm sorry, I couldn't resist trying this lens."
        let apologyRes = RambleScriptEngine.transform(
            rawTranscript: safeApology,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertTrue(apologyRes.cleanedText.contains("I'm sorry"))
        XCTAssertTrue(apologyRes.cleanedText.contains("couldn't resist"))

        let safeHook = "Wait, before you buy a new camera, watch this breakdown."
        let hookRes = RambleScriptEngine.transform(
            rawTranscript: safeHook,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertTrue(hookRes.cleanedText.contains("Wait, before you buy"))

        let trueRepair = "We launched on Tuesday — wait no, we launched on Wednesday."
        let repairRes = RambleScriptEngine.transform(
            rawTranscript: trueRepair,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertFalse(repairRes.cleanedText.contains("Tuesday"))
        XCTAssertFalse(repairRes.cleanedText.lowercased().contains("wait no"))
        XCTAssertTrue(repairRes.cleanedText.contains("launched on Wednesday"))
        XCTAssertGreaterThanOrEqual(repairRes.summary.falseStartsCollapsedCount, 1)
    }

    // MARK: - 3. False-Start Collapsing vs Intentional Rhetoric (Anti-Anaphora)

    func testFalseStartCollapsingPreservesRhetoricAndCollapsesTrueStutters() {
        let anaphora = "You don't need a studio, you don't need a crew, you don't need a budget."
        let anaphoraRes = RambleScriptEngine.transform(
            rawTranscript: anaphora,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertTrue(anaphoraRes.cleanedText.contains("studio"))
        XCTAssertTrue(anaphoraRes.cleanedText.contains("crew"))
        XCTAssertTrue(anaphoraRes.cleanedText.contains("budget"))

        let idioms = [
            "What you see is what you get.",
            "Step by step we refine the shot.",
            "Never, never give up on great lighting.",
            "I know that that works cleanly.",
            "I went to the store and to the park."
        ]
        for sentence in idioms {
            let res = RambleScriptEngine.transform(
                rawTranscript: sentence,
                format: englishFormat,
                options: noWrapNoCueOptions
            )
            XCTAssertEqual(res.summary.falseStartsCollapsedCount, 0, "Should preserve rhetorical idiom: \(sentence)")
        }

        // True restarts & stutters
        let restart = "Today I want to build — um, today I want to show you our studio."
        let restartRes = RambleScriptEngine.transform(
            rawTranscript: restart,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertFalse(restartRes.cleanedText.contains("build"))
        XCTAssertTrue(restartRes.cleanedText.contains("show you our studio"))
        XCTAssertGreaterThanOrEqual(restartRes.summary.falseStartsCollapsedCount, 1)

        let stutter = "The the camera is pro- probably ready if you record a if you record in 4K."
        let stutterRes = RambleScriptEngine.transform(
            rawTranscript: stutter,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertFalse(stutterRes.cleanedText.lowercased().contains("the the"))
        XCTAssertFalse(stutterRes.cleanedText.contains("pro-"))
        XCTAssertTrue(stutterRes.cleanedText.contains("probably ready"))
        XCTAssertTrue(stutterRes.cleanedText.contains("if you record in 4K"))
    }

    // MARK: - 4. Whisper Artifacts, Bracket Defense & AI Sanitizer

    func testWhisperArtifactsAndUnbalancedNestedBracketsAreSanitizedSafely() {
        let raw = "[BLANK_AUDIO] (silence) Check item [1 for lighting and [hook [loud]] keep rolling cleanly."
        let res = RambleScriptEngine.transform(
            rawTranscript: raw,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertFalse(res.cleanedText.contains("BLANK_AUDIO"))
        XCTAssertFalse(res.cleanedText.contains("(silence)"))
        // PromptScript must still see trailing spoken words (unbalanced bracket must not swallow text!)
        let promptScript = PromptScript(res.cleanedText)
        XCTAssertTrue(promptScript.text.contains("keep rolling cleanly"))
        XCTAssertFalse(RambleRuntimeEstimate.measure(text: res.cleanedText, format: englishFormat).hasUnbalancedBrackets)
    }

    func testSanitizeRefinedOutputStripsMarkdownBidiPreamblesAndRejectsRunawayHallucination() {
        let aiOutput = """
        Here is your tightened script:
        ```markdown
        # Hook
        - [ ] **Start strong** with [Dante](https://example.com) and \u{202E}clean\u{202C} pacing.
        ```
        """
        let sanitized = RambleScriptEngine.sanitizeRefinedOutput(
            aiOutput,
            sourceText: "Start strong with Dante and clean pacing for every single take.",
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertNotNil(sanitized)
        if let cleaned = sanitized {
            XCTAssertFalse(cleaned.contains("Here is your"))
            XCTAssertFalse(cleaned.contains("```"))
            XCTAssertFalse(cleaned.contains("# Hook"))
            XCTAssertFalse(cleaned.contains("https://example.com"))
            XCTAssertFalse(cleaned.contains("\u{202E}"))
            XCTAssertTrue(cleaned.contains("Start strong"))
        }

        // Runaway 3x hallucination rejection
        let shortSource = "Keep your eyes on the lens and speak naturally."
        let runaway = Array(repeating: shortSource, count: 5).joined(separator: " ")
        XCTAssertNil(
            RambleScriptEngine.sanitizeRefinedOutput(
                runaway,
                sourceText: shortSource,
                format: englishFormat,
                options: noWrapNoCueOptions
            )
        )
    }

    // MARK: - 5. Tokenization, CJK, RTL & Knuth-Plass DP Line Breaking

    func testTokenizationNumbersEmojiCJKAndRTL() {
        let mixed = "Spend $1,000 on iOS 26.0 with Dr. Smith 🔥👨‍👩‍👧‍👦 today."
        let res = RambleScriptEngine.transform(
            rawTranscript: mixed,
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        XCTAssertTrue(res.cleanedText.contains("$1,000"))
        XCTAssertTrue(res.cleanedText.contains("iOS 26.0"))
        XCTAssertTrue(res.cleanedText.contains("Dr. Smith"))
        XCTAssertTrue(res.cleanedText.contains("🔥👨‍👩‍👧‍👦"))

        // CJK natural reduplication preserved
        var zhOptions = noWrapNoCueOptions
        zhOptions.localeIdentifier = "zh-CN"
        let zh = "谢谢大家看看这个镜头效果。"
        let zhRes = RambleScriptEngine.transform(rawTranscript: zh, format: englishFormat, options: zhOptions)
        XCTAssertTrue(zhRes.cleanedText.contains("谢谢"))
        XCTAssertTrue(zhRes.cleanedText.contains("看看"))

        // Arabic RTL punctuation preserved
        var arOptions = noWrapNoCueOptions
        arOptions.localeIdentifier = "ar-SA"
        let ar = "مرحبا بكم، هل الصوت واضح؟ نعم؛ لنبدأ الآن."
        let arRes = RambleScriptEngine.transform(rawTranscript: ar, format: englishFormat, options: arOptions)
        XCTAssertTrue(arRes.cleanedText.contains("،"))
        XCTAssertTrue(arRes.cleanedText.contains("؟"))
        XCTAssertTrue(arRes.cleanedText.contains("؛"))
    }

    func testKnuthPlassLineWrappingBalancesSeventeenAndThirtyThreeWordLines() {
        let wrapOptions = RambleCleanupOptions(
            stripFillerWords: false,
            collapseFalseStarts: false,
            breakIntoTeleprompterLines: true,
            insertStageCues: false,
            targetWordsPerLineRange: 10...16,
            localeIdentifier: "en-US"
        )

        let words17 = (1...17).map { "word\($0)" }.joined(separator: " ") + "."
        let res17 = RambleScriptEngine.transform(rawTranscript: words17, format: englishFormat, options: wrapOptions)
        let lines17 = res17.cleanedText.split(separator: "\n").map { $0.split(separator: " ").count }
        XCTAssertEqual(lines17.count, 2, "17 words should split into 2 balanced lines instead of a 16+1 orphan")
        XCTAssertGreaterThanOrEqual(lines17.min() ?? 0, 7)
        XCTAssertLessThanOrEqual(lines17.max() ?? 99, 11)

        let words33 = (1...33).map { "term\($0)" }.joined(separator: " ") + "."
        let res33 = RambleScriptEngine.transform(rawTranscript: words33, format: englishFormat, options: wrapOptions)
        let lines33 = res33.cleanedText.split(separator: "\n").map { $0.split(separator: " ").count }
        XCTAssertEqual(lines33.count, 3, "33 words should split into 3 balanced lines (~11+11+11)")
        for count in lines33 {
            XCTAssertTrue((9...13).contains(count), "Expected balanced line around 11 words, got \(count)")
        }
    }

    // MARK: - 6. Runtime Estimator, [pause] Accounting & CJK 2.2x Scaling

    func testRuntimeEstimatorTruthfulFitsPauseCuesAndCJKScaling() {
        // 165 words @ 165 WPM = exact 60s -> .fits
        let exact60Text = (1...165).map { "word\($0)" }.joined(separator: " ")
        let est60 = RambleRuntimeEstimate.measure(text: exact60Text, format: englishFormat)
        XCTAssertEqual(est60.spokenWordCount, 165)
        XCTAssertEqual(est60.estimatedSeconds, 60)
        XCTAssertEqual(est60.fitStatus, .fits)
        XCTAssertTrue(est60.badgeText.contains("Fits 60s"))

        // Adding [pause] cues adds transparent pause time -> 62s -> .slightlyOver with wordsToTrim >= 1
        let withPauses = exact60Text + " [pause] [pause]"
        let estPauses = RambleRuntimeEstimate.measure(text: withPauses, format: englishFormat)
        XCTAssertEqual(estPauses.pauseCueCount, 2)
        XCTAssertGreaterThan(estPauses.estimatedSeconds, 60)
        XCTAssertEqual(estPauses.fitStatus, .slightlyOver)
        XCTAssertGreaterThanOrEqual(estPauses.wordsToTrim, 1)

        // 179 words @ 165 WPM (~65s) must NEVER be .fits
        let over65Text = (1...179).map { "word\($0)" }.joined(separator: " ")
        let est65 = RambleRuntimeEstimate.measure(text: over65Text, format: englishFormat)
        XCTAssertNotEqual(est65.fitStatus, .fits)
        XCTAssertGreaterThan(est65.estimatedSeconds, 60)

        // Parity with ScriptMetrics.measure on plain Latin text
        let metrics = ScriptMetrics.measure(text: exact60Text, wordsPerMinute: 165)
        XCTAssertEqual(est60.spokenWordCount, metrics.spokenWordCount)
        XCTAssertEqual(est60.spokenSeconds, metrics.estimatedSeconds)

        // CJK 2.2x CPM scaling: 330 CJK characters @ 150 WPM (~330 CPM) ~= 60s (NOT 132s!)
        let cjkFormat = RambleTargetFormat(presetID: .shortsReels, targetWPM: 150, targetDurationSeconds: 60)
        let cjk330 = String(repeating: "镜", count: 330)
        let estCJK = RambleRuntimeEstimate.measure(text: cjk330, format: cjkFormat)
        XCTAssertEqual(estCJK.spokenWordCount, 330)
        XCTAssertTrue((55...65).contains(estCJK.estimatedSeconds), "Expected ~60s for 330 CJK chars at 150 WPM (2.2x CPM), got \(estCJK.estimatedSeconds)s")
    }

    // MARK: - 7. RambleDraftHistory & RambleDraftSession

    func testDraftHistoryPinnedRawSurvivesOverflowAndSessionPreservesManualEdits() {
        var history = RambleDraftHistory(rawTranscript: "Raw um baseline", initialCleanedText: "Raw baseline")
        for i in 1...40 {
            history.push(text: "Revision \(i)", label: "Edit \(i)", source: .manualEdit)
        }
        XCTAssertLessThanOrEqual(history.intermediateRevisions.count, RambleDraftHistory.maxIntermediateRevisions)
        XCTAssertEqual(history.restoreRaw(), "Raw um baseline")
        XCTAssertTrue(history.isAtRaw)

        var session = RambleDraftSession(
            rawTranscript: "Um, today I want to show you our studio setup cleanly.",
            format: englishFormat,
            options: noWrapNoCueOptions
        )
        session.applyManualEdit("My custom hand-edited intro line.")
        // Changing slider or preset must NEVER clobber manual edits
        session.setTargetDuration(seconds: 90)
        session.selectPreset(.youtubeStudio)
        XCTAssertEqual(session.editableText, "My custom hand-edited intro line.")

        // Toggling cleanup flushes the manual edit into history first so Undo recovers it!
        var toggled = session.options
        toggled.stripFillerWords = false
        session.updateCleanupOptions(toggled, changeLabel: "Kept Fillers")
        session.undoPass()
        XCTAssertEqual(session.editableText, "My custom hand-edited intro line.")

        // Deterministic Tighten is idempotent once within budget
        let longRaw = (1...220).map { "sentence\($0) works." }.joined(separator: " ")
        var tightenSession = RambleDraftSession(
            rawTranscript: longRaw,
            format: RambleTargetFormat(presetID: .shortsReels, targetWPM: 165, targetDurationSeconds: 30),
            options: noWrapNoCueOptions
        )
        XCTAssertTrue(tightenSession.applyDeterministicTighten())
        let afterFirst = tightenSession.editableText
        XCTAssertFalse(tightenSession.applyDeterministicTighten(), "Second Tighten should be a no-op once within budget")
        XCTAssertEqual(tightenSession.editableText, afterFirst)
    }

    // MARK: - 8. LocalLLMEndpointValidator Adversarial SSRF Matrix & Transport Security

    func testLocalLLMEndpointValidatorAdversarialMatrix() {
        // Loopback defaults allowed
        XCTAssertNoThrow(try LocalLLMEndpointValidator.validate("http://127.0.0.1:11434/v1/chat/completions", policy: .loopbackOnly).get())
        XCTAssertNoThrow(try LocalLLMEndpointValidator.validate("http://localhost:1234/v1/chat/completions", policy: .loopbackOnly).get())
        XCTAssertNoThrow(try LocalLLMEndpointValidator.validate("http://[::1]:11434/v1/chat/completions", policy: .loopbackOnly).get())

        // Private LAN blocked under default loopbackOnly, allowed when opt-in LAN enabled
        XCTAssertThrowsError(try LocalLLMEndpointValidator.validate("http://192.168.1.50:11434/v1/chat/completions", policy: .loopbackOnly).get())
        XCTAssertNoThrow(try LocalLLMEndpointValidator.validate("http://192.168.1.50:11434/v1/chat/completions", policy: .loopbackAndPrivateLAN).get())
        XCTAssertNoThrow(try LocalLLMEndpointValidator.validate("http://10.0.0.12:11434/v1/chat/completions", policy: .loopbackAndPrivateLAN).get())
        XCTAssertNoThrow(try LocalLLMEndpointValidator.validate("http://172.16.4.9:11434/v1/chat/completions", policy: .loopbackAndPrivateLAN).get())
        XCTAssertNoThrow(try LocalLLMEndpointValidator.validate("http://mac-studio.local:11434/v1/chat/completions", policy: .loopbackAndPrivateLAN).get())

        // Adversarial bypasses ALWAYS rejected under BOTH policies
        let forbiddenEndpoints = [
            "http://169.254.169.254:80/v1/chat/completions",
            "http://[::ffff:169.254.169.254]:11434/v1/chat/completions",
            "http://[::ffff:8.8.8.8]:11434/v1/chat/completions",
            "http://0.0.0.0:11434/v1/chat/completions",
            "http://100.64.0.1:11434/v1/chat/completions",
            "http://2130706433:11434/v1/chat/completions",
            "http://0177.0.0.1:11434/v1/chat/completions",
            "http://0x7f000001:11434/v1/chat/completions",
            "http://127.1:11434/v1/chat/completions",
            "http://[fe80::1%25en0]:11434/v1/chat/completions",
            "http://evil.localhost:11434/v1/chat/completions",
            "http://user:pass@127.0.0.1:11434/v1/chat/completions",
            "http://127.0.0.1:22/v1/chat/completions",
            "http://127.0.0.1:11434/v1/chat/completions?foo=bar",
            "http://127.0.0.1:11434/v1/../admin",
            "https://api.openai.com/v1/chat/completions",
            "file:///etc/passwd"
        ]
        for bad in forbiddenEndpoints {
            XCTAssertThrowsError(
                try LocalLLMEndpointValidator.validate(bad, policy: .loopbackOnly).get(),
                "Must reject \(bad) under loopbackOnly"
            )
            XCTAssertThrowsError(
                try LocalLLMEndpointValidator.validate(bad, policy: .loopbackAndPrivateLAN).get(),
                "Must reject \(bad) under loopbackAndPrivateLAN"
            )
        }
    }

    func testLocalLLMTransportBlocksRedirectsCapsStreamingPayloadAndHandlesEarlyCancel() async throws {
        defer { RambleStubURLProtocol.handler = nil }
        let cap = 256 * 1024
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RambleStubURLProtocol.self]
        let delegate = LocalLLMTransportDelegate(maxBytes: cap, policy: .loopbackOnly)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let url = URL(string: "http://127.0.0.1:11434/v1/chat/completions")!

        // 1. Streaming > 256 KiB payload is aborted mid-stream
        RambleStubURLProtocol.handler = { _ in
            let chunk = Data(repeating: 0x41, count: 64 * 1024)
            return RambleStubURLProtocol.ResponsePlan(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                chunks: Array(repeating: chunk, count: 6) // 384 KiB > 256 KiB cap
            )
        }

        do {
            _ = try await delegate.perform(request: URLRequest(url: url), session: session)
            XCTFail("Expected responseTooLarge when server streams > 256 KiB")
        } catch let err as RambleRefinementError {
            XCTAssertEqual(err, .responseTooLarge(maxBytes: cap))
        }

        // 2. HTTP 302 redirect is rejected outright with .redirectBlocked
        let delegate2 = LocalLLMTransportDelegate(maxBytes: cap, policy: .loopbackOnly)
        let session2 = URLSession(configuration: config, delegate: delegate2, delegateQueue: nil)
        defer { session2.invalidateAndCancel() }

        RambleStubURLProtocol.handler = { _ in
            RambleStubURLProtocol.ResponsePlan(
                statusCode: 302,
                headers: ["Location": "http://169.254.169.254/latest/meta-data/"],
                chunks: []
            )
        }
        do {
            _ = try await delegate2.perform(request: URLRequest(url: url), session: session2)
            XCTFail("Expected redirectBlocked on HTTP 302")
        } catch let err as RambleRefinementError {
            XCTAssertEqual(err, .redirectBlocked)
        }

        // 3. Pre-cancelled task immediately throws CancellationError without hanging continuation
        let delegate3 = LocalLLMTransportDelegate(maxBytes: cap, policy: .loopbackOnly)
        let session3 = URLSession(configuration: config, delegate: delegate3, delegateQueue: nil)
        defer { session3.invalidateAndCancel() }
        let cancelledTask = Task { () throws -> Data in
            try? await Task.sleep(for: .milliseconds(5))
            let (data, _) = try await delegate3.perform(request: URLRequest(url: url), session: session3)
            return data
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected CancellationError for cancelled task")
        } catch is CancellationError {
            // Expected
        }
    }

    func testIPv6LoopbackEndpointProducesValidUnescapedBracketedURL() throws {
        let validated = try LocalLLMEndpointValidator.validate(
            "http://[::1]:11434/v1/chat/completions",
            policy: .loopbackOnly
        ).get()
        XCTAssertEqual(validated.baseURL.absoluteString, "http://[::1]:11434/v1")
        XCTAssertEqual(validated.chatEndpointURL.absoluteString, "http://[::1]:11434/v1/chat/completions")
        XCTAssertEqual(validated.apiStyle, .openAICompatible)
        XCTAssertFalse(validated.baseURL.absoluteString.contains("%3A"))
    }

    func testStraightQuotesSurviveDefaultLineWrappingAndTier2PhraseTightenMatches() {
        let wrapOptions = RambleCleanupOptions(
            stripFillerWords: true,
            collapseFalseStarts: true,
            breakIntoTeleprompterLines: true,
            insertStageCues: false,
            localeIdentifier: "en-US"
        )
        let quoted = #"Stop saying "um" and "like" when recording your intro."#
        let wrapped = RambleScriptEngine.transform(rawTranscript: quoted, format: englishFormat, options: wrapOptions)
        XCTAssertTrue(wrapped.cleanedText.contains(#""um""#), "Closing straight quote must attach to um, got: \(wrapped.cleanedText)")
        XCTAssertTrue(wrapped.cleanedText.contains(#""like""#), "Closing straight quote must attach to like, got: \(wrapped.cleanedText)")

        let wordy = "Basically, this lens works, right, in order to save time."
        let tightened = RambleScriptEngine.tightenToTargetBudget(text: wordy, format: englishFormat, options: noWrapNoCueOptions)
        XCTAssertFalse(tightened.lowercased().contains("basically"))
        XCTAssertFalse(tightened.lowercased().contains(", right,"))
        XCTAssertFalse(tightened.lowercased().contains("in order to"))
        XCTAssertTrue(tightened.hasPrefix("This lens works"), "Expected sentence-initial capitalization after stripping 'Basically, ', got: \(tightened)")
    }

    func testTokenBudgeterChunksLongEnglishAndCJKTranscriptsFor4096Context() {
        let englishParagraphs = (1...18).map { idx in
            "Paragraph \(idx) " + (1...50).map { "word\($0)" }.joined(separator: " ") + "."
        }.joined(separator: "\n\n")
        let englishChunks = RambleTokenBudgeter.splitIntoChunks(englishParagraphs, maxInputTokens: 400)
        XCTAssertGreaterThan(englishChunks.count, 1)
        for chunk in englishChunks {
            XCTAssertLessThanOrEqual(RambleTokenBudgeter.estimatedTokenCount(for: chunk), 500)
        }

        let cjkLong = String(repeating: "这是一段用于测试本地模型上下文长度限制的中文口播稿。", count: 100)
        let cjkChunks = RambleTokenBudgeter.splitIntoChunks(cjkLong, maxInputTokens: 400)
        XCTAssertGreaterThan(cjkChunks.count, 1)
        XCTAssertEqual(cjkChunks.joined(), cjkLong)
    }

    // MARK: - 9. ScriptLibraryStore Atomic targetWPM Persistence

    @MainActor
    func testScriptLibraryStoreCreateScriptPersistsCustomTargetWPMInSingleWrite() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-ramble-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("scripts.json")
        let persistence = ScriptLibraryPersistence(fileURL: fileURL)
        let store = ScriptLibraryStore(persistence: persistence, notifyService: false)

        let created = store.createScript(
            title: "Ramble Short",
            pages: ["Keep your eyes locked on the lens."],
            presetID: .shortsReels,
            targetWPM: 185
        )
        XCTAssertEqual(created.presetID, .shortsReels)
        XCTAssertEqual(created.targetWPM, 185)

        let reloaded = ScriptLibraryStore(persistence: persistence, notifyService: false)
        let fetched = reloaded.scripts.first(where: { $0.id == created.id })
        XCTAssertEqual(fetched?.targetWPM, 185)
        XCTAssertEqual(fetched?.presetID, .shortsReels)
    }
}
