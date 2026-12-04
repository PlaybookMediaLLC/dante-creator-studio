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
import os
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
        // Frames: [BOS:2, Costs:8, sp:2, one:6, sp:2, thousand:6, sp:2, two:6, sp:2, hundred:6, sp:2, dollars:6, EOS:2]
        // Total = 52 frames -> 52,000 samples (1,000 samples/frame)
        // "Costs": frames 2..10 -> samples 2,000..10,000
        // "$1,200": frames 12..50 -> samples 12,000..50,000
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
        XCTAssertEqual(spans?[0].startSample, 2_000)
        XCTAssertEqual(spans?[0].endSample, 10_000)
        XCTAssertEqual(spans?[1].rawUTF16Range, NSRange(location: 6, length: 6))
        XCTAssertEqual(spans?[1].startSample, 12_000)
        XCTAssertEqual(spans?[1].endSample, 50_000)
    }

    func testNarrationSegmentCacheEvictsCompleteMetaAndPCMPairsAtomically() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-lru-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        // Tiny budget allowing ~1 segment (~4 KB PCM + metadata) so second store evicts the first pair completely
        let cache = NarrationSegmentCache(rootDirectory: tempDir, maxBytes: 5_000)

        let samples = [Float](repeating: 0.25, count: 1_000) // 4,000 bytes
        let meta1 = CachedSegmentAudio(
            contentKey: "seg-one",
            sampleRateHz: 24_000,
            pcmSampleCount: samples.count,
            tokenIDs: nil,
            predictedDurations: nil,
            normalizedText: nil,
            timingProvenance: .providerTokenDurations,
            droppedLeadingSilenceSamples: 0
        )
        await cache.store(metadata: meta1, pcmSamples: samples)
        let loadedOne = await cache.load(contentKey: "seg-one")
        XCTAssertNotNil(loadedOne)

        // Backdate seg-one deterministically so LRU ordering never depends on filesystem mtime granularity
        let olderDate = Date().addingTimeInterval(-30)
        try FileManager.default.setAttributes([.modificationDate: olderDate], ofItemAtPath: tempDir.appendingPathComponent("seg-one.f32").path)
        try FileManager.default.setAttributes([.modificationDate: olderDate], ofItemAtPath: tempDir.appendingPathComponent("seg-one.meta.json").path)

        let meta2 = CachedSegmentAudio(
            contentKey: "seg-two",
            sampleRateHz: 24_000,
            pcmSampleCount: samples.count,
            tokenIDs: nil,
            predictedDurations: nil,
            normalizedText: nil,
            timingProvenance: .providerTokenDurations,
            droppedLeadingSilenceSamples: 0
        )
        await cache.store(metadata: meta2, pcmSamples: samples)

        // seg-one must be completely evicted (neither .f32 nor .meta.json orphan left behind)
        let evictedOne = await cache.load(contentKey: "seg-one")
        XCTAssertNil(evictedOne)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("seg-one.f32").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("seg-one.meta.json").path))
        let loadedTwo = await cache.load(contentKey: "seg-two")
        XCTAssertNotNil(loadedTwo)
    }

    @MainActor
    func testTableReadPartialEditSelectionOffsetsResampleAndHandoffDrain() async throws {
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

        // Selection mode preserves pageIndex and baseUTF16Offset in original document coordinates
        let twoPages = ["Intro page zero.", "Prefix before SELECTED target word."]
        let page1NS = twoPages[1] as NSString
        let selRange = page1NS.range(of: "SELECTED target")
        controller.startTableRead(
            scriptID: scriptID,
            pages: twoPages,
            selection: .selection(pageIndex: 1, rawUTF16Range: selRange),
            autoPlay: false
        )
        try await waitUntil { !controller.isSynthesizing && controller.timeline?.segments.first?.pageIndex == 1 }
        let firstSeg = try XCTUnwrap(controller.timeline?.segments.first)
        XCTAssertEqual(firstSeg.pageIndex, 1)
        XCTAssertEqual(page1NS.substring(with: firstSeg.rawUTF16Range), "SELECTED target")

        // Non-24kHz engine resampling maintains exact canonical 24 kHz sample count
        let resampled = NarrationAudioPlayer.resampleSamples(
            [Float](repeating: 0.5, count: 4_800),
            fromSampleRateHz: 48_000,
            toSampleRateHz: 24_000
        )
        XCTAssertEqual(resampled.count, 2_400)

        // Table-Read -> Teleprompter handshake completes cleanly
        var handoffFired = false
        controller.handoffToTeleprompter { handoffFired = true }
        XCTAssertTrue(handoffFired)
        XCTAssertNil(controller.activeHighlightRange)
    }

    // MARK: - #97 Stage Cues, SpeechSynthesisPlanner & PronunciationDictionary

    func testStageCueParserEscapedBracketsNestedCuesInlineOverlayAndSilenceOnlySlide() {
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

        // Inline overlay/non-timed cues stay within one continuous spoken slice (never chopping sentences)
        let inlineOverlay = "Keep talking [B-ROLL: dashboard 5s] smoothly without breaking."
        let inlineSlices = StageCueParser.extractSpokenSlices(from: inlineOverlay)
        XCTAssertEqual(inlineSlices.count, 1)
        XCTAssertTrue(inlineSlices[0].text.contains("Keep talking"))
        XCTAssertTrue(inlineSlices[0].text.contains("smoothly without breaking."))

        // Silence-only slide produces a silence-only slice preserving [demo 15s]
        let demoOnly = StageCueParser.extractSpokenSlices(from: "[demo 15s]")
        XCTAssertEqual(demoOnly.count, 1)
        XCTAssertTrue(demoOnly[0].text.isEmpty)
        XCTAssertEqual(demoOnly[0].precedingSilenceSeconds + demoOnly[0].trailingSilenceSeconds, 15.0, accuracy: 0.001)
    }

    func testSpeechSynthesisPlannerGoldenFixturesAndEdgeCases() throws {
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

        // Words ending in -st. / -ms. MUST split sentences (not confused with St./Ms. abbreviations!)
        let splitUnits = try SpeechSynthesisPlanner.plan(pages: ["That was the best. Next sentence with items. Final line."])
        XCTAssertEqual(splitUnits.count, 3)

        // Benign math comparisons (`a < b`) survive markup sanitizer while real XML tags are stripped
        let mathAndTags = try SpeechSynthesisPlanner.sanitizePastedMarkup("If x < 5 and y > 2 then <b>bold</b>.")
        XCTAssertEqual(mathAndTags, "If x < 5 and y > 2 then bold.")

        // Per-segment selective cache invalidation: editing an unrelated term does NOT change hash
        let hashBefore = dict.segmentLexiconHash(for: "Hello plain sentence.", scriptID: scriptID)
        var dict2 = dict
        dict2.entries.append(PronunciationEntry(term: "UnrelatedBrand", synthesisSpokenAlias: "X"))
        let hashAfter = dict2.segmentLexiconHash(for: "Hello plain sentence.", scriptID: scriptID)
        XCTAssertEqual(hashBefore, hashAfter)

        // XML bomb rejection
        XCTAssertThrowsError(try SpeechSynthesisPlanner.sanitizePastedMarkup("<!DOCTYPE lolz [<!ENTITY a 'boom'>]><speak>&a;</speak>"))

        // IPA validation: normalizes standard IPA -> Misaki, supports combining marks, rejects dots and OOV
        let normalized = try SpeechSynthesisPlanner.validateAndNormalizeIPA("/dʒɪf/", allowedVocabulary: Set("ʤɪfɡʧ"))
        XCTAssertEqual(normalized, "ʤɪf")
        let combiningVocab = Set("ɑ\u{0303}n".unicodeScalars.map(Character.init))
        let nasalized = try SpeechSynthesisPlanner.validateAndNormalizeIPA("ɑ\u{0303}n", allowedVocabulary: combiningVocab)
        XCTAssertEqual(nasalized, "ɑ\u{0303}n")
        XCTAssertThrowsError(try SpeechSynthesisPlanner.validateAndNormalizeIPA("ʤ.ɪf"))
        XCTAssertThrowsError(try SpeechSynthesisPlanner.validateAndNormalizeIPA("ʤɪf$", allowedVocabulary: Set("ʤɪf")))
    }

    @MainActor
    func testPronunciationPersistenceUpsertAndInMemoryCloudSyncRoundTrip() async throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("dante-pron-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let entryA = PronunciationEntry(term: "Dante", asrRecognitionAliases: ["donte"], synthesisSpokenAlias: "Dahn tay")
        var dict = PronunciationDictionary(entries: [entryA])
        // Alias-only merge preserves UUID and synthesisSpokenAlias!
        dict.upsert(PronunciationEntry(term: "Dante", asrRecognitionAliases: ["danti"]), mergeAliasesOnly: true)
        XCTAssertEqual(dict.entries.count, 1)
        XCTAssertEqual(dict.entries[0].id, entryA.id)
        XCTAssertEqual(dict.entries[0].synthesisSpokenAlias, "Dahn tay")
        XCTAssertEqual(dict.entries[0].asrRecognitionAliases, ["donte", "danti"])

        let persistence = PronunciationDictionaryPersistence(fileURL: tempFile)
        XCTAssertTrue(persistence.save(dict))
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
        let arbiter = SpeechResourceArbiter()
        let mockTableRead = TableReadController(
            engine: PhaseBMockSynthesisEngine(),
            cache: NarrationSegmentCache(rootDirectory: tempDir.appendingPathComponent("cache")),
            routingCoordinator: coord,
            arbiter: arbiter
        )
        let coordinator = RehearsalCoordinator(
            tableRead: mockTableRead,
            routingCoordinator: coord,
            arbiter: arbiter,
            sessionStore: store
        )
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
            pages: ["Don't skip real-time Kubernetes workflows."],
            mode: .fullRead,
            dictionary: PronunciationDictionary(entries: [
                PronunciationEntry(term: "Kubernetes", asrRecognitionAliases: ["kube er net ease"])
            ])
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

        // Contractions ("Don't"), hyphenated ("real-time"), and multi-word ASR alias ("kube er net ease") all match!
        coordinator.completeHumanTurn(
            recognizedTranscript: "don't skip real time kube er net ease",
            overrideDurationSeconds: 2.0,
            audioRMSFrames: [0.05, 0.1, 0.2, 0.4, 0.15]
        )
        XCTAssertEqual(coordinator.state, .review)
        XCTAssertEqual(coordinator.currentMetrics?.recognizedMatchLabel, "Recognized Script Match (80%)")
        XCTAssertEqual(coordinator.currentMetrics?.unmatchedWords.map(\.text), ["workflows."])
        XCTAssertNotNil(coordinator.currentMetrics?.optInTelemetry)
        XCTAssertEqual(store.sessions(forScriptID: scriptID).count, 1)

        // Mark unmatched word spoken without alias returns nil (never creates empty overwriting entry)
        let unmatchedID = coordinator.currentMetrics!.unmatchedWords[0].id
        let noAliasEntry = coordinator.markUnmatchedWordSpoken(wordID: unmatchedID, spokenAlias: nil)
        XCTAssertNil(noAliasEntry)
        XCTAssertEqual(coordinator.currentMetrics?.recognizedMatchLabel, "Recognized Script Match (100%)")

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

    func testDeliveryProfileTiersPauseDeductionAndEmpiricalCoverage() throws {
        // Verify extractObservation never double-subtracts long [demo 15s] pauses
        let words = (0..<6).map { i -> WordTimingSample in
            let offset: Double = i >= 3 ? 15.0 : 0.0 // 15-second demo gap between word 2 and 3
            let start = Double(i) * 0.4 + offset
            return WordTimingSample(wordIndex: i, text: "word\(i)", startSeconds: start, endSeconds: start + 0.35, passIndex: 0)
        }
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Demo Take",
            createdAt: Date(),
            durationSeconds: 18.0,
            targetWPM: 150,
            wordTimings: words,
            markers: []
        )
        let obs = try XCTUnwrap(DeliveryProfile.extractObservation(from: record, explicitCueSilenceSeconds: 15.0))
        // Active speaking time is ~2.1s (6 * 0.35s) + 4 short gaps (0.2s) minus at most 0.2s = ~2.1s (NOT collapsed to floor!)
        XCTAssertGreaterThan(obs.activeSpeakingSeconds, 1.8)
        XCTAssertLessThan(obs.activeSpeakingSeconds, 3.0)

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

        // Tier 3: n >= 15 -> Split/LOO Conformal 80% PI + empirical coverage check on held-out draws
        for i in 10..<25 {
            profile.append(DeliveryObservation(
                id: UUID(),
                recordedAt: Date().addingTimeInterval(Double(i)),
                presetID: .youtubeStudio,
                spokenWordCount: 150,
                activeSpeakingSeconds: 55.0 + Double(i % 6) * 2.0,
                synthesizedReferenceSeconds: nil
            ))
        }
        let f25 = profile.forecastDuration(spokenWordCount: 150, presetID: .youtubeStudio)
        XCTAssertEqual(f25.intervalMethod, .splitConformal)
        XCTAssertTrue(f25.isReliable)
        XCTAssertEqual(f25.coverageLevel, 0.80, accuracy: 0.001)

        // Held-out values from same distribution must achieve >= 80% empirical coverage
        let heldOut: [Double] = [55.5, 57.0, 59.0, 61.0, 63.0, 64.5, 56.0, 58.0, 60.0, 62.0]
        let covered = heldOut.filter { $0 >= f25.lowerSeconds && $0 <= f25.upperSeconds }.count
        XCTAssertGreaterThanOrEqual(Double(covered) / Double(heldOut.count), 0.80)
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

        // Trailing [pause 5s] holds cursor at end offset with isInSilenceHold == true
        let trailingPauseSched = TimedScrollSchedule.build(
            rawText: "Short outro line [pause 5s]",
            synthesizedAudioSeconds: 2.0,
            synthesizedIsStale: false
        )
        XCTAssertTrue(trailingPauseSched.isInSilenceHold(at: 4.5))

        // Manual speed drag exits timed mode cleanly without mutating global scrollSpeed
        var session = TimedScrollSessionState()
        session.activate(schedule: synthSched)
        XCTAssertTrue(session.isTimedModeActive)
        session.handleManualSpeedDrag()
        XCTAssertFalse(session.isTimedModeActive)
    }

    func testSpeakabilityAnalyzerPerformanceAndSentenceFinalAcronymDetection() {
        let sample = "Edit FCPXML with DaVinci and C++ using NVENC. " + String(repeating: "word ", count: 32) + "end."
        let report = SpeakabilityAnalyzer.analyze(rawText: sample)
        XCTAssertTrue(report.unconfiguredPronunciationTerms.contains("FCPXML"))
        XCTAssertTrue(report.unconfiguredPronunciationTerms.contains("NVENC"))
        XCTAssertEqual(report.longSentenceCount, 1)

        // 5,000-word script completes fast (well under UI frame budget)
        let fiveThousandWords = String(repeating: "Creators record crisp audio every morning. ", count: 834)
        let bigReport = SpeakabilityAnalyzer.analyze(rawText: fiveThousandWords)
        XCTAssertLessThan(bigReport.elapsedMilliseconds, 250.0)
    }

    // MARK: - #45 Audio Table-Read Rehearsal (Markup, 3-Tier Alignment, Timeline, Cache, Drain, Arbiter, WPM)

    func testSpeechSynthesisPlannerStripsBoldATXHeadingsAndIncludesActiveHook() throws {
        let rawPage = """
        # Intro Chapter
        ## Section [0:45]
        Welcome **creators** to **Dante**. This is un**believ**able in C# and #hashtag!
        [B-ROLL: studio wide 4s] [LOCKED: **Stay** focused.]
        """
        let units = try SpeechSynthesisPlanner.plan(
            pages: [rawPage],
            scriptID: UUID(),
            dictionary: PronunciationDictionary(),
            activeHook: "Stop **guessing** your pacing [pause 1s] right now."
        )
        XCTAssertGreaterThanOrEqual(units.count, 2)

        // Active hook lives at sentinel pageIndex = -1 (`COR-4`), split into 2 units by `[pause 1s]`
        let hookUnits = units.filter { $0.pageIndex == SpeechSynthesisPlanner.activeHookPageIndex }
        XCTAssertEqual(hookUnits.count, 2)
        let hookSynthesisText = hookUnits.map(\.synthesisText).joined(separator: " ")
        XCTAssertFalse(hookSynthesisText.contains("**"))
        XCTAssertFalse(hookSynthesisText.contains("[pause"))
        XCTAssertTrue(hookSynthesisText.contains("guessing"))
        XCTAssertTrue(hookSynthesisText.contains("right now."))
        XCTAssertGreaterThan(hookUnits[0].explicitTrailingSilenceSeconds, 0.9)

        // Body omits ATX `# Intro Chapter` & `## Section [0:45]`, strips paired `**`, keeps `unbelievable`, `#hashtag`, `[LOCKED:]` text,
        // and rewrites `C#` -> `C sharp` in synthesisText while preserving `C#` in originalSpokenText
        let bodyUnits = units.filter { $0.pageIndex == 0 }
        let bodyText = bodyUnits.map(\.synthesisText).joined(separator: " ")
        let bodyOriginalText = bodyUnits.map(\.originalSpokenText).joined(separator: " ")
        XCTAssertFalse(bodyText.contains("Intro Chapter"))
        XCTAssertFalse(bodyText.contains("Section"))
        XCTAssertFalse(bodyText.contains("**"))
        XCTAssertTrue(bodyText.contains("creators"))
        XCTAssertTrue(bodyText.contains("Dante."))
        XCTAssertTrue(bodyText.contains("unbelievable"))
        XCTAssertTrue(bodyText.contains("C sharp"))
        XCTAssertTrue(bodyOriginalText.contains("C#"))
        XCTAssertTrue(bodyText.contains("#hashtag"))
        XCTAssertTrue(bodyText.contains("Stay"))
        XCTAssertTrue(bodyText.contains("focused."))

        // Exact UTF-16 word spans map back cleanly to the uncollapsed raw page (`COR-1`, `SIMP-4`)
        let nsRaw = rawPage as NSString
        for unit in bodyUnits {
            for mapping in unit.wordMappings {
                let rawSlice = nsRaw.substring(with: mapping.rawUTF16Range)
                XCTAssertFalse(rawSlice.isEmpty)
                XCTAssertFalse(rawSlice.contains("# Intro"))
            }
        }

        // Heading with leading stage cue `# [0:45] Intro` is stripped cleanly without leaking cues (`M-10`)
        let cueHeadingUnits = try SpeechSynthesisPlanner.plan(
            pages: ["# [0:45] Intro\n\nReal spoken line."],
            scriptID: UUID(),
            dictionary: PronunciationDictionary()
        )
        let cueHeadingText = cueHeadingUnits.map(\.synthesisText).joined(separator: " ")
        XCTAssertFalse(cueHeadingText.contains("Intro"))
        XCTAssertFalse(cueHeadingText.contains("0:45"))
        XCTAssertTrue(cueHeadingText.contains("Real spoken line."))

        // Double-rewrite guard (`M-8`): spoken alias applied to synthesisText MUST NOT also populate appleLexiconOverrides
        let dict = PronunciationDictionary(entries: [
            PronunciationEntry(term: "Next", asrRecognitionAliases: [], synthesisSpokenAlias: "Next J S")
        ])
        let aliasUnits = try SpeechSynthesisPlanner.plan(
            pages: ["Build with Next today."],
            scriptID: UUID(),
            dictionary: dict
        )
        let firstAliasUnit = try XCTUnwrap(aliasUnits.first)
        XCTAssertTrue(firstAliasUnit.synthesisText.contains("Next J S"))
        XCTAssertNil(firstAliasUnit.appleLexiconOverrides["Next"])

        // Legacy StageCueParser.extractSpokenSlices remains unchanged for callers that expect raw markup preserved
        let rawSlices = StageCueParser.extractSpokenSlices(from: "# Heading\n\nKeep **bold**.")
        XCTAssertTrue(rawSlices.map(\.text).joined().contains("# Heading"))
    }

    func testTableReadAlignmentBuilderTier2AppleMarkersDegenerateFallbackAndTier3Proportional() {
        let mappings = [
            PlannedWordMapping(spokenWordIndex: 0, originalText: "Hello", rewrittenText: "Hello", rawUTF16Location: 0, rawUTF16Length: 5),
            PlannedWordMapping(spokenWordIndex: 1, originalText: "NVIDIA", rewrittenText: "En Vidia", rawUTF16Location: 6, rawUTF16Length: 6),
            PlannedWordMapping(spokenWordIndex: 2, originalText: "world!", rewrittenText: "world!", rawUTF16Location: 13, rawUTF16Length: 6),
        ]
        // Non-zero PCM signal (1.0s @ 24 kHz with 0.1s leading/trailing silence)
        var pcm = [Float](repeating: 0, count: 24_000)
        for i in 2_400..<21_600 {
            pcm[i] = 0.25 * sinf(Float(i) * 0.1)
        }

        // Tier 2: valid Apple markers including a duplicate range and lexicon rewrite ("NVIDIA" -> "En Vidia")
        let normalized = "Hello En Vidia world!"
        let markers: [SpeechWordMarker] = [
            SpeechWordMarker(canonicalSampleOffset: 2_400, utf16Location: 0, utf16Length: 5),
            SpeechWordMarker(canonicalSampleOffset: 2_800, utf16Location: 0, utf16Length: 5), // duplicate coalesced to earliest
            SpeechWordMarker(canonicalSampleOffset: 8_000, utf16Location: 6, utf16Length: 2), // "En"
            SpeechWordMarker(canonicalSampleOffset: 11_000, utf16Location: 9, utf16Length: 5), // "Vidia"
            SpeechWordMarker(canonicalSampleOffset: 16_000, utf16Location: 15, utf16Length: 6), // "world!"
        ]
        let tier2 = TableReadAlignmentBuilder.alignSegment(
            tokenIDs: nil,
            predictedDurations: nil,
            wordMarkers: markers,
            normalizedText: normalized,
            pcmSamples: pcm,
            chunkStartSample: 10_000,
            wordMappings: mappings,
            vocabularyMap: [:]
        )
        XCTAssertFalse(tier2.isExactProviderAlignment, "Apple Tier 2 alignment MUST stay .segmentEstimated (SEC-7)")
        XCTAssertEqual(tier2.wordAlignments?.count, 3)
        XCTAssertEqual(tier2.wordAlignments?[0].startSample, 12_400)
        XCTAssertEqual(tier2.wordAlignments?[0].rawUTF16Range, NSRange(location: 0, length: 5))
        XCTAssertEqual(tier2.wordAlignments?[1].rawUTF16Range, NSRange(location: 6, length: 6))
        XCTAssertEqual(tier2.wordAlignments?[2].startSample, 26_000)

        // Degenerate markers (all at sample offset 0 -> < 2 distinct offsets) fall back cleanly to Tier 3 adaptive RMS
        let degenerateMarkers = [
            SpeechWordMarker(canonicalSampleOffset: 0, utf16Location: 0, utf16Length: 5),
            SpeechWordMarker(canonicalSampleOffset: 0, utf16Location: 6, utf16Length: 2),
            SpeechWordMarker(canonicalSampleOffset: 0, utf16Location: 15, utf16Length: 6),
        ]
        XCTAssertNil(TableReadAlignmentBuilder.alignAppleMarkers(
            wordMarkers: degenerateMarkers,
            normalizedText: normalized,
            pcmSampleCount: pcm.count,
            chunkStartSample: 0,
            wordMappings: mappings
        ))

        let tier3 = TableReadAlignmentBuilder.alignSegment(
            tokenIDs: nil,
            predictedDurations: nil,
            wordMarkers: degenerateMarkers,
            normalizedText: normalized,
            pcmSamples: pcm,
            chunkStartSample: 0,
            wordMappings: mappings,
            vocabularyMap: [:]
        )
        XCTAssertFalse(tier3.isExactProviderAlignment)
        XCTAssertEqual(tier3.wordAlignments?.count, 3)
        XCTAssertGreaterThanOrEqual(tier3.wordAlignments?[0].startSample ?? 0, 1_500, "Adaptive RMS should skip leading silence")
        XCTAssertLessThanOrEqual(tier3.wordAlignments?[2].endSample ?? 24_000, 22_800, "Adaptive RMS should trim trailing silence")

        // CJK single-chunk marker projects cleanly across multiple CJK words (`COR-1`)
        let cjkMappings = [
            PlannedWordMapping(spokenWordIndex: 0, originalText: "你好", rewrittenText: "你好", rawUTF16Location: 0, rawUTF16Length: 2),
            PlannedWordMapping(spokenWordIndex: 1, originalText: "世界", rewrittenText: "世界", rawUTF16Location: 2, rawUTF16Length: 2),
        ]
        let cjkOutcome = TableReadAlignmentBuilder.alignSegment(
            tokenIDs: nil,
            predictedDurations: nil,
            wordMarkers: [],
            normalizedText: "你好世界",
            pcmSamples: pcm,
            chunkStartSample: 0,
            wordMappings: cjkMappings,
            vocabularyMap: [:]
        )
        XCTAssertEqual(cjkOutcome.wordAlignments?.count, 2)
        XCTAssertLessThan(cjkOutcome.wordAlignments?[0].endSample ?? 0, cjkOutcome.wordAlignments?[1].endSample ?? 0)
    }

    func testNarrationTimelineBinarySearchPauseHoldAndBOSSilenceHighlightSemantics() {
        // Segment 0: explicit leading 0, audio 0..18_000 (BOS silence 0..2_000, words 2_000..10_000 & 10_000..18_000),
        // explicit trailing [pause 2s] = 48_000 samples -> segment ends at 66_000
        let seg0 = NarrationSegment(
            id: "seg-0",
            pageIndex: 0,
            rawUTF16Location: 0,
            rawUTF16Length: 11,
            spokenText: "Hello world",
            explicitLeadingSilenceSamples: 0,
            explicitTrailingSilenceSamples: 48_000,
            leadingSilenceTrimSamples: 0,
            audioStartSample: 0,
            audioSampleCount: 18_000,
            contentKey: "k0",
            wordAlignments: [
                AlignedWordSpan(wordText: "Hello", rawUTF16Location: 0, rawUTF16Length: 5, startSample: 2_000, endSample: 10_000),
                AlignedWordSpan(wordText: "world", rawUTF16Location: 6, rawUTF16Length: 5, startSample: 10_000, endSample: 18_000),
            ],
            speakerRole: nil,
            timingProvenance: .segmentEstimated
        )
        let seg1 = NarrationSegment(
            id: "seg-1",
            pageIndex: 0,
            rawUTF16Location: 25,
            rawUTF16Length: 4,
            spokenText: "Next",
            explicitLeadingSilenceSamples: 0,
            explicitTrailingSilenceSamples: 0,
            leadingSilenceTrimSamples: 0,
            audioStartSample: 66_000,
            audioSampleCount: 14_000,
            contentKey: "k1",
            wordAlignments: [
                AlignedWordSpan(wordText: "Next", rawUTF16Location: 25, rawUTF16Length: 4, startSample: 66_000, endSample: 80_000),
            ],
            speakerRole: nil,
            timingProvenance: .segmentEstimated
        )
        let timeline = NarrationTimeline(
            scriptID: UUID(),
            sourceRevisionHash: "rev-1",
            sampleRateHz: 24_000,
            segments: [seg0, seg1],
            totalSamples: 80_000,
            timingProvenance: .segmentEstimated,
            isStale: false
        )

        // Inside leading BOS silence -> highlights words[0] cleanly (`COR-1`)
        XCTAssertEqual(timeline.activeHighlightRange(atSample: 500)?.rawUTF16Range, NSRange(location: 0, length: 5))
        // Inside word 0 and word 1
        XCTAssertEqual(timeline.activeHighlightRange(atSample: 5_000)?.rawUTF16Range, NSRange(location: 0, length: 5))
        XCTAssertEqual(timeline.activeHighlightRange(atSample: 14_000)?.rawUTF16Range, NSRange(location: 6, length: 5))
        // Inside trailing [pause 2s] silence hold -> returns nil (no stale lingering highlight!)
        XCTAssertNil(timeline.activeHighlightRange(atSample: 30_000))
        // Segment 1 active word
        XCTAssertEqual(timeline.activeHighlightRange(atSample: 70_000)?.rawUTF16Range, NSRange(location: 25, length: 4))
        // Past end -> nil
        XCTAssertNil(timeline.activeHighlightRange(atSample: 80_000))
    }

    func testNarrationSegmentCacheV2ValidationRejectsTraversalOversizeAndNonFinitePCM() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-cache-v2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = NarrationSegmentCache(rootDirectory: tempDir)

        // Path-traversal content keys are strictly rejected (`SEC-5`)
        let traversalMeta = CachedSegmentAudio(
            contentKey: "../escape-attempt",
            sampleRateHz: 24_000,
            pcmSampleCount: 100,
            tokenIDs: nil,
            predictedDurations: nil,
            normalizedText: "Test",
            timingProvenance: .segmentEstimated,
            droppedLeadingSilenceSamples: 0
        )
        await cache.store(metadata: traversalMeta, pcmSamples: [Float](repeating: 0.1, count: 100))
        let loadedTraversal = await cache.load(contentKey: "../escape-attempt")
        XCTAssertNil(loadedTraversal)

        // Non-finite PCM (NaN, +Inf, -Inf) rejected on store & load
        let nanMeta = CachedSegmentAudio(
            contentKey: "valid-nan-key",
            sampleRateHz: 24_000,
            pcmSampleCount: 4,
            tokenIDs: nil,
            predictedDurations: nil,
            normalizedText: "Hi",
            timingProvenance: .segmentEstimated,
            droppedLeadingSilenceSamples: 0
        )
        await cache.store(metadata: nanMeta, pcmSamples: [0.1, Float.nan, 0.2, 0.3])
        let loadedNaN = await cache.load(contentKey: "valid-nan-key")
        XCTAssertNil(loadedNaN)

        await cache.store(metadata: nanMeta, pcmSamples: [0.1, Float.infinity, -Float.infinity, 0.3])
        let loadedInf = await cache.load(contentKey: "valid-nan-key")
        XCTAssertNil(loadedInf)

        // Oversize >16 MB PCM file on disk rejected before reading (`SEC-5`)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let oversizeKey = "oversize-pcm-segment"
        let oversizeMeta = CachedSegmentAudio(
            contentKey: oversizeKey,
            sampleRateHz: 24_000,
            pcmSampleCount: (NarrationSegmentCache.maxSegmentPCMBytes / MemoryLayout<Float>.size) + 1,
            tokenIDs: nil,
            predictedDurations: nil,
            normalizedText: "Too big",
            timingProvenance: .segmentEstimated,
            droppedLeadingSilenceSamples: 0
        )
        try JSONEncoder().encode(oversizeMeta).write(to: tempDir.appendingPathComponent("\(oversizeKey).meta.json"))
        try Data(count: NarrationSegmentCache.maxSegmentPCMBytes + 4).write(to: tempDir.appendingPathComponent("\(oversizeKey).f32"))
        let loadedOversize = await cache.load(contentKey: oversizeKey)
        XCTAssertNil(loadedOversize)

        // Marker count > 8,192 cap rejected on store & load
        let tooManyMarkers = (0..<8_193).map {
            SpeechWordMarker(canonicalSampleOffset: $0, utf16Location: $0, utf16Length: 1)
        }
        let markerOverflowMeta = CachedSegmentAudio(
            contentKey: "marker-overflow-key",
            sampleRateHz: 24_000,
            pcmSampleCount: 100,
            tokenIDs: nil,
            predictedDurations: nil,
            normalizedText: "Overflow",
            timingProvenance: .segmentEstimated,
            droppedLeadingSilenceSamples: 0,
            wordMarkers: tooManyMarkers
        )
        await cache.store(metadata: markerOverflowMeta, pcmSamples: [Float](repeating: 0.01, count: 100))
        let loadedMarkerOverflow = await cache.load(contentKey: "marker-overflow-key")
        XCTAssertNil(loadedMarkerOverflow)

        // Valid v2 entry with wordMarkers persists & reloads cleanly
        let goodMeta = CachedSegmentAudio(
            contentKey: "valid-v2-markers",
            sampleRateHz: 24_000,
            pcmSampleCount: 1_200,
            tokenIDs: nil,
            predictedDurations: nil,
            normalizedText: "Test",
            timingProvenance: .segmentEstimated,
            droppedLeadingSilenceSamples: 0,
            wordMarkers: [SpeechWordMarker(canonicalSampleOffset: 200, utf16Location: 0, utf16Length: 4)]
        )
        await cache.store(metadata: goodMeta, pcmSamples: [Float](repeating: 0.05, count: 1_200))
        let loadedGood = await cache.load(contentKey: "valid-v2-markers")
        XCTAssertEqual(loadedGood?.metadata.wordMarkers.count, 1)
        XCTAssertEqual(loadedGood?.metadata.wordMarkers.first?.canonicalSampleOffset, 200)

        // Legacy v1 JSON (missing `wordMarkers` field) decodes resiliently with `wordMarkers == []`
        let legacyJSON = """
        {"contentKey":"legacy-v1","sampleRateHz":24000,"pcmSampleCount":100,"timingProvenance":"segmentEstimated","droppedLeadingSilenceSamples":0}
        """
        let decodedLegacy = try JSONDecoder().decode(CachedSegmentAudio.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.wordMarkers, [])
    }

    func testTableReadEngineResolverRoutingNonEnglishAppleProviderAndInvalidKokoroVoice() async {
        // Non-English locale routes cleanly to Apple System Speech even when Kokoro is preferred
        let nonEnglish = await TableReadEngineResolver.resolve(
            localeIdentifier: "fr-FR",
            preferredProvider: "kokoro",
            selectedKokoroVoiceID: SpeechVoiceCatalog.defaultKokoroEnglishVoiceID,
            selectedAppleVoiceID: "",
            injectedEngine: nil,
            existingActiveEngine: nil
        )
        XCTAssertEqual(nonEnglish.engine.providerID, .appleSystemSpeech)
        XCTAssertEqual(nonEnglish.routeProfileTag, "apple-system-v2")

        // Explicit "apple" provider forces Apple System Speech
        let explicitApple = await TableReadEngineResolver.resolve(
            localeIdentifier: "en-US",
            preferredProvider: "apple",
            selectedKokoroVoiceID: SpeechVoiceCatalog.defaultKokoroEnglishVoiceID,
            selectedAppleVoiceID: "",
            injectedEngine: nil,
            existingActiveEngine: nil
        )
        XCTAssertEqual(explicitApple.engine.providerID, .appleSystemSpeech)

        // Invalid Kokoro voice ID falls back cleanly to Apple System Speech
        let invalidKokoro = await TableReadEngineResolver.resolve(
            localeIdentifier: "en-US",
            preferredProvider: "kokoro",
            selectedKokoroVoiceID: "not_a_real_kokoro_voice",
            selectedAppleVoiceID: "",
            injectedEngine: nil,
            existingActiveEngine: nil
        )
        XCTAssertEqual(invalidKokoro.engine.providerID, .appleSystemSpeech)
    }

    @MainActor
    func testNarrationAudioPlayerStreamingUnderrunKeepsAudioInputGateClosedUntilFinalized() async throws {
        let coord = AudioRoutingCoordinator()
        let player = NarrationAudioPlayer(routingCoordinator: coord)
        player.useOfflineManualRendering = true

        var finishedCount = 0
        player.onPlaybackFinished = { finishedCount += 1 }

        player.beginStreamingSession(sampleRateHz: 24_000, autoPlay: true, initialStartSample: 0)
        try player.appendStreamedSegment(
            canonicalPCM: [Float](repeating: 0.04, count: 4_800),
            leadingSilenceSamples: 0,
            trailingSilenceSamples: 0,
            contentKey: "stream-seg-0"
        )
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.isEngineRunning)
        XCTAssertFalse(coord.isMicCaptureAllowed, "AudioInputGate must be CLOSED while playing")

        // Segment 0 completes while stream is NOT finalized -> enters underrun wait with gate STILL CLOSED
        player.handleSegmentBufferPlayedBack(segmentIndex: 0, generation: player.playbackGeneration)
        XCTAssertTrue(player.isWaitingForStreamData)
        XCTAssertTrue(player.isPlaying)
        XCTAssertFalse(coord.isMicCaptureAllowed, "AudioInputGate must stay CLOSED during streaming underrun")
        XCTAssertEqual(finishedCount, 0)

        // Segment 1 arrives -> exits underrun cleanly
        try player.appendStreamedSegment(
            canonicalPCM: [Float](repeating: 0.04, count: 4_800),
            leadingSilenceSamples: 0,
            trailingSilenceSamples: 0,
            contentKey: "stream-seg-1"
        )
        XCTAssertFalse(player.isWaitingForStreamData)
        XCTAssertTrue(player.isPlaying)

        // Finalize stream and complete segment 1 -> AVAudioEngine stops and AudioInputGate drains open
        player.finalizeStreamingSession()
        player.handleSegmentBufferPlayedBack(segmentIndex: 1, generation: player.playbackGeneration)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isEngineRunning, "AVAudioEngine must stop on natural completion (PERF-3)")
        try await waitUntil(timeoutSeconds: 2.0) { finishedCount == 1 && coord.isMicCaptureAllowed }
    }

    @MainActor
    func testTableReadActivePlaybackAndSynthesisPreemptionAndDeinitLeaseTeardown() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-tr45-preempt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = NarrationSegmentCache(rootDirectory: tempDir)
        let coord = AudioRoutingCoordinator()
        let arbiter = SpeechResourceArbiter()
        let fastEngine = PhaseB45RecordingMockEngine()

        // 1. Active playback preemption MUST stop NarrationAudioPlayer, open AudioInputGate, and NOT fire onSynthesisFailed (`B-2`)
        let playingController = TableReadController(
            engine: fastEngine,
            cache: cache,
            routingCoordinator: coord,
            arbiter: arbiter
        )
        playingController.player.useOfflineManualRendering = true
        var playingSynthFailedCount = 0
        playingController.onSynthesisFailed = { _ in playingSynthFailedCount += 1 }

        playingController.startTableRead(
            scriptID: UUID(),
            pages: ["Active playback preemption test sentence."],
            autoPlay: true,
            targetWPM: 150
        )
        try await waitUntil { playingController.lifecycle.isPlaying && !playingController.lifecycle.isSynthesizing }
        XCTAssertTrue(playingController.isPlayerEngineRunning)
        XCTAssertFalse(coord.isMicCaptureAllowed)

        let recLease = try XCTUnwrap(arbiter.acquireLease(priority: .recording, label: "camera-preempt"))
        try await waitUntil { !playingController.lifecycle.isPlaying && !playingController.isPlayerEngineRunning }
        XCTAssertTrue(coord.isMicCaptureAllowed, "Arbiter preemption MUST stop NarrationAudioPlayer and release AudioInputGate (B-2)")
        XCTAssertEqual(playingSynthFailedCount, 0, "Preempting active playback (not synthesis) must not fire onSynthesisFailed")
        arbiter.releaseLease(recLease)

        // 2a. Active synthesis preemption MUST cancel slow engine, halt synthesis, and fire onSynthesisFailed once
        let slowEngine = PhaseB45SlowMockEngine()
        let synthController = TableReadController(
            engine: slowEngine,
            cache: cache,
            routingCoordinator: coord,
            arbiter: arbiter
        )
        var slowSynthFailedCount = 0
        synthController.onSynthesisFailed = { _ in slowSynthFailedCount += 1 }
        synthController.startTableRead(
            scriptID: UUID(),
            pages: ["Slow synthesis preemption sentence."],
            autoPlay: false,
            targetWPM: 150
        )
        try await waitUntil { synthController.lifecycle.isSynthesizing && slowEngine.hasStartedSynthesis }
        let recLease2 = try XCTUnwrap(arbiter.acquireLease(priority: .recording, label: "camera-preempt-synth"))
        try await waitUntil { !synthController.lifecycle.isSynthesizing && slowEngine.wasCancelled }
        XCTAssertEqual(slowSynthFailedCount, 1, "Preempting active synthesis should report onSynthesisFailed")
        arbiter.releaseLease(recLease2)

        // 2b. Deinit while actively playing MUST release held SpeechResourceLease and open AudioInputGate (`B-3`)
        do {
            let ephemeralController = TableReadController(
                engine: fastEngine,
                cache: cache,
                routingCoordinator: coord,
                arbiter: arbiter
            )
            ephemeralController.player.useOfflineManualRendering = true
            ephemeralController.startTableRead(
                scriptID: UUID(),
                pages: ["Active playback deinit teardown sentence."],
                autoPlay: true,
                targetWPM: 150
            )
            try await waitUntil { ephemeralController.lifecycle.isPlaying && !ephemeralController.lifecycle.isSynthesizing }
            XCTAssertFalse(coord.isMicCaptureAllowed)
        }
        // After controller deinit, `.batchSynthesis` lease acquisition MUST succeed immediately (no leaked lease!)
        let batchLease = arbiter.acquireLease(priority: .batchSynthesis, label: "post-deinit-check")
        XCTAssertNotNil(batchLease, "TableReadController.deinit MUST release held SpeechResourceLease (B-3)")
        if let batchLease { arbiter.releaseLease(batchLease) }
        try await waitUntil(timeoutSeconds: 2.0) { coord.isMicCaptureAllowed }

        // 3. Paused live WPM debounce preserves paused state and refreshes timeline without auto-playing (`AC-2`)
        let pausedController = TableReadController(
            engine: fastEngine,
            cache: cache,
            routingCoordinator: coord,
            arbiter: arbiter
        )
        pausedController.startTableRead(
            scriptID: UUID(),
            pages: ["Paused WPM live re-synthesis test."],
            autoPlay: false,
            targetWPM: 150,
            preservePausedState: true
        )
        try await waitUntil { !pausedController.lifecycle.isSynthesizing && pausedController.lifecycle.isPaused }
        pausedController.adjustLiveTargetWPM(195, debounceNanoseconds: 20_000_000)
        try await Task.sleep(for: .milliseconds(80))
        try await waitUntil { !pausedController.lifecycle.isSynthesizing }
        XCTAssertEqual(pausedController.lifecycle.targetWPM, 195)
        XCTAssertTrue(pausedController.lifecycle.isPaused, "Paused live WPM change must preserve paused state")
        XCTAssertFalse(pausedController.lifecycle.isPlaying)
    }

    @MainActor
    func testTableReadPausedDrainHandoffArbiterPreemptionLiveWPMEditPauseAndExternalReload() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-tr45-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = NarrationSegmentCache(rootDirectory: tempDir)
        let coord = AudioRoutingCoordinator()
        let arbiter = SpeechResourceArbiter()
        let mockEngine = PhaseB45RecordingMockEngine()
        let controller = TableReadController(
            engine: mockEngine,
            cache: cache,
            routingCoordinator: coord,
            arbiter: arbiter
        )

        var persistedWPM: Int?
        controller.onTargetWPMChanged = { persistedWPM = $0 }

        var synthFailedCount = 0
        controller.onSynthesisFailed = { _ in synthFailedCount += 1 }

        let scriptID = UUID()
        let pages = ["First sentence for rehearsal.", "Second sentence on page two."]
        controller.startTableRead(
            scriptID: scriptID,
            pages: pages,
            autoPlay: false,
            targetWPM: 165,
            activeHook: "Hook opening line."
        )
        try await waitUntil { !controller.lifecycle.isSynthesizing && controller.timeline != nil }

        // Hook segment is placed at pageIndex = -1 followed by pages 0 and 1
        let timeline = try XCTUnwrap(controller.timeline)
        XCTAssertEqual(timeline.segments.first?.pageIndex, SpeechSynthesisPlanner.activeHookPageIndex)
        XCTAssertTrue(timeline.segments.contains(where: { $0.pageIndex == 0 }))
        XCTAssertTrue(timeline.segments.contains(where: { $0.pageIndex == 1 }))
        XCTAssertEqual(controller.lifecycle.targetWPM, 165)
        XCTAssertFalse(controller.isPlayerEngineRunning, "AVAudioEngine must stay stopped when not playing (PERF-3)")

        // Live target WPM change updates controller state and invokes persistence callback (`AC-2`)
        controller.adjustLiveTargetWPM(190, debounceNanoseconds: 10_000_000)
        XCTAssertEqual(controller.lifecycle.targetWPM, 190)
        XCTAssertEqual(persistedWPM, 190)

        // Pause-for-edit + Re-read from Here re-plans the FULL script with start anchor (never truncating prior pages!)
        controller.lifecycle.isPaused = true
        controller.pauseForUserEdit(
            pages: ["First edited sentence.", "Second sentence on page two."],
            activeHook: "Hook opening line.",
            caretAnchor: TableReadStartAnchor(pageIndex: 1, rawUTF16Location: 0)
        )
        XCTAssertTrue(controller.lifecycle.isEditPaused)
        XCTAssertTrue(controller.timeline?.isStale == true)

        controller.rereadFromHere(
            scriptID: scriptID,
            pages: ["First edited sentence.", "Second sentence on page two."],
            activeHook: "Hook opening line.",
            anchor: TableReadStartAnchor(pageIndex: 1, rawUTF16Location: 0),
            autoPlay: false
        )
        try await waitUntil { !controller.lifecycle.isSynthesizing && controller.timeline?.isStale == false }
        let fullTimeline = try XCTUnwrap(controller.timeline)
        XCTAssertTrue(fullTimeline.segments.contains(where: { $0.pageIndex == SpeechSynthesisPlanner.activeHookPageIndex }))
        XCTAssertTrue(fullTimeline.segments.contains(where: { $0.pageIndex == 0 }))
        XCTAssertTrue(fullTimeline.segments.contains(where: { $0.pageIndex == 1 }))

        // External file reload while paused marks timeline cleanly stale without blocking sync (`SEC-6`)
        controller.lifecycle.isPaused = true
        controller.handleExternalReloadWhilePaused(
            pages: ["Externally reloaded line.", "Second sentence on page two."],
            activeHook: "Hook opening line."
        )
        XCTAssertTrue(controller.lifecycle.isExternalReloadStale)
        XCTAssertTrue(controller.timeline?.isStale == true)

        // Paused-while-draining handoffToTeleprompter keeps AudioInputGate CLOSED until drain completes (`SEC-2`, `FAIL-6`)
        _ = coord.beginSynthesisPlayback()
        coord.finishSynthesisPlaybackAndDrain(outputLatency: 0.18)
        XCTAssertTrue(coord.isAcousticDrainPending)
        XCTAssertFalse(coord.isMicCaptureAllowed)

        var handoffCompleted = false
        controller.handoffToTeleprompter { handoffCompleted = true }
        XCTAssertFalse(handoffCompleted, "Handoff must wait for pending acoustic drain")
        XCTAssertTrue(controller.lifecycle.isHandoffPending)
        XCTAssertFalse(coord.isMicCaptureAllowed, "Handoff must NOT prematurely open AudioInputGate via abortSynthesisPlaybackImmediately")

        try await waitUntil(timeoutSeconds: 2.0) { handoffCompleted }
        XCTAssertTrue(coord.isMicCaptureAllowed)
        XCTAssertFalse(controller.lifecycle.isHandoffPending)

        // SpeechResourceArbiter recording lease blocks Table Read resurrection without firing spurious onSynthesisFailed when idle
        let recordingLease = try XCTUnwrap(arbiter.acquireLease(priority: .recording, label: "camera-rec"))
        XCTAssertEqual(synthFailedCount, 0, "Idle controller preemption must not fire onSynthesisFailed (COR-6)")

        controller.startTableRead(scriptID: scriptID, pages: pages, autoPlay: false)
        try await waitUntil { !controller.lifecycle.isSynthesizing && controller.lifecycle.errorMessage != nil }
        XCTAssertNotNil(controller.lifecycle.errorMessage)
        XCTAssertFalse(controller.lifecycle.isPlaying)
        arbiter.releaseLease(recordingLease)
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

