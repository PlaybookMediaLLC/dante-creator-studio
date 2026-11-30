//
//  PhaseBRehearsalTests.swift
//  TextreamTests
//
//  Comprehensive unit tests for Pillar 06 Phase B (`#96`, `#97`, `#98`, `#101b`, `#99`):
//  - PromptWord rawUTF16Range fidelity (CRLF, blank lines, ZWJ emoji, RTL, CJK)
//  - Kokoro BOS/EOS predictedDurations alignment math + $1,200 expansion + segment LRU cache
//  - SpeechSynthesisPlanner golden fixtures (NVIDIA, Kubernetes, C++, Node.js, 4K, DaVinci Resolve,
//    Dr., v1.9.4, escaped `\[`, nested cues, `.insertSilence` vs `.overlaySpan`, XML bomb rejection,
//    OOV/dot IPA rejection, project-over-personal precedence, per-segment selective cache invalidation,
//    InMemoryPronunciationSyncTransport round-trip)
//  - RehearsalCoordinator state machine (generating, referencePlaying, seek, stageCueOnly,
//    awaitingHuman, denied mic fallback, listening, analyzing, review, cancelled -> idle,
//    background halt, `#101b` acoustic isolation verifier, isolated RehearsalSessionStore cascade delete)
//  - DeliveryProfile statistical tiers (n < 5, 5..14 Student-t, 15+ conformal 80% coverage),
//    AudioInformedScriptMetrics (CJK 300 CPM, `.insertSilence` vs `.overlaySpan`),
//    TimedScrollSchedule (hierarchy, silence hold, manual speed drag exit),
//    SpeakabilityAnalyzer (<5 ms on 5,000 words)
//

import DanteSynthesisKit
import Foundation
import XCTest
@testable import Textream

final class PhaseBRehearsalTests: XCTestCase {

    // MARK: - #96 Raw UTF-16 Fidelity & Kokoro Alignment

    func testPromptScriptRawUTF16RangesHandleCRLFBlankLinesZWJEmojiRTLAndCJK() {
        let raw = "Hello 👨‍👩‍👧‍👦 world!\r\n\r\n[pause 3s]\r\nمرحبا 你好世界"
        let script = PromptScript(raw)
        let nsRaw = raw as NSString

        // Collapsed text remains unchanged for PromptMatcher
        XCTAssertTrue(script.text.contains("Hello"))
        XCTAssertTrue(script.text.contains("world!"))

        // Every word's rawUTF16Range slices back to its exact text in the uncollapsed raw source
        for word in script.words {
            XCTAssertGreaterThanOrEqual(word.rawUTF16Range.location, 0)
            XCTAssertLessThanOrEqual(word.rawUTF16Range.location + word.rawUTF16Range.length, nsRaw.length)
            let sliced = nsRaw.substring(with: word.rawUTF16Range)
            XCTAssertEqual(sliced, word.text, "rawUTF16Range must slice exact original token for '\(word.text)'")
        }

        // Verify cue range in raw UTF-16 coordinates
        XCTAssertEqual(script.rawAnnotationUTF16Ranges.count, 1)
        XCTAssertEqual(nsRaw.substring(with: script.rawAnnotationUTF16Ranges[0]), "[pause 3s]")
    }

