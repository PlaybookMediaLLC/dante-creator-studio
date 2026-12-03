//
//  IOSParityAndStageIATests.swift
//  TextreamiOSTests
//
//  Swift 6 complete-concurrency tests for Child Track B (`#146` UX-7, FAIL-8, API-5, TEST-8):
//  - Parameterized TakeHistoryPersistence keyPrefix & non-empty prune guard
//  - AppModel Recently Deleted parity (restore, permanent delete, empty trash)
//  - SavedRecordingsStore `.limited` vs `.ready` missing-asset classification
//  - Adaptive 4-stage IOSStudioStage & searchable 5-group IOSSettingsGroup
//  - PromptSessionController Classic Auto-Scroll fallback
//

import Foundation
import Testing
@testable import TextreamiOS

@MainActor
struct IOSParityAndStageIATests {

    @Test
    func takeHistoryPersistenceSupportsCustomPrefixAndGuardsEmptyPrune() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-ios-take-prefix-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let iosPersistence = TakeHistoryPersistence(
            baseDirectoryURL: tempDir,
            keyPrefix: TakeHistoryPersistence.iosReadTakeKeyPrefix
        )
        let macPersistence = TakeHistoryPersistence(baseDirectoryURL: tempDir)

        #expect(macPersistence.keyPrefix == "mac-take-")
        #expect(iosPersistence.keyPrefix == "ios-read-take-")

        let iosTakeID = UUID()
        let orphanIOSTakeID = UUID()
        let macTakeID = UUID()

        let record = TakeTranscriptRecord(
            id: iosTakeID,
            scriptTitle: "iOS Read Take",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 12.0,
            targetWPM: 150,
            wordTimings: [],
            markers: []
        )
        #expect(iosPersistence.saveSidecar(record, for: iosTakeID))
        #expect(iosPersistence.hasSidecar(for: iosTakeID))
        #expect(!macPersistence.hasSidecar(for: iosTakeID))

        // Save an orphan iOS read take, a mac take, and a PHAsset-style sidecar in the same directory.
        let orphanRecord = TakeTranscriptRecord(
            id: orphanIOSTakeID,
            scriptTitle: "Orphan iOS",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 5.0,
            targetWPM: 150,
            wordTimings: [],
            markers: []
        )
        #expect(iosPersistence.saveSidecar(orphanRecord, for: orphanIOSTakeID))
        #expect(macPersistence.saveSidecar(record, for: macTakeID))
        #expect(iosPersistence.sidecarPersistence.save(record, for: "PHASSET-LOCAL-ID-1234"))

        let sidecarDir = iosPersistence.sidecarPersistence.directoryURL

        // Guard: empty keyPrefix MUST fail closed and prune nothing.
        TakeHistoryPersistence.pruneOrphanSidecars(
            in: sidecarDir,
            knownIDs: [],
            keyPrefix: "",
            olderThan: 0
        )
        #expect(iosPersistence.hasSidecar(for: orphanIOSTakeID))
        #expect(macPersistence.hasSidecar(for: macTakeID))
        #expect(iosPersistence.sidecarPersistence.exists(for: "PHASSET-LOCAL-ID-1234"))