private final class PhaseB45SlowMockEngine: SpeechSynthesisEngine, Sendable {
    nonisolated let providerID: SpeechSynthesisProviderID = .appleSystemSpeech

    private struct State: Sendable {
        var started = false
        var cancelled = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    nonisolated var hasStartedSynthesis: Bool {
        state.withLock { $0.started }
    }

    nonisolated var wasCancelled: Bool {
        state.withLock { $0.cancelled }
    }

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
        state.withLock { $0.started = true }
        try await Task.sleep(for: .seconds(5))
        let samples = [Float](repeating: 0.02, count: 2_400)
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
            modelRevision: "slow-mock-v1",
            voiceID: request.voiceID,
            chunks: [chunk],
            timingProvenance: .segmentEstimated
        )
    }

    nonisolated func synthesizeChunks(_ request: SpeechSynthesisRequest) -> BoundedSynthesisStream {
        BoundedSynthesisStream(onCancel: { [weak self] in
            self?.state.withLock { $0.cancelled = true }
        }) { continuation in
            Task {
                if let res = try? await self.synthesize(request), let first = res.chunks.first {
                    continuation.yield(first)
                }
                continuation.finish()
            }
        }
    }

    nonisolated func cancel(requestID: UUID) {
        state.withLock { $0.cancelled = true }
    }

    nonisolated func preempt(reason: PreemptionReason) {
        state.withLock { $0.cancelled = true }
    }

    func unload() async {}
}

private final class PhaseB45RecordingMockEngine: SpeechSynthesisEngine, Sendable {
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
        let samples = [Float](repeating: 0.05, count: 4_800)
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
            modelRevision: "apple-avspeech-system-v2",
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