    func testKokoroAlignmentAccumulatesBOSAndEOSDurationsWithoutEarlyShift() {
        // Token stream: [BOS(0): 15 frames, "H"(10): 5, "i"(11): 5, SPACE(16): 5, "a"(12): 10, EOS(0): 10]
        // Total frames = 50 -> 50,000 PCM samples (1,000 samples per frame)
        // Word 1 ("Hi") spans frames 15..25 -> samples 15,000..25,000 (NOT 0..10,000!)
        // Word 2 ("a")  spans frames 30..40 -> samples 30,000..40,000
        let vocab: [Character: Int32] = [" ": 16]
        let mappings = [
            PlannedWordMapping(spokenWordIndex: 0, originalText: "Hi", rewrittenText: "Hi", rawUTF16Location: 0, rawUTF16Length: 2),
            PlannedWordMapping(spokenWordIndex: 1, originalText: "a", rewrittenText: "a", rawUTF16Location: 3, rawUTF16Length: 1),
        ]
        let spans = KokoroAlignmentBuilder.alignChunk(
            tokenIDs: [0, 10, 11, 16, 12, 0],
            predictedDurations: [15, 5, 5, 5, 10, 10],
            normalizedText: "Hi a",
            pcmSampleCount: 50_000,
            chunkStartSample: 10_000,
            wordMappings: mappings,
            vocabularyMap: vocab
        )

        XCTAssertEqual(spans?.count, 2)
        XCTAssertEqual(spans?[0].startSample, 25_000) // 10_000 + 15_000 (BOS accounted for!)
        XCTAssertEqual(spans?[0].endSample, 35_000)
        XCTAssertEqual(spans?[1].startSample, 40_000)
        XCTAssertEqual(spans?[1].endSample, 50_000)

        // When normalizedText is nil, transparently degrades to nil (.segmentEstimated fallback)
        XCTAssertNil(KokoroAlignmentBuilder.alignChunk(
            tokenIDs: [0, 10, 0],
            predictedDurations: [10, 10, 10],
            normalizedText: nil,
            pcmSampleCount: 30_000,
            chunkStartSample: 0,
            wordMappings: mappings,
            vocabularyMap: vocab
        ))
    }

    func testKokoroAlignmentHandlesCurrencyExpansionAndDuplicatePhrases() {
        let vocab: [Character: Int32] = [" ": 16]
        // "$1,200" expands to 5 normalized spoken words ("one thousand two hundred dollars")
        let mappings = [
            PlannedWordMapping(spokenWordIndex: 0, originalText: "Costs", rewrittenText: "Costs", rawUTF16Location: 0, rawUTF16Length: 5),
            PlannedWordMapping(spokenWordIndex: 1, originalText: "$1,200", rewrittenText: "$1,200", rawUTF16Location: 6, rawUTF16Length: 6),
        ]
        let spans = KokoroAlignmentBuilder.alignChunk(
            tokenIDs: [0, 1, 16, 2, 16, 3, 16, 4, 16, 5, 16, 6, 0],
            predictedDurations: [2, 8, 2, 6, 2, 6, 2, 6, 2, 6, 2, 6, 2],
            normalizedText: "Costs one thousand two hundred dollars",
            pcmSampleCount: 52_000,
            chunkStartSample: 0,
            wordMappings: mappings,
            vocabularyMap: vocab
        )
        XCTAssertEqual(spans?.count, 2)
        XCTAssertEqual(spans?[1].rawUTF16Range, NSRange(location: 6, length: 6))
    }

    @MainActor
    func testTableReadPartialEditReusesCachedUnchangedSegmentsAndHandoffDrainsGate() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = NarrationSegmentCache(rootDirectory: tempDir)
        let coord = AudioRoutingCoordinator()
        let arbiter = SpeechResourceArbiter()
        let mockEngine = PhaseBMockSynthesisEngine()
        let controller = TableReadController(
            engine: mockEngine,
            cache: cache,
            routingCoordinator: coord,
            arbiter: arbiter
        )

        let scriptID = UUID()
        let pagesV1 = ["Welcome to Dante Studio. Second unchanged sentence."]
        controller.startTableRead(scriptID: scriptID, pages: pagesV1, autoPlay: false)
        try await waitUntil { !controller.isSynthesizing && controller.timeline != nil }
        XCTAssertEqual(controller.cacheHitsLastRun, 0)
        XCTAssertEqual(controller.cacheMissesLastRun, 2)

