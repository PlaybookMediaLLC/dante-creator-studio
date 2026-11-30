//
//  PhaseCiOSTests.swift
//  TextreamiOSTests
//
//  iOS Swift 6 complete-concurrency parity tests for Pillar 06 Phase C (`#100`, `#102`, `#103`, `#104`, `#105`).
//

import Foundation
import XCTest
@testable import TextreamiOS

@MainActor
final class PhaseCiOSTests: XCTestCase {

    func testPerScriptLocalePrecedenceDoesNotMutateGlobalSpeechLocale() {
        let suiteName = "dante.ios.phasec.locale.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults, filePersistence: nil)
        model.speechLocaleIdentifier = "en-US"
        XCTAssertEqual(model.effectiveSpeechLocaleIdentifier, "en-US")
        XCTAssertEqual(model.configuration().speechLocaleIdentifier, "en-US")

        model.setActiveLocaleIdentifier("ja-JP")
        XCTAssertEqual(model.effectiveSpeechLocaleIdentifier, "ja-JP")
        XCTAssertEqual(model.configuration().speechLocaleIdentifier, "ja-JP")
        XCTAssertEqual(model.speechLocaleIdentifier, "en-US") // global default untouched!

        // Duplicating a script preserves its per-script locale override
        let duplicated = model.duplicateScript(scriptID: model.selectedScriptID)
        XCTAssertEqual(duplicated?.localeIdentifier, "ja-JP")
    }

    func testPhaseCSharedAndSynthesisParityOnIOS() async throws {
        // Unified ScriptQueue persistence
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-ios-phasec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let qStore = ScriptQueuePersistence(fileURL: tempDir.appendingPathComponent("queues.json"))
        let q = ScriptQueue(title: "Monday Batch", scriptIDs: [UUID(), UUID()], includeHookVariants: true)
        XCTAssertTrue(qStore.upsert(q))
        XCTAssertEqual(qStore.loadAll().first?.title, "Monday Batch")

        // Speaker parser + WCAG AA speaker palette
        let turns = SpeakerScriptParser.parseTurns(
            pages: ["HOST: Welcome!\nGUEST: Happy to be here."],
            forceMultiSpeaker: true
        )
        XCTAssertEqual(turns.map(\.speakerRole), ["HOST", "GUEST"])
        let palette = DantePalette(colorScheme: .light)
        XCTAssertGreaterThanOrEqual(palette.speakerPalette(increasedContrast: true).count, 4)

        // CaptionWrapPolicy CJK + Hangul + RTL + VideoTimebase DF
        let cjk = CaptionWrapPolicy.wrap(tokens: ["今", "日", "は"], localeIdentifier: "ja-JP")
        XCTAssertEqual(cjk, ["今日は"])
        let ko = CaptionWrapPolicy.wrap(tokens: ["안녕", "하세요"], localeIdentifier: "ko-KR")
        XCTAssertEqual(ko, ["안녕 하세요"])
        XCTAssertEqual(NLEMarkerExporter.formatSMPTE(frameNumber: 1800, timebase: .fps29_97DF), "00:01:00;02")

        // LocalizedNarrationCoordinator exact subtag matching
        let estPolicy = LocalizedNarrationCoordinator.evaluatePolicy(localeIdentifier: "est-EE")
        if case .fallbackToAppleSpeech = estPolicy.rolloutStatus {} else { XCTFail("est-EE must fallback") }

        // MultiSpeakerRehearsalEngine Swift 6 gate isolation & deinit safety
        let coord = AudioRoutingCoordinator()
        do {
            let rehearsal = MultiSpeakerRehearsalEngine(routingCoordinator: coord)
            let qs = PreparedQuestionImporter.importQuestions(from: "1. What is new in Dante?")
            XCTAssertTrue(rehearsal.startInterviewSimulation(questions: qs))
            XCTAssertFalse(coord.isMicCaptureAllowed)
            rehearsal.completeCounterpartTurnAndDrain()
            XCTAssertTrue(coord.isMicCaptureAllowed)
        }

        // SynthesisJobQueue Swift 6 nonisolated static helpers + enqueue idempotency
        let jobQueue = SynthesisJobQueue(storageFileURL: tempDir.appendingPathComponent("jobs.json"))
        let scriptID = UUID()
        let job1 = await jobQueue.enqueue(scriptID: scriptID, scriptTitle: "iOS Ep 1", pages: ["Hello iOS."])
        let job2 = await jobQueue.enqueue(scriptID: scriptID, scriptTitle: "iOS Ep 1", pages: ["Hello iOS."])
        XCTAssertEqual(job1.id, job2.id)

        // NarrationAssetStore actor + ListeningPlaylistController Swift 6 safety
        let assetStore = NarrationAssetStore(rootDirectory: tempDir.appendingPathComponent("assets"))
        let hash = try await assetStore.storePCMBlob([0.1, -0.1, 0.2], forScriptID: scriptID)
        let loaded = try await assetStore.loadPCMBlob(sha256: hash, forScriptID: scriptID)
        XCTAssertEqual(loaded.count, 3)

        let playlist = ListeningPlaylistController(
            cursorFileURL: tempDir.appendingPathComponent("cursor.json"),
            routingCoordinator: coord,
            registerSystemMediaControls: false
        )
        playlist.loadPlaylist([ListeningPlaylistItem(scriptID: scriptID, title: "Test", pages: ["Hi."])])
        XCTAssertTrue(playlist.play())
        playlist.suspendForCaptureOrRehearsal()
        XCTAssertFalse(playlist.isPlaying)
        XCTAssertFalse(playlist.areRemoteCommandsRegistered)
    }
}
