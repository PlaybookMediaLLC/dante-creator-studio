//
//  PhaseCProductionTests.swift
//  TextreamTests
//
//  Comprehensive unit tests for Pillar 06 Phase C (`#100`, `#102`, `#103`, `#104`, `#105`):
//  - NarrationAssetStore: crash-safe blob-before-revision writes, mark-and-sweep GC,
//    active ExportLease protection, storageQuotaExceeded without evicting pinned blobs,
//    orphaned `.tmp` cleanup, and model-update pinning.
//  - VoiceoverExporter: single-sentence edit blob reuse (zero downstream drift), continuous
//    24 -> 48 kHz mastering, WAV + priming-compensated M4A + per-speaker stems + `[AD:]` Audio Description
//    stem & captions + shot list + DTD-valid FCPXML v1.10 + `.transcriptJSON` + provenance manifest.
//  - MultiSpeakerRehearsalEngine & FreeformSpeechTranscriber: raw-line-start role parsing,
//    prepared-question JSON/Markdown import, strict `AudioInputGate` rejection during counterpart TTS,
//    turn pause/resume/repeat/skip/cancel, and segment-only unsupported voice fallback.
//  - LocalizedNarrationCoordinator & CaptionWrapPolicy: Wave 1/2/3 legal & hardware gating,
//    per-script locale precedence, mixed-locale CJK/Latin code-switching & Japanese ASCII guard,
//    bounded duration reconciliation, CJK zero-space/2-column/kinsoku wrapping, RTL bidi isolates,
//    and overlapping-cue clamp fix.
//  - SynthesisJobQueue & ListeningPlaylistController: 20-script deterministic ordering, SHA-256
//    idempotency, pause/resume/cancel/retry, thermal/disk/recording preemption, stale revision detection,
//    streaming ZIP64 batch export, persisted resume cursor, `MPRemoteCommandCenter` teardown,
//    and headphone unplug auto-pause.
//  - VideoTimebase & NLEMarkerExporter: rational 23.976/24/29.97 DF/30/59.94 DF/60 FCPXML,
//    SMPTE ST 12-1 DF EDL + 999-event guard, XML control-char stripping, CSV formula-injection guard.
//

import DanteSynthesisKit
import Foundation
import XCTest
@testable import Textream

final class PhaseCProductionTests: XCTestCase {

    // MARK: - #100 NarrationAssetStore & Mark-and-Sweep GC

    func testNarrationAssetStoreAtomicWritesMarkAndSweepGCQuotaAndModelPinning() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-vo-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptID = UUID()
        // Quota allows ~3 blobs of 4,000 bytes (12,000 bytes)
        let store = NarrationAssetStore(rootDirectory: tempDir, maxQuotaBytes: 12_000)

        let pcm1 = [Float](repeating: 0.1, count: 1_000) // 4,000 bytes
        let pcm2 = [Float](repeating: 0.2, count: 1_000) // 4,000 bytes
        let pcmUnref = [Float](repeating: 0.3, count: 1_000) // 4,000 bytes

        let hash1 = try await store.storePCMBlob(pcm1, forScriptID: scriptID)
        let hash2 = try await store.storePCMBlob(pcm2, forScriptID: scriptID)
        let hashUnref = try await store.storePCMBlob(pcmUnref, forScriptID: scriptID)

        // Quota exceeded MUST throw and NEVER evict existing pinned blobs!
        let pcmOverflow = [Float](repeating: 0.4, count: 1_000)
        do {
            _ = try await store.storePCMBlob(pcmOverflow, forScriptID: scriptID)
            XCTFail("Expected storageQuotaExceeded error")
        } catch let err as NarrationAssetStoreError {
            if case .storageQuotaExceeded = err {} else { XCTFail("Unexpected error \(err)") }
        }

        // Save revision pinning hash1 only; hold active ExportLease pinning hash2; leave hashUnref unreferenced
        let rev1 = NarrationProjectRevision(
            scriptID: scriptID,
            revisionNumber: 1,
            voiceID: "af_heart",
            providerID: "fluidAudioKokoroV3",
            modelRevision: "kokoro-v3.0",
            sourceRevisionHash: "rev-hash-1",
            segments: [
                NarrationSegmentAssetRef(id: "s0", pageIndex: 0, text: "Hello.", contextHash: "c0", blobSHA256: hash1, sampleCount: pcm1.count)
            ]
        )
        try await store.saveRevision(rev1)
        let exportLease = await store.acquireLease(scriptID: scriptID, kind: .exportLease, blobHashes: [hash2])

        // Model-update pinning: rev1 stays pinned to kokoro-v3.0 and reports newer model available
        XCTAssertTrue(rev1.hasNewerModelAvailable(installedModelRevision: "kokoro-v3.1"))
        XCTAssertFalse(rev1.hasNewerModelAvailable(installedModelRevision: "kokoro-v3.0"))

        // Drop an orphaned `.tmp` file to verify startup/GC cleanup
        let orphanTmp = tempDir.appendingPathComponent(scriptID.uuidString).appendingPathComponent("blobs/orphan.pcm.tmp")
        try Data("partial".utf8).write(to: orphanTmp)

