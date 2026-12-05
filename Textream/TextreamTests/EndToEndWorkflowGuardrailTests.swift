//
//  EndToEndWorkflowGuardrailTests.swift
//  TextreamTests
//
//  End-to-end integration guardrails verifying complete creator workflows across
//  ScriptLibrary, ScriptSyncCoordinator, PromptMatcher, SmartTextFitEngine,
//  TakeTimelineRecorder, TakeHistoryStore, TakeExporters, and fault-recovery paths.
//

import CoreGraphics
import Foundation
import XCTest
@testable import Textream

final class EndToEndWorkflowGuardrailTests: XCTestCase {

    @MainActor
    func testFullCreatorWorkflowCreateSyncTrackRecordPersistAndExport() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteE2EWorkflow-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Create & persist scripts, then query via ScriptLibraryPersistence.filtered
        let libraryPersistence = ScriptLibraryPersistence(
            fileURL: tempDir.appendingPathComponent("scripts.json")
        )
        let scriptText = """
        [smile] Welcome back creators. Today we test the complete Dante pipeline from script to export.

        Smart Follow tracks your cadence naturally and recovers cleanly when you retake a line. [pause]
        """
        let mainScript = DanteScript(
            title: "Pipeline Launch Episode",
            pages: [scriptText],
            presetID: .youtubeStudio,
            targetWPM: 155,
            isPinned: true
        )
        let archivedScript = DanteScript(
            title: "Old Draft",
            pages: ["Archived intro notes."],
            targetWPM: 140
        )
        XCTAssertTrue(libraryPersistence.save([mainScript, archivedScript]))
        let reloaded = libraryPersistence.load()
        XCTAssertEqual(reloaded.count, 2)

        let queryHits = ScriptLibraryPersistence.filtered(reloaded, query: "complete dante pipeline")
        XCTAssertEqual(queryHits.map(\.id), [mainScript.id])

        // 2. Two-device sync via InMemoryScriptSyncTransport (Mac -> Cloud -> iOS -> conflict -> Mac)
        let cloud = InMemoryScriptSyncTransport()
        let macSync = ScriptSyncCoordinator(transport: cloud)
        let iosSync = ScriptSyncCoordinator(transport: cloud)

        let afterMacPush = await macSync.synchronize(localScripts: reloaded, enabled: true)
        XCTAssertEqual(afterMacPush.count, 2)

        var iosMerged = await iosSync.synchronize(localScripts: [], enabled: true)
        XCTAssertEqual(iosMerged.count, 2)

        // Simulate soft-deleting Old Draft on iOS
        if let idx = iosMerged.firstIndex(where: { $0.id == archivedScript.id }) {
            let deleteTime = DanteScript.nextMonotonicTimestamp(after: iosMerged[idx].syncTimestamp)
            iosMerged[idx].deletedAt = deleteTime
            iosMerged[idx].updatedAt = deleteTime
        }
        _ = await iosSync.synchronize(localScripts: iosMerged, enabled: true)

        let macAfterPull = await macSync.synchronize(localScripts: afterMacPush, enabled: true)
        let visibleOnMac = macAfterPull.filter { !$0.isDeleted }
        XCTAssertEqual(visibleOnMac.map(\.id), [mainScript.id])

        // 3. Smart Text Fit layout resolution never alters script text
        var fitConfig = SmartTextFitConfiguration.defaultForMac()
        fitConfig.isEnabled = true
        fitConfig.autoFit = true
        let fitResult = SmartTextFitEngine.resolve(
            script: mainScript.combinedText,
            baseFontSize: 28,
            viewport: CGSize(width: 640, height: 220),
            configuration: fitConfig,
            bounds: .macOverlay
        )
        XCTAssertGreaterThanOrEqual(fitResult.fontSize, SmartTextFitReadabilityBounds.macOverlay.minFontSize)
        XCTAssertGreaterThan(fitResult.textColumnWidth, 0)

