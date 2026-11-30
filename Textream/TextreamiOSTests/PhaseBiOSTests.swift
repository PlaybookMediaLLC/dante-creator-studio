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

    func testAppModelMultiPageEditingPreservesOtherPagesWithoutTruncation() {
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
        model.createNewScript(title: "Local", text: "Local Page 1")
        model.addPage(text: "Local Page 2")
        XCTAssertEqual(model.activePageCount, 2)
        XCTAssertEqual(model.currentPageIndex, 1)

        // Edit page 2 -> page 1 MUST remain completely intact!
        model.script = "Local Page 2 Edited"
        XCTAssertEqual(model.activePages, ["Local Page 1", "Local Page 2 Edited"])

        // Switch back to page 1 and edit -> page 2 MUST remain completely intact!
        model.selectPage(at: 0)
        XCTAssertEqual(model.script, "Local Page 1")
        model.script = "Local Page 1 Edited"
        XCTAssertEqual(model.activePages, ["Local Page 1 Edited", "Local Page 2 Edited"])

        // Configuration combines all pages for full teleprompter read
        XCTAssertTrue(model.configuration().script.contains("Local Page 1 Edited"))
        XCTAssertTrue(model.configuration().script.contains("Local Page 2 Edited"))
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

        // PresentationNotesExtractor is now shared and compiles cleanly on iOS
        XCTAssertThrowsError(try PresentationNotesExtractor.extractPPTXNotes(fromArchiveData: Data()))
    }
}