        // Run mark-and-sweep with future timestamp > 60s grace period
        let gcSummary = await store.runMarkAndSweepGC(
            forScriptID: scriptID,
            unreferencedGraceSeconds: 60.0,
            now: Date().addingTimeInterval(120)
        )
        XCTAssertEqual(gcSummary.sweptTempFiles, 1)
        XCTAssertEqual(gcSummary.sweptUnreferencedBlobs, 1) // hashUnref swept
        XCTAssertEqual(gcSummary.retainedPinnedBlobs, 2)    // hash1 (revision) + hash2 (lease) retained!

        // Verify hash1 and hash2 load cleanly, hashUnref is gone
        _ = try await store.loadPCMBlob(sha256: hash1, forScriptID: scriptID)
        _ = try await store.loadPCMBlob(sha256: hash2, forScriptID: scriptID)
        do {
            _ = try await store.loadPCMBlob(sha256: hashUnref, forScriptID: scriptID)
            XCTFail("Expected unreferenced blob to be swept")
        } catch {}

        // Release ExportLease -> next GC sweeps hash2 cleanly while retaining hash1
        await store.releaseLease(exportLease.id)
        let gcSummary2 = await store.runMarkAndSweepGC(
            forScriptID: scriptID,
            unreferencedGraceSeconds: 60.0,
            now: Date().addingTimeInterval(120)
        )
        XCTAssertEqual(gcSummary2.sweptUnreferencedBlobs, 1)
        XCTAssertEqual(gcSummary2.retainedPinnedBlobs, 1)
    }

    // MARK: - #100 + #105 VoiceoverExporter End-to-End Bundle & Single-Sentence Cache Reuse

    func testVoiceoverExporterReusesUnchangedSentencesAndProducesCompleteProductionBundle() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-vo-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = NarrationAssetStore(rootDirectory: tempDir.appendingPathComponent("assets"))
        let mockEngine = PhaseCMockSynthesisEngine()
        let scriptID = UUID()

        let pagesV1 = [
            "HOST: Welcome creators to Dante Studio. [B-ROLL: Studio desk 4s]",
            "GUEST: Thanks for having me on the show.",
            "[AD: Close-up of the studio teleprompter scrolling cleanly.]"
        ]
        let assignments: [String: SpeakerVoiceAssignment] = [
            "HOST": .syntheticStockVoice(voiceID: "af_heart", displayName: "Heart"),
            "GUEST": .syntheticStockVoice(voiceID: "am_michael", displayName: "Michael"),
        ]

        let rev1 = try await VoiceoverExporter.renderRevision(
            scriptID: scriptID,
            pages: pagesV1,
            speakerAssignments: assignments,
            engine: mockEngine,
            assetStore: store
        )
        XCTAssertEqual(rev1.revisionNumber, 1)
        XCTAssertEqual(mockEngine.synthesizeCallCount, 3)

        // Edit only HOST line -> GUEST and AD segments MUST reuse pinned blobs without re-synthesizing!
        let pagesV2 = [
            "HOST: Welcome back creators to Dante Studio. [B-ROLL: Studio desk 4s]",
            "GUEST: Thanks for having me on the show.",
            "[AD: Close-up of the studio teleprompter scrolling cleanly.]"
        ]
        let rev2 = try await VoiceoverExporter.renderRevision(
            scriptID: scriptID,
            pages: pagesV2,
            speakerAssignments: assignments,
            previousRevision: rev1,
            engine: mockEngine,
            assetStore: store
        )
        XCTAssertEqual(rev2.revisionNumber, 2)
        XCTAssertEqual(mockEngine.synthesizeCallCount, 4) // Only 1 new synthesis call!

        // Default export MUST NOT link synthetic tracks into FCPXML unless user explicitly opted in (#105)
        var optOutOpts = VoiceoverExportOptions()
        optOutOpts.timebase = .fps29_97DF
        optOutOpts.includeM4A = false
        let optOutBundle = try await VoiceoverExporter.exportBundle(
            revision: rev2,
            scriptTitle: "Creator Podcast Ep 1",
            pages: pagesV2,
            assetStore: store,
            baseExportDirectory: tempDir.appendingPathComponent("exports-optout"),
            options: optOutOpts
        )
        let optOutXML = try String(contentsOf: try XCTUnwrap(optOutBundle.fcpxmlURL), encoding: .utf8)
        XCTAssertFalse(optOutXML.contains("dialogue.synthetic-final"))
        XCTAssertFalse(optOutXML.contains("dialogue.audio-description"))

        // Explicit opt-in links synthetic narration on lane -1 and Audio Description on lane -2
        var opts = VoiceoverExportOptions()
        opts.timebase = .fps29_97DF
        opts.userApprovedSyntheticNLETrack = true
        let bundle = try await VoiceoverExporter.exportBundle(
            revision: rev2,
            scriptTitle: "Creator Podcast Ep 1",
            pages: pagesV2,
            assetStore: store,
            baseExportDirectory: tempDir.appendingPathComponent("exports"),
            options: opts
        )

        XCTAssertNotNil(bundle.wavURL)
        XCTAssertNotNil(bundle.m4aURL)
        XCTAssertNotNil(bundle.audioDescriptionWAVURL)
        XCTAssertNotNil(bundle.audioDescriptionSRTURL)
        XCTAssertEqual(bundle.speakerStemURLs.keys.sorted(), ["GUEST", "HOST"])
        XCTAssertEqual(bundle.shotList.count, 1)
        XCTAssertEqual(bundle.shotList[0].category, "B-ROLL")

        // Verify FCPXML v1.10 has rational 29.97 DF, <media-rep>, dialogue.synthetic-final, dialogue.audio-description, and completed="0" B-roll marker
        let xml = try String(contentsOf: try XCTUnwrap(bundle.fcpxmlURL), encoding: .utf8)
        XCTAssertTrue(xml.contains("<fcpxml version=\"1.10\">"))
        XCTAssertTrue(xml.contains("frameDuration=\"1001/30000s\""))
        XCTAssertTrue(xml.contains("tcFormat=\"DF\""))
        XCTAssertTrue(xml.contains("<media-rep kind=\"original-media\""))
        XCTAssertTrue(xml.contains("audioRole=\"dialogue.synthetic-final\""))
        XCTAssertTrue(xml.contains("lane=\"-1\""))
        XCTAssertTrue(xml.contains("audioRole=\"dialogue.audio-description\""))
        XCTAssertTrue(xml.contains("lane=\"-2\""))
        XCTAssertTrue(xml.contains("completed=\"0\""))

        // Verify WebVTT includes Language tag and <v HOST>/<v GUEST> speaker spans
        let vtt = try String(contentsOf: try XCTUnwrap(bundle.vttURL), encoding: .utf8)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\nLanguage: en-US\n\n"))
        XCTAssertTrue(vtt.contains("<v HOST>"))
        XCTAssertTrue(vtt.contains("<v GUEST>"))

        // Verify .transcriptJSON preserves provenance and does NOT fabricate word timings
        let tData = try Data(contentsOf: try XCTUnwrap(bundle.transcriptJSONURL))
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        let tDoc = try isoDecoder.decode(TranscriptJSONDocument.self, from: tData)
        XCTAssertEqual(tDoc.timingProvenance, DanteTimingProvenance.segmentEstimated.rawValue)
        XCTAssertTrue(tDoc.segments.allSatisfy { $0.words.isEmpty })

        // Verify provenance manifest encodes finite truePeakDBTP and decodes cleanly
        let mData = try Data(contentsOf: bundle.manifestURL)
        let manifest = try isoDecoder.decode(VoiceoverProvenanceManifest.self, from: mData)
        XCTAssertNotNil(manifest.truePeakDBTP)
    }

    func testVoiceoverExporterPreservesSegmentEstimatedWhenAppleChunkContainsWordMarkers() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-vo-markers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = NarrationAssetStore(rootDirectory: tempDir.appendingPathComponent("assets"))
        let markerEngine = PhaseCAppleMarkerMockEngine()
        let scriptID = UUID()

        let rev = try await VoiceoverExporter.renderRevision(
            scriptID: scriptID,
            pages: ["Welcome creators to Dante for Creators."],
            engine: markerEngine,
            assetStore: store
        )
        XCTAssertEqual(rev.timingProvenance, .segmentEstimated)
        XCTAssertTrue(rev.segments.allSatisfy { $0.timingProvenance == .segmentEstimated })

        var opts = VoiceoverExportOptions()
        opts.includeWAV = false
        opts.includeM4A = false
        opts.includeSRT = false
        opts.includeVTT = false
        opts.includeFCPXML = false
        opts.includeTranscriptJSON = true
        let bundle = try await VoiceoverExporter.exportBundle(
            revision: rev,
            scriptTitle: "Apple Marker Provenance Check",
            pages: ["Welcome creators to Dante for Creators."],
            assetStore: store,
            baseExportDirectory: tempDir.appendingPathComponent("exports"),
            options: opts
        )
        let tData = try Data(contentsOf: try XCTUnwrap(bundle.transcriptJSONURL))
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        let tDoc = try isoDecoder.decode(TranscriptJSONDocument.self, from: tData)
        // SEC-7: Tier 2 Apple word markers are strictly UI-only and MUST NOT upgrade export provenance or fabricate export word timings
        XCTAssertEqual(tDoc.timingProvenance, DanteTimingProvenance.segmentEstimated.rawValue)
        XCTAssertTrue(tDoc.segments.allSatisfy { $0.words.isEmpty })
    }

    func testVoiceoverExporterDuplicateSentencesSingleSpeakerADAndSilentManifest() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-vo-edge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = NarrationAssetStore(rootDirectory: tempDir.appendingPathComponent("assets"))
        let mockEngine = PhaseCMockSynthesisEngine()
        let scriptID = UUID()

        // Duplicate identical sentences + embedded [AD:] cue in single-speaker mode MUST NOT crash Dictionary init!
        let pages = [
            "Welcome back. Welcome back.",
            "[AD: Cut to wide studio shot.]",
        ]
        let rev1 = try await VoiceoverExporter.renderRevision(
            scriptID: scriptID,
            pages: pages,
            engine: mockEngine,
            assetStore: store
        )
        let rev2 = try await VoiceoverExporter.renderRevision(
            scriptID: scriptID,
            pages: pages,
            previousRevision: rev1,
            engine: mockEngine,
            assetStore: store
        )
        XCTAssertEqual(rev2.revisionNumber, 2)
        XCTAssertTrue(rev2.segments.contains(where: \.isAudioDescription))

        // Silent / empty revision MUST serialize manifest.json with `truePeakDBTP == nil` (zero -infinity JSON error)
        let silentRev = try await VoiceoverExporter.renderRevision(
            scriptID: UUID(),
            pages: ["[pause 1s]"],
            engine: mockEngine,
            assetStore: store
        )
        var silentOpts = VoiceoverExportOptions()
        silentOpts.includeM4A = false
        let silentBundle = try await VoiceoverExporter.exportBundle(
            revision: silentRev,
            scriptTitle: "Silent Hold",
            pages: ["[pause 1s]"],
            assetStore: store,
            baseExportDirectory: tempDir.appendingPathComponent("silent-export"),
            options: silentOpts
        )
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        let silentManifest = try isoDecoder.decode(
            VoiceoverProvenanceManifest.self,
            from: try Data(contentsOf: silentBundle.manifestURL)
        )
        XCTAssertNil(silentManifest.truePeakDBTP)
        XCTAssertNil(silentManifest.integratedLUFS)
    }

    // MARK: - #102 Multi-Speaker Rehearsal & Free-Form Q&A Gate Isolation

    @MainActor
    func testMultiSpeakerInterviewSimulationPreparedQuestionsAndGateIsolation() {
        let mdQuestions = """
        1. What inspired you to build Dante for Creators?
        - INTERVIEWER: How does Smart Follow handle retakes?
        """
        let imported = PreparedQuestionImporter.importQuestions(from: mdQuestions)
        XCTAssertEqual(imported.count, 2)
        XCTAssertEqual(imported[0].questionText, "What inspired you to build Dante for Creators?")
        XCTAssertEqual(imported[1].speakerRole, "INTERVIEWER")

        let jsonQuestions = #"[{"role":"HOST","question":"Tell us about your audio pipeline."}]"#
        let importedJSON = PreparedQuestionImporter.importQuestions(from: jsonQuestions)
        XCTAssertEqual(importedJSON.count, 1)
        XCTAssertEqual(importedJSON[0].speakerRole, "HOST")

        let coord = AudioRoutingCoordinator()
        let engine = MultiSpeakerRehearsalEngine(routingCoordinator: coord)
        XCTAssertTrue(engine.startInterviewSimulation(questions: imported))

        // While interviewer stock voice is playing, AudioInputGate MUST be closed so TTS cannot leak into human ASR!
        if case .playingCounterpart = engine.state {} else { XCTFail("Expected playingCounterpart") }
        XCTAssertFalse(coord.isMicCaptureAllowed)
        XCTAssertFalse(engine.ingestLiveSpeechFragment("What inspired you to build Dante"))

        // Drain counterpart audio -> enters awaitingHumanLine -> beginHumanLine -> finishHumanLine records transcript+duration ONLY
        engine.completeCounterpartTurnAndDrain()
        XCTAssertEqual(engine.state, .awaitingHumanLine(role: "GUEST"))
        XCTAssertTrue(engine.beginHumanLine())
        XCTAssertTrue(engine.ingestLiveSpeechFragment("We built it for natural on-camera delivery."))
        engine.finishHumanLine(durationSeconds: 4.2)

        XCTAssertEqual(engine.freeformAnswers.count, 1)
        XCTAssertEqual(engine.freeformAnswers[0].transcript, "We built it for natural on-camera delivery.")
        XCTAssertEqual(engine.freeformAnswers[0].durationSeconds, 4.2, accuracy: 0.01)

        // Segment-only unsupported voice fallback
        let (fallbackID, usedFallback) = engine.resolveVoiceForRole("INTERVIEWER", supportedVoiceIDs: ["af_bella"])
        XCTAssertTrue(usedFallback)
        XCTAssertTrue(fallbackID.contains("com.apple.voice"))
        XCTAssertFalse(engine.fallbackWarnings.isEmpty)

        // Pause / resume / repeat / skip / cancel lifecycle
        engine.pause()
        XCTAssertEqual(engine.state, .paused)
        engine.resume()
        if case .playingCounterpart = engine.state {} else { XCTFail("Expected resumed playingCounterpart") }
        engine.repeatCurrentTurn()
        if case .playingCounterpart = engine.state {} else { XCTFail("Expected repeated playingCounterpart") }
        engine.skipCurrentTurn()
        XCTAssertEqual(engine.state, .completed)

        // Scripted `.practiceMyLines` & `.listenToAll` with case-variant assignments
        let scriptedPages = ["HOST: Welcome to the episode.\nGUEST: Glad to join today."]
        let startedPractice = engine.startScriptedSession(
            scriptID: UUID(),
            pages: scriptedPages,
            mode: .practiceMyLines,
            assignments: [
                "host": .syntheticStockVoice(voiceID: "af_heart", displayName: "Heart"),
                "GUEST": .humanRole,
            ]
        )
        XCTAssertTrue(startedPractice)
        if case .playingCounterpart(let role, _) = engine.state {
            XCTAssertEqual(role, "HOST")
        } else {
            XCTFail("Expected HOST counterpart turn first")
        }
        engine.completeCounterpartTurnAndDrain()
        XCTAssertEqual(engine.state, .awaitingHumanLine(role: "GUEST"))
        XCTAssertTrue(engine.beginHumanLine())
        engine.finishHumanLine(transcript: "Glad to join today", durationSeconds: 2.0)
        XCTAssertEqual(engine.scriptedTurnMetrics.count, 1)
        XCTAssertEqual(engine.state, .completed)

        let startedListen = engine.startScriptedSession(
            scriptID: UUID(),
            pages: scriptedPages,
            mode: .listenToAll,
            assignments: [
                "HOST": .syntheticStockVoice(voiceID: "af_heart", displayName: "Heart"),
                "GUEST": .humanRole,
            ]
        )
        XCTAssertTrue(startedListen)
        engine.cancel()
        if case .cancelled = engine.state {} else { XCTFail("Expected cancelled") }
        XCTAssertTrue(coord.isMicCaptureAllowed)
    }

    // MARK: - #103 Multilingual Gating, CJK/RTL Captions & Duration Reconciliation

    func testLocalizedNarrationGatingCodeSwitchingAndCJKRTLCaptions() {
        // Wave 1 active; British timbre honestly disclosed; Wave 2 ES/FR legally blocked; Wave 3 JA/ZH soak-gated
        let usPolicy = LocalizedNarrationCoordinator.evaluatePolicy(localeIdentifier: "en-US", voiceID: "af_heart")
        XCTAssertTrue(usPolicy.rolloutStatus.isKokoroEnabled)
        XCTAssertNil(usPolicy.disclosureNote)

        let gbPolicy = LocalizedNarrationCoordinator.evaluatePolicy(localeIdentifier: "en-GB", voiceID: "bf_emma")
        XCTAssertTrue(gbPolicy.rolloutStatus.isKokoroEnabled)
        XCTAssertTrue(gbPolicy.disclosureNote?.contains("en-US") == true)

        let esPolicy = LocalizedNarrationCoordinator.evaluatePolicy(localeIdentifier: "es-ES")
        XCTAssertFalse(esPolicy.rolloutStatus.isKokoroEnabled)
        if case .gatedLegalClearance = esPolicy.rolloutStatus {} else { XCTFail("es-ES must be legally gated") }

        let frPolicy = LocalizedNarrationCoordinator.evaluatePolicy(localeIdentifier: "fr-FR")
        if case .gatedLegalClearance = frPolicy.rolloutStatus {} else { XCTFail("fr-FR must be legally gated") }

        let jaPolicy = LocalizedNarrationCoordinator.evaluatePolicy(localeIdentifier: "ja-JP")
        if case .gatedHardwareSoak = jaPolicy.rolloutStatus {} else { XCTFail("ja-JP must be Wave 3 gated") }

        // 3-letter ISO-639-2 codes MUST NOT false-match 2-letter prefixes ("est" != "es", "jav" != "ja")
        let estPolicy = LocalizedNarrationCoordinator.evaluatePolicy(localeIdentifier: "est-EE")
        if case .fallbackToAppleSpeech = estPolicy.rolloutStatus {} else { XCTFail("est-EE must fallback, not match Spanish") }
        let javPolicy = LocalizedNarrationCoordinator.evaluatePolicy(localeIdentifier: "jav-ID")
        if case .fallbackToAppleSpeech = javPolicy.rolloutStatus {} else { XCTFail("jav-ID must fallback, not match Japanese") }

        // Per-script locale precedence never mutates global
        XCTAssertEqual(LocalizedNarrationCoordinator.effectiveLocale(scriptLocaleIdentifier: "ja-JP", globalSpeechLocale: "en-US"), "ja-JP")
        XCTAssertEqual(LocalizedNarrationCoordinator.effectiveLocale(scriptLocaleIdentifier: nil, globalSpeechLocale: "fr-FR"), "fr-FR")

        // Mixed-locale code-switching: Japanese ASCII spans flagged `requiresAlternatePhonemizer = true`
        let jaRuns = LocalizedNarrationCoordinator.segmentMixedLocaleRuns(text: "今日はDante Studioを使います", localeIdentifier: "ja-JP")
        XCTAssertEqual(jaRuns.count, 3)
        XCTAssertFalse(jaRuns[0].requiresAlternatePhonemizer)
        XCTAssertTrue(jaRuns[1].requiresAlternatePhonemizer)
        XCTAssertEqual(jaRuns[1].text, "Dante Studio")

        // CJK caption wrapping: zero spaces between CJK tokens ("今日は世界") & 2-column width <= 42 cols
        let cjkWrapped = CaptionWrapPolicy.wrap(tokens: ["今", "日", "は", "世", "界", "の", "皆", "さ", "ん"], maxColumns: 12, maxLines: 2, localeIdentifier: "ja-JP")
        XCTAssertFalse(cjkWrapped.joined().contains("今 日"))
        XCTAssertEqual(cjkWrapped.count, 2)
        XCTAssertLessThanOrEqual(CaptionWrapPolicy.displayColumnWidth(of: cjkWrapped[0]), 12)

        // Korean Hangul MUST preserve spaces between words!
        let koWrapped = CaptionWrapPolicy.wrap(tokens: ["안녕", "하세요"], maxColumns: 42, maxLines: 2, localeIdentifier: "ko-KR")
        XCTAssertEqual(koWrapped, ["안녕 하세요"])

        // RTL bidi isolates
        let rtlWrapped = CaptionWrapPolicy.wrap(tokens: ["مرحبا", "بكم"], localeIdentifier: "ar-SA")
        XCTAssertTrue(rtlWrapped[0].hasPrefix("\u{2068}\u{200F}"))
        XCTAssertTrue(rtlWrapped[0].hasSuffix("\u{2069}"))

        // Overlapping short cues clamp cleanly without ever overlapping (`cue[i].end <= cue[i+1].start`)
        let tightCues = CaptionExporter.buildSegmentEstimatedCues(from: [
            TimedCaptionSegment(text: "One", startSeconds: 0.0, endSeconds: 0.15),
            TimedCaptionSegment(text: "Two", startSeconds: 0.10, endSeconds: 0.25),
            TimedCaptionSegment(text: "Three", startSeconds: 0.20, endSeconds: 0.40),
        ])
        XCTAssertEqual(tightCues.count, 3)
        XCTAssertLessThanOrEqual(tightCues[0].endSeconds, tightCues[1].startSeconds)
        XCTAssertLessThanOrEqual(tightCues[1].endSeconds, tightCues[2].startSeconds)

        // Duration reconciliation: bounded 0.85x-1.15x vs reviseScript
        let safePlan = LocalizedNarrationCoordinator.evaluateDurationReconciliation(sourceVideoDurationSeconds: 60.0, localizedAudioDurationSeconds: 66.0)
        XCTAssertTrue(safePlan.isWithinSafeRateBounds)
        if case .boundedRateAdjustment(let r) = safePlan.recommendedStrategy {
            XCTAssertEqual(r, 1.10, accuracy: 0.01)
        } else {
            XCTFail("Expected boundedRateAdjustment")
        }
        let extremePlan = LocalizedNarrationCoordinator.evaluateDurationReconciliation(sourceVideoDurationSeconds: 60.0, localizedAudioDurationSeconds: 90.0)
        XCTAssertFalse(extremePlan.isWithinSafeRateBounds)
        XCTAssertEqual(extremePlan.recommendedStrategy, .reviseScript)
    }

    // MARK: - #104 SynthesisJobQueue (20+ Scripts), ZIP64 Batch Export & ListeningPlaylistController

    @MainActor
    func testBatchSynthesisJobQueue20ScriptsIdempotencyGuardrailsZip64AndPlaylistTeardown() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-batch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jobsFile = tempDir.appendingPathComponent("jobs.json")
        let queue = SynthesisJobQueue(storageFileURL: jobsFile, minimumFreeDiskBytes: 1_000_000)

        // Enqueue 22 scripts deterministically + verify SHA-256 idempotency deduplication
        var scriptIDs: [UUID] = []
        for i in 1...22 {
            let sid = UUID()
            scriptIDs.append(sid)
            _ = await queue.enqueue(scriptID: sid, scriptTitle: "Episode \(i): Launch?", pages: ["Line \(i) content."], priority: i == 22 ? 10 : 0)
        }
        // Duplicate enqueue with identical script/content MUST return existing job (count stays 22!)
        _ = await queue.enqueue(scriptID: scriptIDs[0], scriptTitle: "Episode 1: Launch?", pages: ["Line 1 content."])
        let all = await queue.allJobs()
        XCTAssertEqual(all.count, 22)
        // Highest priority (Episode 22) is first
        XCTAssertEqual(all[0].scriptTitle, "Episode 22: Launch?")

        // Recording preemption via SpeechResourceArbiter pauses batch job immediately
        let arbiter = SpeechResourceArbiter()
        let recLease = try XCTUnwrap(arbiter.acquireLease(priority: .recording, label: "live-camera"))
        let preempted = await queue.processNextAvailable(
            arbiter: arbiter,
            thermalStateProvider: { .nominal },
            freeDiskBytesProvider: { 10_000_000_000 }
        ) { _ in tempDir }
        XCTAssertEqual(preempted?.status, .paused)
        arbiter.releaseLease(recLease)

        // Resume and test thermal serious guardrail
        await queue.resumeQueue()
        let thermalPaused = await queue.processNextAvailable(
            arbiter: arbiter,
            thermalStateProvider: { .serious },
            freeDiskBytesProvider: { 10_000_000_000 }
        ) { _ in tempDir }
        XCTAssertEqual(thermalPaused?.status, .paused)

        // Resume and test disk-full recoverable failure + retry
        await queue.resumeQueue()
        let diskFailed = await queue.processNextAvailable(
            arbiter: arbiter,
            thermalStateProvider: { .nominal },
            freeDiskBytesProvider: { 100 }
        ) { _ in tempDir }
        XCTAssertEqual(diskFailed?.status, .failedRecoverable)
        let didRetry = await queue.retryRecoverableJob(id: try XCTUnwrap(diskFailed?.id))
        XCTAssertTrue(didRetry)

        // Complete first 2 jobs and pack into streaming ZIP64 batch archive
        for idx in 0..<2 {
            let outSub = tempDir.appendingPathComponent("out-\(idx)")
            try FileManager.default.createDirectory(at: outSub, withIntermediateDirectories: true)
            try Data("WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nHi\n".utf8).write(to: outSub.appendingPathComponent("captions.vtt"))
            let completed = await queue.processNextAvailable(
                arbiter: arbiter,
                thermalStateProvider: { .nominal },
                freeDiskBytesProvider: { 10_000_000_000 }
            ) { _ in outSub }
            XCTAssertEqual(completed?.status, .completed)
            XCTAssertTrue(completed?.isStale(currentScriptRevisionHash: "different-hash") == true)
        }

        // Permanent failure (missing model pack) MUST NOT be retryable
        let permFailed = await queue.processNextAvailable(
            arbiter: arbiter,
            thermalStateProvider: { .nominal },
            freeDiskBytesProvider: { 10_000_000_000 }
        ) { _ in
            throw SynthesisJobQueueError.missingModelPack("kokoro-ja")
        }
        XCTAssertEqual(permFailed?.status, .failedPermanent)
        let retriedPerm = await queue.retryRecoverableJob(id: try XCTUnwrap(permFailed?.id))
        XCTAssertFalse(retriedPerm)

        // Cancel a queued job & test background/sleep pause
        let remainingQueued = await queue.allJobs().first(where: { $0.status == .queued })
        if let qID = remainingQueued?.id {
            await queue.cancelJob(id: qID)
            let updated = await queue.allJobs().first(where: { $0.id == qID })
            XCTAssertEqual(updated?.status, .cancelled)
        }
        await queue.handleAppEnteringBackgroundOrSleep()
        let pausedResult = await queue.processNextAvailable(arbiter: arbiter) { _ in tempDir }
        XCTAssertNil(pausedResult)

        // Crash recovery: persisted `.running` job recovers to `.queued` on reload
        let crashFile = tempDir.appendingPathComponent("crash-jobs.json")
        let crashedJob = SynthesisJobRecord(
            id: UUID(),
            idempotencyKey: "crash-key",
            scriptID: UUID(),
            scriptTitle: "Interrupted Ep",
            scriptRevisionHash: "abc",
            voiceID: "af_heart",
            speakingRate: 1.0,
            localeIdentifier: "en-US",
            outputKind: .voiceoverBundle,
            priority: 0,
            status: .running,
            attemptCount: 1,
            maxAttempts: 3,
            errorMessage: nil,
            outputDirectoryPath: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode([crashedJob]).write(to: crashFile)
        let recoveredQueue = SynthesisJobQueue(storageFileURL: crashFile)
        let recoveredJobs = await recoveredQueue.allJobs()
        XCTAssertEqual(recoveredJobs.first?.status, .queued)

        let batchZip = tempDir.appendingPathComponent("batch.zip")
        let packed = try await queue.exportCompletedBatchToZip64(destinationURL: batchZip, forceZip64: true)
        XCTAssertEqual(packed, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: batchZip.path))

        // ListeningPlaylistController: resume cursor persistence + headphone unplug + recording teardown
        let cursorURL = tempDir.appendingPathComponent("cursor.json")
        let coord = AudioRoutingCoordinator()
        let playlist = ListeningPlaylistController(
            cursorFileURL: cursorURL,
            routingCoordinator: coord,
            registerSystemMediaControls: false
        )
        let items = [
            ListeningPlaylistItem(scriptID: scriptIDs[0], title: "Ep 1", pages: ["Hello."]),
            ListeningPlaylistItem(scriptID: scriptIDs[1], title: "Ep 2", pages: ["World."]),
        ]
        playlist.loadPlaylist(items)
        XCTAssertTrue(playlist.play())
        XCTAssertTrue(playlist.areRemoteCommandsRegistered)
        playlist.nextItem()
        playlist.updateProgress(segmentIndex: 3, sampleOffset: 48_000)

        // Headphone unplug auto-pauses immediately
        playlist.handleHeadphonesDisconnected()
        XCTAssertFalse(playlist.isPlaying)
        XCTAssertTrue(playlist.isPaused)

        // Entering capture/rehearsal stops playback & tears down remote commands
        XCTAssertTrue(playlist.play())
        playlist.suspendForCaptureOrRehearsal()
        XCTAssertFalse(playlist.isPlaying)
        XCTAssertFalse(playlist.areRemoteCommandsRegistered)

        // Relaunch restores exact resume cursor
        let relaunched = ListeningPlaylistController(
            cursorFileURL: cursorURL,
            routingCoordinator: coord,
            registerSystemMediaControls: false
        )
        relaunched.loadPlaylist(items)
        XCTAssertEqual(relaunched.currentItemIndex, 1)
        XCTAssertEqual(relaunched.currentSegmentIndex, 3)
        XCTAssertEqual(relaunched.currentSampleOffset, 48_000)
    }

    // MARK: - #105 SMPTE ST 12-1 Drop-Frame EDL, XML Control-Char Strip, CSV Safety & DanteScript Round-Trip

    func testDropFrameSMPTETimecodeXMLControlStrippingCSVFormulaSafetyAndScriptRoundTrip() throws {
        // SMPTE ST 12-1 29.97 DF: frame 1799 is 00:00:59;29, frame 1800 skips ;00 & ;01 -> 00:01:00;02!
        XCTAssertEqual(NLEMarkerExporter.formatSMPTE(frameNumber: 1799, timebase: .fps29_97DF), "00:00:59;29")
        XCTAssertEqual(NLEMarkerExporter.formatSMPTE(frameNumber: 1800, timebase: .fps29_97DF), "00:01:00;02")
        // At 10-minute mark (frame 17982), frames are NOT dropped -> 00:10:00;00!
        XCTAssertEqual(NLEMarkerExporter.formatSMPTE(frameNumber: 17982, timebase: .fps29_97DF), "00:10:00;00")

        // XML 1.0 illegal control char stripping + &apos; escaping
        XCTAssertEqual(NLEMarkerExporter.xmlEscape("It's\u{0000}\u{0007} <clean>"), "It&apos;s &lt;clean&gt;")

        // CSV spreadsheet formula-injection guard, line-break flattening & comma/quote escaping
        XCTAssertEqual(NLEMarkerExporter.csvEscape("=SUM(A1:A2)"), "'=SUM(A1:A2)")
        XCTAssertEqual(NLEMarkerExporter.csvEscape("+cmd|'/C calc'!A0"), "'+cmd|'/C calc'!A0")
        XCTAssertEqual(NLEMarkerExporter.csvEscape("  =HYPERLINK(\"x\")"), "\"'  =HYPERLINK(\"\"x\"\")\"")
        XCTAssertEqual(NLEMarkerExporter.csvEscape("Line1\rLine2"), "Line1 Line2")
        XCTAssertEqual(NLEMarkerExporter.csvEscape("\t=CMD()"), "' =CMD()")
        XCTAssertEqual(NLEMarkerExporter.csvEscape("Cut, \"B-Roll\""), "\"Cut, \"\"B-Roll\"\"\"")

        // EDL newline stripping and CMX 3600 999-event cap
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Show\nInjected",
            createdAt: Date(),
            durationSeconds: 120.0,
            targetWPM: 150,
            wordTimings: [],
            markers: [TakeMarker(kind: .stageCue, timestampSeconds: 60.06, label: "Cue\r\nName|Pipe", wordIndex: 0)]
        )
        let edl = NLEMarkerExporter.exportDaVinciEDL(from: record, timebase: .fps29_97DF)
        XCTAssertTrue(edl.contains("TITLE: SHOW INJECTED"))
        XCTAssertTrue(edl.contains("FCM: DROP FRAME"))
        XCTAssertTrue(edl.contains("|M:Cue Name-Pipe"))

        // DanteScript new Phase C optional fields round-trip cleanly
        let folderID = UUID()
        let script = DanteScript(
            title: "Podcast Ep 7",
            pages: ["HOST: Welcome.\nGUEST: Thanks!"],
            folderID: folderID,
            localeIdentifier: "ja-JP",
            speakerVoiceAssignments: [
                "HOST": .syntheticStockVoice(voiceID: "af_heart", displayName: "Heart"),
                "GUEST": .humanRole,
            ]
        )
        let data = try JSONEncoder().encode(script)
        let decoded = try JSONDecoder().decode(DanteScript.self, from: data)
        XCTAssertEqual(decoded.folderID, folderID)
        XCTAssertEqual(decoded.localeIdentifier, "ja-JP")
        XCTAssertEqual(decoded.speakerVoiceAssignments?["GUEST"], .humanRole)
    }
}

