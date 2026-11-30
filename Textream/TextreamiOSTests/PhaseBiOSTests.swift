//
//  PhaseBiOSTests.swift
//  TextreamiOSTests
//
//  iOS-specific Phase B unit tests verifying:
//  - AppModel multi-page editing safety (never truncating Mac-synced multi-page scripts)
//  - PresentationNotesExtractor availability in Tier 1 Shared/ on iOS
//  - StageCueParser, PronunciationDictionary, DeliveryProfile, and TimedScrollSchedule parity on iOS
//

import Foundation
import XCTest
@testable import TextreamiOS

@MainActor
final class PhaseBiOSTests: XCTestCase {

    func testAppModelMultiPageEditingAndRelaunchPreservePagesWithoutTruncation() async {
        let suiteName = "dante.ios.multipage.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let multiPage = DanteScript(
            title: "Mac Synced Multi-Page",
            pages: ["Page One Original", "Page Two Original", "Page Three Original"]
        )
        let sync = ScriptSyncCoordinator(
            transport: InMemoryScriptSyncTransport(initialScripts: [multiPage])
        )
        let model = AppModel(defaults: defaults, filePersistence: nil, syncCoordinator: sync)
        await model.syncWithCloud()
        if let synced = model.scripts.first(where: { $0.id == multiPage.id }) {
            model.selectScript(synced)
        }
        XCTAssertEqual(model.activePageCount, 3)

        // Edit page 2 (index 1) -> pages 0 and 2 MUST remain intact!
        model.selectPage(at: 1)
        XCTAssertEqual(model.script, "Page Two Original")
        model.script = "Page Two Edited on iOS"
        XCTAssertEqual(model.activePages, ["Page One Original", "Page Two Edited on iOS", "Page Three Original"])

        // Relaunch AppModel from same defaults while on page 1 -> MUST restore page 1 cleanly without overwriting page 0!
        let relaunched = AppModel(defaults: defaults, filePersistence: nil, syncCoordinator: sync)
        XCTAssertEqual(relaunched.currentPageIndex, 1)
        XCTAssertEqual(relaunched.script, "Page Two Edited on iOS")
        XCTAssertEqual(relaunched.activePages, ["Page One Original", "Page Two Edited on iOS", "Page Three Original"])

        // Even if current page is cleared, canStart stays true when other pages have spoken content
        relaunched.script = ""
        XCTAssertTrue(relaunched.canStart)

        // Configuration combines all pages for full teleprompter read
        XCTAssertTrue(relaunched.configuration().script.contains("Page One Original"))
        XCTAssertTrue(relaunched.configuration().script.contains("Page Three Original"))
    }

    func testPhaseBSharedCoreParityOnIOS() {
        let raw = "Intro [pause 2s] [B-ROLL: screen 5s] Outro."
        XCTAssertEqual(StageCueParser.totalExplicitSilenceSeconds(in: raw), 2.0, accuracy: 0.001)

        let prompt = PromptScript(raw)
        let nsRaw = raw as NSString
        for word in prompt.words {
            XCTAssertEqual(nsRaw.substring(with: word.rawUTF16Range), word.text)
        }

        let schedule = TimedScrollSchedule.build(rawText: raw, userExplicitDurationSeconds: 12.0)
        XCTAssertEqual(schedule.source, .userExplicitDuration)
        XCTAssertEqual(schedule.totalDurationSeconds, 12.0, accuracy: 0.05)

        var dict = PronunciationDictionary(entries: [
            PronunciationEntry(term: "Dante", asrRecognitionAliases: ["donte"], synthesisSpokenAlias: "Dahn tay")
        ])
        dict.upsert(PronunciationEntry(term: "Dante", asrRecognitionAliases: ["danti"]), mergeAliasesOnly: true)
        XCTAssertEqual(dict.asrAliasMap(for: nil)["Dante"], ["donte", "danti"])

        let profile = DeliveryProfile()
        let forecast = profile.forecastDuration(spokenWordCount: 150, presetID: .youtubeStudio)
        XCTAssertEqual(forecast.intervalMethod, .insufficientData)

        // PresentationNotesExtractor is now shared and compiles cleanly on iOS
        XCTAssertThrowsError(try PresentationNotesExtractor.extractPPTXNotes(fromArchiveData: Data()))
    }
}