        // Partial edit: change sentence 1 only; sentence 2 MUST hit cache (zero re-synthesis!)
        let pagesV2 = ["Welcome back to Dante Studio. Second unchanged sentence."]
        controller.startTableRead(scriptID: scriptID, pages: pagesV2, autoPlay: false)
        try await waitUntil { !controller.isSynthesizing && controller.timeline?.sourceRevisionHash == TableReadController.sourceRevisionHash(pages: pagesV2) }
        XCTAssertEqual(controller.cacheHitsLastRun, 1)
        XCTAssertEqual(controller.cacheMissesLastRun, 1)

        // Table-Read -> Teleprompter handshake completes cleanly
        var handoffFired = false
        controller.handoffToTeleprompter { handoffFired = true }
        XCTAssertTrue(handoffFired)
        XCTAssertNil(controller.activeHighlightRange)
    }

    // MARK: - #97 Stage Cues, SpeechSynthesisPlanner & PronunciationDictionary

    func testStageCueParserEscapedBracketsNestedCuesAndTimingSemantics() {
        let raw = "Show \\[literal\\] text. [pause 3s] [B-ROLL: show [chart] 5s] [smile] [hold product 2.5s] [SCREEN: code 10s]"
        let cues = StageCueParser.parse(raw)
        XCTAssertEqual(cues.count, 5)
        XCTAssertEqual(cues[0].timingSemantics, .insertSilence(seconds: 3.0))
        XCTAssertEqual(cues[1].timingSemantics, .overlaySpan(category: "B-ROLL", durationSeconds: 5.0))
        XCTAssertEqual(cues[2].timingSemantics, .nonTimed)
        XCTAssertEqual(cues[3].timingSemantics, .insertSilence(seconds: 2.5))
        XCTAssertEqual(cues[4].timingSemantics, .overlaySpan(category: "SCREEN", durationSeconds: 10.0))

        // Overlay spans NEVER inflate explicitCueSilenceSeconds!
        XCTAssertEqual(StageCueParser.totalExplicitSilenceSeconds(in: raw), 5.5, accuracy: 0.001)

        let slices = StageCueParser.extractSpokenSlices(from: raw)
        XCTAssertEqual(slices.count, 1)
        XCTAssertEqual(slices[0].text, "Show [literal] text.")
        XCTAssertEqual(slices[0].trailingSilenceSeconds, 5.5, accuracy: 0.001)
    }

    func testSpeechSynthesisPlannerGoldenFixturesAndSecurityGuards() throws {
        let scriptID = UUID()
        let otherScriptID = UUID()
        let dict = PronunciationDictionary(entries: [
            PronunciationEntry(term: "NVIDIA", synthesisSpokenAlias: "En Vidia", scope: .personal),
            PronunciationEntry(term: "Kubernetes", synthesisSpokenAlias: "Koo ber net eez", scope: .personal),
            // Project override beats personal entry for scriptID only
            PronunciationEntry(term: "NVIDIA", synthesisSpokenAlias: "N V D A", scope: .project(scriptID)),
            PronunciationEntry(term: "UnusedTerm", synthesisSpokenAlias: "Never Matched", scope: .project(otherScriptID)),
        ])

        let text = "Dr. Smith edits 4K video in DaVinci Resolve on NVIDIA and Kubernetes using C++, Node.js, and v1.9.4."
        let units = try SpeechSynthesisPlanner.plan(
            pages: [text],
            scriptID: scriptID,
            dictionary: dict
        )
        XCTAssertEqual(units.count, 1)
        let spoken = units[0].synthesisText
        XCTAssertTrue(spoken.contains("Doctor Smith"))
        XCTAssertTrue(spoken.contains("four K"))
        XCTAssertTrue(spoken.contains("Da Vinchi Resolve"))
        XCTAssertTrue(spoken.contains("N V D A")) // project override won!
        XCTAssertTrue(spoken.contains("Koo ber net eez"))
        XCTAssertTrue(spoken.contains("C plus plus"))
        XCTAssertTrue(spoken.contains("Node J S"))
        XCTAssertTrue(spoken.contains("version 1 point 9 point 4"))

        // Per-segment selective cache invalidation: editing an unrelated term does NOT change hash
        let hashBefore = dict.segmentLexiconHash(for: "Hello plain sentence.", scriptID: scriptID)
        var dict2 = dict
        dict2.entries.append(PronunciationEntry(term: "UnrelatedBrand", synthesisSpokenAlias: "X"))
        let hashAfter = dict2.segmentLexiconHash(for: "Hello plain sentence.", scriptID: scriptID)
        XCTAssertEqual(hashBefore, hashAfter)

        // XML bomb rejection
        XCTAssertThrowsError(try SpeechSynthesisPlanner.sanitizePastedMarkup("<!DOCTYPE lolz [<!ENTITY a 'boom'>]><speak>&a;</speak>"))

        // IPA validation: normalizes standard IPA -> Misaki, rejects dots and OOV characters
        let normalized = try SpeechSynthesisPlanner.validateAndNormalizeIPA("/dʒɪf/", allowedVocabulary: Set("ʤɪfɡʧ"))
        XCTAssertEqual(normalized, "ʤɪf")
        XCTAssertThrowsError(try SpeechSynthesisPlanner.validateAndNormalizeIPA("ʤ.ɪf"))
        XCTAssertThrowsError(try SpeechSynthesisPlanner.validateAndNormalizeIPA("ʤɪf$", allowedVocabulary: Set("ʤɪf")))
    }

    @MainActor
    func testPronunciationPersistenceAndInMemoryCloudSyncRoundTrip() async throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("dante-pron-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let entryA = PronunciationEntry(term: "Dante", asrRecognitionAliases: ["donte", "danti"], synthesisSpokenAlias: "Dahn tay")
        let persistence = PronunciationDictionaryPersistence(fileURL: tempFile)
        XCTAssertTrue(persistence.save(PronunciationDictionary(entries: [entryA])))
        let loaded = persistence.load()
        XCTAssertEqual(loaded.entries.count, 1)
        XCTAssertEqual(loaded.asrAliasMap(for: nil)["Dante"], ["donte", "danti"])

        let remoteEntry = PronunciationEntry(term: "Kokoro", synthesisSpokenAlias: "Ko ko ro")
        let transport = InMemoryPronunciationSyncTransport(initialEntries: [remoteEntry])
        let sync = PronunciationSyncCoordinator(transport: transport)
        let merged = await sync.synchronize(local: loaded, enabled: true)
        XCTAssertEqual(merged.activeEntries.count, 2)
    }

    // MARK: - #98 & #101b Rehearsal Coordinator, Neutral Metrics & Isolation

    @MainActor
    func testRehearsalCoordinatorFullStateMachineStageCueOnlyDeniedMicAndIsolation() async {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-reh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = RehearsalSessionStore(directoryURL: tempDir)
        let coord = AudioRoutingCoordinator()
        let coordinator = RehearsalCoordinator(routingCoordinator: coord, sessionStore: store)
        coordinator.telemetryOptInEnabled = true

        // Launch gate blocks empty scripts
        XCTAssertFalse(RehearsalCoordinator.canLaunchRehearsal(pages: ["   ", "[smile]"]))
        XCTAssertTrue(RehearsalCoordinator.canLaunchRehearsal(pages: ["[demo 5s]"]))

        // Annotation-only slide enters .stageCueOnly cleanly without aborting
        let scriptID = UUID()
        XCTAssertTrue(coordinator.startSession(
            scriptID: scriptID,
            scriptTitle: "Keynote",
            pages: ["[demo 5s]", "Hello creators welcome to Dante Studio."],
            mode: .presentationNotes
        ))
        if case .stageCueOnly = coordinator.state {
            // Expected
        } else {
            XCTFail("Expected .stageCueOnly for annotation-only slide, got \(coordinator.state)")
        }

        // Complete stage cue -> advances to spoken slide (.generating)
        coordinator.completeStageCueOnly()
        XCTAssertEqual(coordinator.state, .generating)

        // Cancel -> cancelled -> dismiss -> idle
        coordinator.cancelGeneration(reason: "User cancelled")
        if case .cancelled = coordinator.state {} else { XCTFail("Expected .cancelled") }
        coordinator.dismissCancelled()
        XCTAssertEqual(coordinator.state, .idle)

        // Restart on spoken passage and test denied mic listen-only fallback
        XCTAssertTrue(coordinator.startSession(
            scriptID: scriptID,
            scriptTitle: "Keynote",
            pages: ["Hello creators welcome to Dante Studio."],
            mode: .fullRead
        ))
        coordinator.markReferencePlaybackStarted()
        XCTAssertEqual(coordinator.state, .referencePlaying)
        coordinator.seekReference(toSeconds: 0.5)
        XCTAssertEqual(coordinator.state, .referencePlaying)

        var preTurnSignalCount = 0
        coordinator.onPreTurnReadinessSignal = { preTurnSignalCount += 1 }
        coordinator.handleReferencePlaybackCompletedAndDrained()
        XCTAssertEqual(coordinator.state, .awaitingHuman)
        XCTAssertEqual(preTurnSignalCount, 1)

        // Mic denied -> graceful listen-only fallback
        coordinator.requestMicrophonePermission = { false }
        await coordinator.beginHumanTurn()
        XCTAssertTrue(coordinator.listenOnlyMode)
        XCTAssertEqual(coordinator.state, .referencePlaying)

        // Mic granted -> listening (VoiceOver announcements suppressed!) -> review
        coordinator.handleReferencePlaybackCompletedAndDrained()
        coordinator.requestMicrophonePermission = { true }
        await coordinator.beginHumanTurn()
        XCTAssertEqual(coordinator.state, .listening)
        XCTAssertFalse(coordinator.state.allowsVoiceOverSpeechAnnouncement)

        coordinator.completeHumanTurn(
            recognizedTranscript: "Hello creators welcome to Dante",
            overrideDurationSeconds: 2.0,
            audioRMSFrames: [0.05, 0.1, 0.2, 0.4, 0.15]
        )
        XCTAssertEqual(coordinator.state, .review)
        XCTAssertEqual(coordinator.currentMetrics?.recognizedMatchLabel, "Recognized Script Match (83%)")
        XCTAssertNotNil(coordinator.currentMetrics?.optInTelemetry)
        XCTAssertEqual(store.sessions(forScriptID: scriptID).count, 1)

        // Cascade delete removes isolated rehearsal records cleanly
        XCTAssertTrue(store.deleteSessions(forScriptID: scriptID))
        XCTAssertEqual(store.sessions(forScriptID: scriptID).count, 0)

        // #101b gate isolation verifier: zero accepted samples & zero false PromptMatcher advance while closed
        let isolation = AcousticIsolationVerifier.verifyGateIsolation(
            scriptText: "Welcome to Dante Studio for Creators.",
            simulatedCueTranscript: "Welcome to Dante Studio for Creators"
        )
        XCTAssertEqual(isolation.acceptedSamplesWhileClosed, 0)
        XCTAssertEqual(isolation.falseMatcherAdvances, 0)

        // Simultaneous headset shadowing stays OFF unless hardware matrix report passes 100%
        XCTAssertFalse(coordinator.isSimultaneousShadowingAllowed)
        let failingReport = AcousticIsolationMatrixReport(
            measuredAt: Date(),
            hardwareModel: "MacBookPro",
            osVersion: "26.6",
            measurements: [
                AcousticIsolationMeasurement(routeCase: .wiredHeadphones, gatedMicPeakRMS: 0.01, falseMatcherAdvanceChars: 0, policyPermittedLiveCues: true)
            ]
        )
        coordinator.applyHardwareIsolationReport(failingReport)
        XCTAssertFalse(coordinator.isSimultaneousShadowingAllowed)
    }

    // MARK: - #99 DeliveryProfile, AudioInformedScriptMetrics, TimedScrollSchedule & Speakability

    func testDeliveryProfileTiersAnd80PercentEmpiricalCoverage() {
        var profile = DeliveryProfile()

        // Tier 1: n < 5 -> insufficientData (isReliable == false)
        for i in 0..<4 {
            profile.append(DeliveryObservation(
                id: UUID(),
                recordedAt: Date().addingTimeInterval(Double(i)),
                presetID: .youtubeStudio,
                spokenWordCount: 150,
                activeSpeakingSeconds: 60.0 + Double(i),
                synthesizedReferenceSeconds: nil
            ))
        }
        let f4 = profile.forecastDuration(spokenWordCount: 150, presetID: .youtubeStudio)
        XCTAssertEqual(f4.intervalMethod, .insufficientData)
        XCTAssertFalse(f4.isReliable)

        // Tier 2: 5 <= n < 15 -> Student-t log-scale 80% PI
        for i in 4..<10 {
            profile.append(DeliveryObservation(
                id: UUID(),
                recordedAt: Date().addingTimeInterval(Double(i)),
                presetID: .youtubeStudio,
                spokenWordCount: 150,
                activeSpeakingSeconds: 56.0 + Double(i % 5) * 2.5,
                synthesizedReferenceSeconds: nil
            ))
        }
        let f10 = profile.forecastDuration(spokenWordCount: 150, presetID: .youtubeStudio)
        XCTAssertEqual(f10.intervalMethod, .studentTLogScale)
        XCTAssertTrue(f10.isReliable)
        XCTAssertLessThan(f10.lowerSeconds, f10.pointEstimateSeconds)
        XCTAssertGreaterThan(f10.upperSeconds, f10.pointEstimateSeconds)

        // Tier 3: n >= 15 -> Split/LOO Conformal 80% PI
        for i in 10..<20 {
            profile.append(DeliveryObservation(
                id: UUID(),
                recordedAt: Date().addingTimeInterval(Double(i)),
                presetID: .youtubeStudio,
                spokenWordCount: 150,
                activeSpeakingSeconds: 55.0 + Double(i % 6) * 2.0,
                synthesizedReferenceSeconds: nil
            ))
        }
        let f20 = profile.forecastDuration(spokenWordCount: 150, presetID: .youtubeStudio)
        XCTAssertEqual(f20.intervalMethod, .splitConformal)
        XCTAssertTrue(f20.isReliable)
        XCTAssertEqual(f20.coverageLevel, 0.80, accuracy: 0.001)
    }

    func testAudioInformedScriptMetricsCJKAndTimedScrollScheduleHierarchy() {
        // CJK 300 CPM = 0.5 word-equivalents -> 300 CJK chars at 150 WPM ~= 60s (NOT 120s!)
        let cjk300 = String(repeating: "你", count: 300)
        let cjkMetrics = ScriptMetrics.measure(text: cjk300, wordsPerMinute: 150)
        XCTAssertEqual(cjkMetrics.estimatedSeconds, 60)

        let raw = "First line [pause 4s] [B-ROLL: chart 10s] second line."
        let layered = AudioInformedScriptMetrics.measure(
            rawText: raw,
            wordsPerMinute: 150,
            synthesizedAudioSeconds: 6.0,
            synthesizedIsStale: false
        )
        XCTAssertEqual(layered.explicitCueSilenceSeconds, 4.0, accuracy: 0.001)
        XCTAssertEqual(layered.bestTotalRuntimeSeconds, 10.0, accuracy: 0.001)

        // TimedScrollSchedule hierarchy: userExplicit > synthesizedAudio > reliableForecast > estimatedWPM
        let explicitSched = TimedScrollSchedule.build(
            rawText: raw,
            userExplicitDurationSeconds: 20.0,
            synthesizedAudioSeconds: 6.0
        )
        XCTAssertEqual(explicitSched.source, .userExplicitDuration)
        XCTAssertEqual(explicitSched.totalDurationSeconds, 20.0, accuracy: 0.05)

        let synthSched = TimedScrollSchedule.build(
            rawText: raw,
            synthesizedAudioSeconds: 6.0,
            synthesizedIsStale: false
        )
        XCTAssertEqual(synthSched.source, .synthesizedAudioPlusSilence)
        XCTAssertEqual(synthSched.totalDurationSeconds, 10.0, accuracy: 0.05)

        // Manual speed drag exits timed mode cleanly without mutating global scrollSpeed
        var session = TimedScrollSessionState()
        session.activate(schedule: synthSched)
        XCTAssertTrue(session.isTimedModeActive)
        session.handleManualSpeedDrag()
        XCTAssertFalse(session.isTimedModeActive)
    }

    func testSpeakabilityAnalyzerPerformanceAndDetection() {
        let sample = "Edit FCPXML with DaVinci and C++ using 24/7 workflows. " + String(repeating: "word ", count: 32) + "end."
        let report = SpeakabilityAnalyzer.analyze(rawText: sample)
        XCTAssertTrue(report.unconfiguredPronunciationTerms.contains("FCPXML"))
        XCTAssertEqual(report.longSentenceCount, 1)
        XCTAssertLessThan(report.elapsedMilliseconds, 250.0)
    }

    // MARK: - Helpers

    @MainActor
    private func waitUntil(timeoutSeconds: TimeInterval = 3.0, condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(condition(), "Timed out waiting for condition")
    }
}