        // 4. Live PromptMatcher speech tracking + TakeTimelineRecorder recording
        let promptScript = PromptScript(mainScript.combinedText)
        var matcher = PromptMatcher(source: promptScript, smartRetakeEnabled: true)
        var recorder = TakeTimelineRecorder(script: promptScript)
        recorder.markStart(at: 100.0)

        let spokenWords = promptScript.words.filter { !$0.isAnnotation }
        var transcript = ""
        var clock = 100.4
        for word in spokenWords {
            transcript += transcript.isEmpty ? word.text : " \(word.text)"
            let event = matcher.matchWithEvent(transcript: transcript)
            let isRetake = event.isRetake
            recorder.recordProgress(
                characterOffset: matcher.recognizedCharacterCount,
                at: clock,
                isRetake: isRetake
            )
            clock += 0.38
        }
        recorder.addManualMarker(label: "Clean B-roll cut", at: clock - 1.0)
        XCTAssertGreaterThan(matcher.recognizedCharacterCount, promptScript.characterCount / 2)

        let record = recorder.makeRecord(
            at: clock + 0.5,
            scriptTitle: mainScript.displayTitle,
            targetWPM: mainScript.targetWPM
        )
        let summary = TakeSummary(
            durationSeconds: record.durationSeconds,
            averageWPM: 152,
            targetWPM: mainScript.targetWPM,
            spokenWordsCompleted: spokenWords.count,
            totalSpokenWords: spokenWords.count,
            completionRatio: 1.0,
            retakeCount: 0,
            longestPauseSeconds: 0.4
        )

        // 5. Persist take to TakeHistoryStore + attach OBS output filename + verify indexed lookup
        let historyPersistence = TakeHistoryPersistence(baseDirectoryURL: tempDir)
        let historyStore = TakeHistoryStore(persistence: historyPersistence, pruneOrphansOnLaunch: false)
        let savedEntry = historyStore.saveTake(
            record: record,
            summary: summary,
            scriptID: mainScript.id,
            obsAnchored: true
        )
        XCTAssertNotNil(savedEntry)
        historyStore.attachOBSOutputFilename("2026-11-30_studio_take1.mov", to: record.id)

        XCTAssertEqual(historyStore.takeCount(forScriptID: mainScript.id), 1)
        XCTAssertEqual(historyStore.takeNumber(for: record.id), 1)

        let loadedRecord = try XCTUnwrap(historyStore.loadRecord(for: record.id))
        XCTAssertEqual(loadedRecord.obsOutputFilename, "2026-11-30_studio_take1.mov")

        // 6. Export captions, NLE markers, word-aligned JSON transcripts, and pre-cut rough-cut timelines
        let srt = CaptionExporter.exportSRT(from: loadedRecord)
        let vtt = CaptionExporter.exportVTT(from: loadedRecord)
        let fcpxml = NLEMarkerExporter.exportFCPXML(from: loadedRecord, frameRate: 30)
        let edl = NLEMarkerExporter.exportDaVinciEDL(from: loadedRecord, frameRate: 30)
        let csv = NLEMarkerExporter.exportPremiereCSV(from: loadedRecord, frameRate: 30)
        let transcriptCleanData = TakeExportFormat.transcriptJSON.renderData(record: loadedRecord)
        let transcriptFullData = TakeExportFormat.transcriptJSONFullTake.renderData(record: loadedRecord)
        let premiereJSONData = TakeExportFormat.premiereTranscriptJSON.renderData(record: loadedRecord)
        let roughFCPXML = TakeExportFormat.roughCutFCPXML.render(record: loadedRecord, frameRate: 30)
        let roughEDL = TakeExportFormat.roughCutEDL.render(record: loadedRecord, frameRate: 30)