        // Pruning with iosReadTakeKeyPrefix removes ONLY unreferenced ios-read-take-* sidecars.
        TakeHistoryPersistence.pruneOrphanSidecars(
            in: sidecarDir,
            knownIDs: [iosTakeID],
            keyPrefix: TakeHistoryPersistence.iosReadTakeKeyPrefix,
            olderThan: 0
        )
        #expect(iosPersistence.hasSidecar(for: iosTakeID))
        #expect(!iosPersistence.hasSidecar(for: orphanIOSTakeID))
        #expect(macPersistence.hasSidecar(for: macTakeID))
        #expect(iosPersistence.sidecarPersistence.exists(for: "PHASSET-LOCAL-ID-1234"))
    }

    @Test
    func appModelRecentlyDeletedRestoreAndPermanentPurgeParity() {
        let suiteName = "dante.ios.trash.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults, filePersistence: nil)
        let firstID = model.selectedScriptID
        model.createNewScript()
        let secondID = model.selectedScriptID
        #expect(firstID != secondID)

        // Soft delete puts script into Recently Deleted with 30-day retention.
        model.deleteScript(scriptID: secondID)
        #expect(model.recentlyDeletedScripts.count == 1)
        #expect(model.recentlyDeletedScripts.first?.id == secondID)
        #expect(model.recentlyDeletedScripts.first?.daysRemaining == ScriptTrashOperations.retentionDays)

        // Restore brings script back cleanly.
        let restoreOutcome = model.restoreScript(scriptID: secondID)
        #expect(restoreOutcome.restoredScript?.id == secondID)
        #expect(model.recentlyDeletedScripts.isEmpty)

        // Soft delete again and permanently purge.
        model.deleteScript(scriptID: secondID)
        #expect(model.recentlyDeletedScripts.count == 1)
        model.permanentlyDeleteScript(scriptID: secondID)
        #expect(model.recentlyDeletedScripts.isEmpty)
    }

    @Test
    func savedRecordingsClassifyMissingAssetsPreservesLimitedSidecars() {
        let remembered = ["asset-visible", "asset-unreturned-with-sidecar", "asset-unreturned-no-sidecar"]
        let fetched: Set<String> = ["asset-visible"]
        let sidecars: Set<String> = ["asset-visible", "asset-unreturned-with-sidecar"]

        // Under `.limited`, Photos withholds unselected assets; never classify as removed or prune.
        let limitedResult = SavedRecordingsStore.classifyMissingAssets(
            rememberedIdentifiers: remembered,
            fetchedIdentifiers: fetched,
            authorizationState: .limited,
            hasSidecar: { sidecars.contains($0) }
        )
        #expect(limitedResult.removedWithTranscript.isEmpty)
        #expect(!limitedResult.shouldPruneUnreturnedSidecars)

        // Under `.ready` (`.authorized`), missing videos that still have transcripts are surfaced.
        let authorizedResult = SavedRecordingsStore.classifyMissingAssets(
            rememberedIdentifiers: remembered,
            fetchedIdentifiers: fetched,
            authorizationState: .ready,
            hasSidecar: { sidecars.contains($0) }
        )
        #expect(authorizedResult.removedWithTranscript == ["asset-unreturned-with-sidecar"])
        #expect(!authorizedResult.shouldPruneUnreturnedSidecars)
    }

    @Test
    func adaptiveStagesAndSearchableSettingsGroupsCoverAllDomains() {
        #expect(IOSStudioStage.allCases == [.write, .rehearse, .film, .review])
        #expect(IOSSettingsGroup.allCases == [.general, .prompter, .voice, .connections, .shortcutsHardware])

        #expect(IOSSettingsGroup.matching(query: "").count == 5)
        #expect(IOSSettingsGroup.matching(query: "mirror").contains(.prompter))
        #expect(IOSSettingsGroup.matching(query: "icloud").contains(.connections))
        #expect(IOSSettingsGroup.matching(query: "kokoro").contains(.voice))
        #expect(IOSSettingsGroup.matching(query: "camera").contains(.shortcutsHardware))
        #expect(IOSSettingsGroup.matching(query: "appearance").contains(.general))
        #expect(SavedRecordingsGallery.PresentationMode.tab != .sheet)
    }

    @Test
    func promptSessionControllerSwitchToClassicFallbackEnablesPlayback() {
        let suiteName = "dante.ios.fallback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults, filePersistence: nil)
        model.followMode = .wordTracking
        model.sessionMode = .read
        model.cameraEnabled = false
        model.script = "Hello world this is a test script for classic fallback."

        let controller = PromptSessionController(configuration: model.configuration())
        #expect(controller.activeFollowMode == .wordTracking)
        #expect(!controller.isUsingClassicFallback)

        controller.switchToClassicFallback()
        #expect(controller.isUsingClassicFallback)
        #expect(controller.activeFollowMode == .classic)
        #expect(controller.canStartPrompt)
        #expect(controller.canAdjustScrollSpeed)
        #expect(controller.statusText == "Classic Auto-Scroll")
    }
}