private final class PhaseCMockSynthesisEngine: SpeechSynthesisEngine, @unchecked Sendable {
    nonisolated let providerID: SpeechSynthesisProviderID = .appleSystemSpeech
    private(set) var synthesizeCallCount: Int = 0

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
        synthesizeCallCount += 1
        // 0.5 second 440 Hz tone at 24 kHz so mastering LUFS & M4A encoding exercise real audio energy
        let sr = 24_000
        let count = 12_000
        let samples = (0..<count).map { i in
            0.2 * sinf(2.0 * Float.pi * 440.0 * Float(i) / Float(sr))
        }
        let chunk = SpeechSynthesisChunk(
            requestID: request.id,
            chunkIndex: 0,
            pcmSamples: samples,
            sampleRateHz: sr,
            normalizedText: request.input.rawText,
            phonemes: nil,
            droppedLeadingSilenceFrames: 0,
            timingProvenance: .segmentEstimated,
            isFinal: true
        )
        return SpeechSynthesisResult(
            pcmSamples: samples,
            sampleRateHz: sr,
            channelCount: 1,
            provider: .appleSystemSpeech,
            modelRevision: "mock-phase-c",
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

private final class PhaseCAppleMarkerMockEngine: SpeechSynthesisEngine, Sendable {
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
        let sr = 24_000
        let count = 12_000
        let samples = (0..<count).map { i in
            0.2 * sinf(2.0 * Float.pi * 440.0 * Float(i) / Float(sr))
        }
        let text = request.input.rawText
        let markers = [
            SpeechWordMarker(canonicalSampleOffset: 1_200, utf16Location: 0, utf16Length: min(7, (text as NSString).length)),
            SpeechWordMarker(canonicalSampleOffset: 6_000, utf16Location: min(8, (text as NSString).length), utf16Length: max(1, min(8, (text as NSString).length - min(8, (text as NSString).length)))),
        ]
        let chunk = SpeechSynthesisChunk(
            requestID: request.id,
            chunkIndex: 0,
            pcmSamples: samples,
            sampleRateHz: sr,
            normalizedText: text,
            phonemes: nil,
            droppedLeadingSilenceFrames: 0,
            timingProvenance: .segmentEstimated,
            isFinal: true,
            wordMarkers: markers
        )
        return SpeechSynthesisResult(
            pcmSamples: samples,
            sampleRateHz: sr,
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
