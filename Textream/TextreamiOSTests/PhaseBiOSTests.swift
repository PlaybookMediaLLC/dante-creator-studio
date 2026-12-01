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
import Testing
@testable import TextreamiOS

struct PhaseBiOSTests {

    @Test
    func appModelMultiPageEditingAndRelaunchPreservePagesWithoutTruncation() async {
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
        #expect(model.activePageCount == 3)

        // Edit page 2 (index 1) -> pages 0 and 2 MUST remain intact!
        model.selectPage(at: 1)
        #expect(model.script == "Page Two Original")
        model.script = "Page Two Edited on iOS"
        #expect(model.activePages == ["Page One Original", "Page Two Edited on iOS", "Page Three Original"])

        // Flush pending debounced disk save (matching iOS background lifecycle) before relaunching AppModel
        model.handleSceneDidEnterBackground()
        let relaunched = AppModel(defaults: defaults, filePersistence: nil, syncCoordinator: sync)
        #expect(relaunched.currentPageIndex == 1)
        #expect(relaunched.script == "Page Two Edited on iOS")
        #expect(relaunched.activePages == ["Page One Original", "Page Two Edited on iOS", "Page Three Original"])

        // Even if current page is cleared, canStart stays true when other pages have spoken content
        relaunched.script = ""
        #expect(relaunched.canStart)

        // Configuration exposes all pages via resolvedPages while tracking initialPageIndex
        let config = relaunched.configuration()
        #expect(config.resolvedPages == ["Page One Original", "", "Page Three Original"])
        #expect(config.initialPageIndex == 1)
    }

    @Test
    func phaseBSharedCoreParityOnIOS() {
        let raw = "Intro **bold** [pause 2s] [B-ROLL: screen 5s] Outro."
        #expect(abs(StageCueParser.totalExplicitSilenceSeconds(in: raw) - 2.0) < 0.001)

        let prompt = PromptScript(raw)
        let nsRaw = raw as NSString
        for word in prompt.words {
            #expect(nsRaw.substring(with: word.rawUTF16Range) == word.text)
        }

        let schedule = TimedScrollSchedule.build(rawText: raw, userExplicitDurationSeconds: 12.0)
        #expect(schedule.source == .userExplicitDuration)
        #expect(abs(schedule.totalDurationSeconds - 12.0) < 0.05)

        var dict = PronunciationDictionary(entries: [
            PronunciationEntry(term: "Dante", asrRecognitionAliases: ["donte"], synthesisSpokenAlias: "Dahn tay")
        ])
        dict.upsert(PronunciationEntry(term: "Dante", asrRecognitionAliases: ["danti"]), mergeAliasesOnly: true)
        #expect(dict.asrAliasMap(for: nil)["Dante"] == ["donte", "danti"])

        let profile = DeliveryProfile()
        let forecast = profile.forecastDuration(spokenWordCount: 150, presetID: .youtubeStudio)
        #expect(forecast.intervalMethod == .insufficientData)

        // PresentationNotesExtractor is now shared and compiles cleanly on iOS
        #expect(throws: (any Error).self) {
            _ = try PresentationNotesExtractor.extractPPTXNotes(fromArchiveData: Data())
        }
    }
}
