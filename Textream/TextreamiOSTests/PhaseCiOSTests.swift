//
//  PhaseCiOSTests.swift
//  TextreamiOSTests
//
//  iOS Swift 6 complete-concurrency parity tests for Pillar 06 Phase C (`#100`, `#102`, `#103`, `#104`, `#105`).
//

import DanteSynthesisKit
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

        model.setActiveLocaleIdentifier("ja-JP")
        XCTAssertEqual(model.effectiveSpeechLocaleIdentifier, "ja-JP")
        XCTAssertEqual(model.speechLocaleIdentifier, "en-US") // global default untouched!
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

        // CaptionWrapPolicy CJK + RTL + VideoTimebase DF
        let cjk = CaptionWrapPolicy.wrap(tokens: ["今", "日", "は"], localeIdentifier: "ja-JP")
        XCTAssertEqual(cjk, ["今日は"])
        XCTAssertEqual(NLEMarkerExporter.formatSMPTE(frameNumber: 1800, timebase: .fps29_97DF), "00:01:00;02")

        // NarrationAssetStore actor + ListeningPlaylistController Swift 6 safety
        let assetStore = NarrationAssetStore(rootDirectory: tempDir.appendingPathComponent("assets"))
        let scriptID = UUID()
        let hash = try await assetStore.storePCMBlob([0.1, -0.1, 0.2], forScriptID: scriptID)
        let loaded = try await assetStore.loadPCMBlob(sha256: hash, forScriptID: scriptID)
        XCTAssertEqual(loaded.count, 3)

        let playlist = ListeningPlaylistController(
            cursorFileURL: tempDir.appendingPathComponent("cursor.json"),
            registerSystemMediaControls: false
        )
        playlist.loadPlaylist([ListeningPlaylistItem(scriptID: scriptID, title: "Test", pages: ["Hi."])])
        XCTAssertTrue(playlist.play())
        playlist.suspendForCaptureOrRehearsal()
        XCTAssertFalse(playlist.isPlaying)
        XCTAssertFalse(playlist.areRemoteCommandsRegistered)
    }
}