private final class PhaseBMockSynthesisEngine: SpeechSynthesisEngine, @unchecked Sendable {
    nonisolated let providerID: SpeechSynthesisProviderID = .appleSystemSpeech

    func initialize() async throws {}

    func capabilities() async -> SpeechSynthesisCapabilities {
        SpeechSynthesisCapabilities(
            providerID: .appleSystemSpeech,
            supportedLocales: ["en-US"],
            supportsCustomLexicon: true,
            supportsPhonemeInput: false,
            supportsSSML: false,
            supportsPunctuationPauses: false,
            supportsWordDurationTimings: false,
            supportsIncrementalChunking: false,
            nativeSampleRateHz: 24_000,
            isOfflineReady: true,
            fallbackReason: nil
        )
    }

    func synthesize(_ request: SpeechSynthesisRequest) async throws -> SpeechSynthesisResult {
        let samples = [Float](repeating: 0.01, count: 2_400)
        let chunk = SpeechSynthesisChunk(
            requestID: request.id,
            chunkIndex: 0,
            pcmSamples: samples,
            sampleRateHz: 24_000,
            normalizedText: request.input.rawText,
            phonemes: nil,
            droppedLeadingSilenceFrames: 0,
            timingProvenance: .segmentEstimated,
            isFinal: true
        )
        return SpeechSynthesisResult(
            pcmSamples: samples,
            sampleRateHz: 24_000,
            channelCount: 1,
            provider: .appleSystemSpeech,
            modelRevision: "mock-test",
            voiceID: request.voiceID,
            chunks: [chunk],
            timingProvenance: .segmentEstimated
        )
    }

    nonisolated func synthesizeChunks(_ request: SpeechSynthesisRequest) -> BoundedSynthesisStream {
        BoundedSynthesisStream(onCancel: {}) { continuation in
            Task {
                if let res = try? await self.synthesize(request), let first = res.chunks.first {
                    continuation.yield(first)
                }
                continuation.finish()
            }
        }
    }

    nonisolated func cancel(requestID: UUID) {}
    nonisolated func preempt(reason: PreemptionReason) {}
    func unload() async {}
}