        XCTAssertTrue(srt.contains("Welcome"))
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\n\n"))
        XCTAssertTrue(fcpxml.contains("Clean B-roll cut"))
        XCTAssertTrue(edl.contains("Clean B-roll cut"))
        XCTAssertTrue(csv.contains("Clean B-roll cut"))
        let decoder = TranscriptJSONExporter.makeDecoder()
        let decodedClean = try decoder.decode(WordAlignedTranscriptDocument.self, from: transcriptCleanData)
        let decodedFull = try decoder.decode(WordAlignedTranscriptDocument.self, from: transcriptFullData)
        let decodedPremiere = try decoder.decode(PremiereTranscriptDocument.self, from: premiereJSONData)
        XCTAssertEqual(decodedClean.mode, .cleanPass)
        XCTAssertEqual(decodedFull.mode, .fullTake)
        XCTAssertGreaterThan(decodedClean.wordCount, 0)
        XCTAssertTrue(decodedClean.segments.flatMap(\.words).contains { $0.word == "Welcome" })
        XCTAssertEqual(decodedPremiere.language, "en-us")
        XCTAssertFalse(decodedPremiere.segments.isEmpty)
        XCTAssertFalse(String(decoding: transcriptCleanData, as: UTF8.self).contains("2026-11-30_studio_take1.mov"))
        XCTAssertNotNil(historyStore.roughCutSummary(for: record.id))
        XCTAssertTrue(roughFCPXML.contains("<fcpxml version=\"1.10\">"))
        XCTAssertTrue(roughFCPXML.contains("2026-11-30_studio_take1.mov"))
        XCTAssertTrue(roughFCPXML.contains("Clean B-roll cut"))
        XCTAssertTrue(roughEDL.contains("AA/V"))
        XCTAssertTrue(roughEDL.contains("* FROM CLIP NAME: 2026-11-30_studio_take1.mov"))
    }

    @MainActor
    func testTakeHistoryFaultRecoveryCorruptIndexLossyEntriesAndFutureSchemaGuard() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteFaultRecovery-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = TakeHistoryPersistence(baseDirectoryURL: tempDir)
        let indexDir = persistence.indexFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)

        // Case 1: Completely corrupted JSON is backed up and fails gracefully without crashing.
        try Data("{corrupt-json".utf8).write(to: persistence.indexFileURL)
        XCTAssertEqual(persistence.loadIndexResult(), .corrupted)
        let filesAfterCorrupt = try FileManager.default.contentsOfDirectory(atPath: indexDir.path)
        XCTAssertTrue(filesAfterCorrupt.contains { $0.hasPrefix("index.corrupt-") })

        // Case 2: Future schema version enters read-only protection and refuses destructive overwrites.
        let futurePayload = #"{"version": 999, "entries": []}"#
        try Data(futurePayload.utf8).write(to: persistence.indexFileURL)
        let futureStore = TakeHistoryStore(persistence: persistence, pruneOrphansOnLaunch: false)
        XCTAssertTrue(futureStore.isReadOnlyFutureVersion)

        let dummyRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Blocked Write",
            createdAt: Date(),
            durationSeconds: 5.0,
            targetWPM: 150,
            wordTimings: [],
            markers: []
        )
        let dummySummary = TakeSummary(
            durationSeconds: 5.0,
            averageWPM: 150,
            targetWPM: 150,
            spokenWordsCompleted: 10,
            totalSpokenWords: 10,
            completionRatio: 1.0,
            retakeCount: 0,
            longestPauseSeconds: 0.2
        )
        XCTAssertNil(
            futureStore.saveTake(
                record: dummyRecord,
                summary: dummySummary,
                scriptID: nil,
                obsAnchored: false
            )
        )
        let stillOnDisk = try String(contentsOf: persistence.indexFileURL, encoding: .utf8)
        XCTAssertTrue(stillOnDisk.contains("999"))

        // Case 3: Lossy per-entry decoding preserves valid takes when a sibling entry is corrupted.
        let validID = UUID()
        let validTake = PersistedTakeEntry(
            id: validID,
            scriptID: nil,
            scriptTitle: "Surviving Good Take",
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            summary: dummySummary,
            wordTimingCount: 10,
            markerCount: 1,
            obsAnchored: false,
            obsOutputFilename: nil
        )
        XCTAssertTrue(persistence.saveIndex([validTake]))
        let savedJSON = try String(contentsOf: persistence.indexFileURL, encoding: .utf8)
        // Inject a malformed sibling entry into the `entries` JSON array.
        let injected = savedJSON.replacingOccurrences(
            of: "\"entries\":[",
            with: "\"entries\":[{\"id\":\"not-a-uuid\",\"broken\":true},"
        )
        XCTAssertNotEqual(injected, savedJSON)
        try Data(injected.utf8).write(to: persistence.indexFileURL)

        let lossyResult = persistence.loadIndexResult()
        guard case .loaded(let recoveredEntries) = lossyResult else {
            return XCTFail("Expected .loaded with surviving valid take, got \(lossyResult)")
        }
        XCTAssertEqual(recoveredEntries.map(\.id), [validID])
    }

    @MainActor
    func testMultiHookShootAllVariantsSyncTrackAndExportNLEMarkers() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteHookE2E-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Create script with 3 Hook Variants + Main Body and verify disk persistence + sync
        let script = DanteScript(
            title: "Hook A/B/C E2E Episode",
            pages: ["Here is the main body script that every hook leads into cleanly."],
            targetWPM: 160,
            hookVariants: [
                "Hook A asks a sharp curiosity question right away.",
                "Hook B opens with a bold contrarian stat.",
                "Hook C delivers a quick story opener."
            ],
            activeHookVariantIndex: 0
        )

        let persistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))
        XCTAssertTrue(persistence.save([script]))
        let reloaded = persistence.load()
        XCTAssertEqual(reloaded.first?.hookVariants.count, 3)

        let cloud = InMemoryScriptSyncTransport()
        let macSync = ScriptSyncCoordinator(transport: cloud)
        let iosSync = ScriptSyncCoordinator(transport: cloud)
        _ = await macSync.synchronize(localScripts: reloaded, enabled: true)
        let syncedOnIOS = await iosSync.synchronize(localScripts: [], enabled: true)
        let syncedScript = try XCTUnwrap(syncedOnIOS.first { $0.id == script.id })
        XCTAssertEqual(syncedScript.hookVariants, script.hookVariants)
        XCTAssertEqual(syncedScript.activeHookVariantIndex, 0)

        // 2. Build Film All Hook Variants plan and run timeline recording across all 4 stages
        let plan = HookVariantSessionPlan.build(
            hookVariants: syncedScript.hookVariants,
            activeHookVariantIndex: syncedScript.activeHookVariantIndex,
            pages: syncedScript.pages,
            pageTitles: syncedScript.pageTitles,
            filmAllHookVariants: true,
            initialBodyPageIndex: 0
        )
        XCTAssertEqual(plan.stages.count, 4)

        let stage0 = try XCTUnwrap(plan.stage(at: 0))
        let stage0Prompt = PromptScript(stage0.resolveText(hookVariants: syncedScript.hookVariants, pages: syncedScript.pages))
        var recorder = TakeTimelineRecorder(
            script: stage0Prompt,
            initialPageIndex: stage0.timelineSlot,
            initialChapterTitle: stage0.markerLabel,
            initialMarkerKind: stage0.markerKind
        )
        var clock: TimeInterval = 500.0
        recorder.markStart(at: clock, chapterTitle: stage0.markerLabel, markerKind: stage0.markerKind)

        for (stageIdx, stage) in plan.stages.enumerated() {
            let prompt = PromptScript(stage.resolveText(hookVariants: syncedScript.hookVariants, pages: syncedScript.pages))
            if stageIdx > 0 {
                recorder.switchPage(
                    to: prompt,
                    pageIndex: stage.timelineSlot,
                    chapterTitle: stage.markerLabel,
                    markerKind: stage.markerKind,
                    at: clock
                )
            }
            clock += 3.0
            recorder.recordProgress(characterOffset: prompt.characterCount, at: clock)
            // Account for 2-second inter-hook reset cue between hooks (0s into Main Body)
            clock += TimeInterval(stage.resetCueSecondsAfter)
        }

        let record = recorder.makeRecord(
            at: clock + 0.5,
            scriptTitle: syncedScript.displayTitle,
            targetWPM: syncedScript.targetWPM
        )

        // 3. Export .FCPXML, .EDL, and .CSV and verify every filmed hook + Main Body marker
        let fcpxml = NLEMarkerExporter.exportFCPXML(from: record, timebase: .fps30)
        let edl = NLEMarkerExporter.exportDaVinciEDL(from: record, timebase: .fps30)
        let csv = NLEMarkerExporter.exportPremiereCSV(from: record, timebase: .fps30)

        for expectedLabel in ["Hook A", "Hook B", "Hook C", "Main Body"] {
            XCTAssertTrue(fcpxml.contains("value=\"\(expectedLabel)\""), "Missing \(expectedLabel) in FCPXML")
            XCTAssertTrue(edl.contains("|M:\(expectedLabel)"), "Missing \(expectedLabel) in EDL")
            XCTAssertTrue(csv.contains(expectedLabel), "Missing \(expectedLabel) in Premiere CSV")
        }
    }

    @MainActor
    func testPreProductionPackagingThroughRehearseFilmAndPurgeWorkflow() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-e2e-packaging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))
        let thumbStore = ScriptThumbnailStore(directoryURL: tempDir.appendingPathComponent("Thumbnails", isDirectory: true))
        let transport = InMemoryScriptSyncTransport(available: true)
        let coordinator = ScriptSyncCoordinator(transport: transport, thumbnailStore: thumbStore)
        let store = ScriptLibraryStore(
            persistence: persistence,
            syncCoordinator: coordinator,
            notifyService: false,
            iCloudSyncEnabledProvider: { true },
            thumbnailStore: thumbStore
        )

        // 1. Write stage: add working title variants + Core Viewer Promise
        let script = store.createScript(
            title: "Creator Workflow",
            pages: ["Welcome back creators! In the next 15 seconds we will prove this setup works."]
        )
        XCTAssertTrue(store.updateActivePackaging(
            ScriptPackaging(
                workingTitles: ["Stop Wasting Hours on B-Roll", "The 15-Second Hook Framework"],
                selectedWorkingTitleIndex: 1,
                viewerPromise: "Prove the hook payoff immediately in frame one"
            ),
            immediateDiskWrite: true
        ))

        // 2. Rehearse & Film pre-shoot reference snapshot carries chosen title + promise
        let snapshot = PackagingReferenceSnapshot(packaging: store.activeScript?.normalizedPackaging)
        XCTAssertTrue(snapshot.hasContent)
        XCTAssertEqual(snapshot.chosenWorkingTitle, "The 15-Second Hook Framework")
        XCTAssertEqual(snapshot.viewerPromise, "Prove the hook payoff immediately in frame one")

        // 3. Sync to CloudKit & verify clean round-trip on peer
        await store.syncWithCloud()
        XCTAssertEqual(
            transport.storedScripts().first(where: { $0.id == script.id })?.normalizedPackaging?.chosenWorkingTitle,
            "The 15-Second Hook Framework"
        )

        // 4. Permanent delete scrubs packaging cleanly from CloudKit tombstone
        store.deleteScript(id: script.id)
        store.permanentlyDeleteScript(id: script.id)
        await store.syncWithCloud()
        XCTAssertNil(transport.storedScripts().first(where: { $0.id == script.id })?.normalizedPackaging)
    }
}

