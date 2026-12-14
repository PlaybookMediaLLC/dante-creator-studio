//
//  TakeExportTests.swift
//  TextreamTests
//
//  Unit tests for Phase 3: word-level take timeline recording, clean-pass
//  retake deduplication, .srt/.vtt caption formatting, FCPXML/EDL/CSV NLE
//  marker exports, and sidecar JSON persistence.
//

import AppKit
import SwiftUI
import XCTest
@testable import Textream

final class TakeExportTests: XCTestCase {

    func testTimelineRecorderTracksRetakesAndResolvesCleanFinalPass() {
        let text = "[hook] Welcome back creators. Today we test clean captions."
        let script = PromptScript(text)
        let spoken = script.words.filter { !$0.isAnnotation }
        XCTAssertEqual(spoken.count, 8)

        var recorder = TakeTimelineRecorder(script: script)
        recorder.markStart(at: 10.0)
        // First pass through word 4 ("creators.")
        recorder.recordProgress(characterOffset: spoken[2].characterRange.upperBound, at: 11.5)
        recorder.recordProgress(characterOffset: spoken[4].characterRange.upperBound, at: 12.8)
        // Stumble & retake back to word 3 ("Today")
        recorder.recordProgress(characterOffset: spoken[3].characterRange.lowerBound, at: 13.5, isRetake: true)
        // Clean final pass through end
        recorder.recordProgress(characterOffset: spoken[5].characterRange.upperBound, at: 15.0)
        recorder.recordProgress(characterOffset: spoken[7].characterRange.upperBound, at: 16.5)
        recorder.addManualMarker(label: "B-roll cut", at: 16.0)

        let record = recorder.makeRecord(at: 17.0, scriptTitle: "Studio Demo", targetWPM: 150)

        // Should have Take Start + Retake + Manual Marker
        XCTAssertTrue(record.markers.contains { $0.kind == .goodTakeStart })
        XCTAssertTrue(record.markers.contains { $0.kind == .retake })
        XCTAssertTrue(record.markers.contains { $0.kind == .manual && $0.label == "B-roll cut" })

        // Clean final pass should contain every spoken word once, without duplicating retaken words
        let clean = record.resolvedWordTimings(cleanPassOnly: true)
        XCTAssertEqual(clean.map(\.text), ["Welcome", "back", "creators.", "Today", "we", "test", "clean", "captions."])
        // The retaken word "Today" (index 3) should use the later pass timestamp (> 3.5s)
        XCTAssertGreaterThan(clean[3].startSeconds, 3.0)
    }

    func testSRTAndVTTExportersProduceValidFormattedCaptions() {
        let samples: [WordTimingSample] = [
            WordTimingSample(wordIndex: 0, text: "Hello", startSeconds: 0.5, endSeconds: 0.9, passIndex: 0),
            WordTimingSample(wordIndex: 1, text: "creators.", startSeconds: 0.9, endSeconds: 1.4, passIndex: 0),
            WordTimingSample(wordIndex: 2, text: "Dante", startSeconds: 2.8, endSeconds: 3.2, passIndex: 0),
            WordTimingSample(wordIndex: 3, text: "syncs", startSeconds: 3.2, endSeconds: 3.6, passIndex: 0),
            WordTimingSample(wordIndex: 4, text: "captions!", startSeconds: 3.6, endSeconds: 4.1, passIndex: 0)
        ]
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Intro Video",
            createdAt: Date(),
            durationSeconds: 4.5,
            targetWPM: 150,
            wordTimings: samples,
            markers: []
        )

        let srt = CaptionExporter.exportSRT(from: record)
        XCTAssertTrue(srt.contains("1\n00:00:00,500 --> 00:00:01,400\nHello creators."))
        XCTAssertTrue(srt.contains("2\n00:00:02,800 --> 00:00:04,100\nDante syncs captions!"))

        let vtt = CaptionExporter.exportVTT(from: record)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\n\n"))
        XCTAssertTrue(vtt.contains("00:00:00.500 --> 00:00:01.400\nHello creators."))
        XCTAssertTrue(vtt.contains("00:00:02.800 --> 00:00:04.100\nDante syncs captions!"))
    }

    func testNLEMarkerExportersGenerateValidFCPXMLResolveEDLAndPremiereCSV() {
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Launch & Review <4K>",
            createdAt: Date(),
            durationSeconds: 65.0,
            targetWPM: 150,
            wordTimings: [],
            markers: [
                TakeMarker(kind: .goodTakeStart, timestampSeconds: 0.0, label: "Take Start", wordIndex: 0),
                TakeMarker(kind: .retake, timestampSeconds: 12.5, label: "Retake from \"audio\"", wordIndex: 18),
                TakeMarker(kind: .pageBreak, timestampSeconds: 40.0, label: "Page 2", wordIndex: 60)
            ]
        )

        let fcpxml = NLEMarkerExporter.exportFCPXML(from: record, frameRate: 30)
        XCTAssertTrue(fcpxml.contains("<fcpxml version=\"1.10\">"))
        XCTAssertTrue(fcpxml.contains("Launch &amp; Review &lt;4K&gt;"))
        XCTAssertTrue(fcpxml.contains("<chapter-marker start=\"0/30s\""))
        XCTAssertTrue(fcpxml.contains("<marker start=\"375/30s\""))
        XCTAssertTrue(fcpxml.contains("Retake from &quot;audio&quot;"))

        let edl = NLEMarkerExporter.exportDaVinciEDL(from: record, frameRate: 30)
        XCTAssertTrue(edl.contains("FCM: NON-DROP FRAME"))
        XCTAssertTrue(edl.contains("ResolveColorGreen"))
        XCTAssertTrue(edl.contains("ResolveColorRed"))
        XCTAssertTrue(edl.contains("00:00:12:15"))

        let csv = NLEMarkerExporter.exportPremiereCSV(from: record, frameRate: 30)
        XCTAssertTrue(csv.hasPrefix("Marker Name,Description,In,Out,Duration,Marker Type\n"))
        XCTAssertTrue(csv.contains("00:00:12:15"))
        XCTAssertTrue(csv.contains(",Chapter\n"))
    }

    func testSidecarPersistenceSavesLoadsAndDeletesCleanly() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteSidecarTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TakeSidecarPersistence(directoryURL: tempDir)
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Sidecar Test",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 12.0,
            targetWPM: 160,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Ready", startSeconds: 0.2, endSeconds: 0.7, passIndex: 0)
            ],
            markers: [
                TakeMarker(kind: .manual, timestampSeconds: 1.0, label: "Clip highlight", wordIndex: 0)
            ]
        )

        let assetKey = "PHAsset/12345:L0/001"
        XCTAssertTrue(store.save(record, for: assetKey))
        let loaded = store.load(for: assetKey)
        XCTAssertEqual(loaded?.scriptTitle, "Sidecar Test")
        XCTAssertEqual(loaded?.wordTimings.count, 1)
        XCTAssertEqual(loaded?.markers.count, 1)

        store.delete(for: assetKey)
        XCTAssertNil(store.load(for: assetKey))
        XCTAssertFalse(store.exists(for: assetKey))
    }

    func testTakeSummaryCodableRoundTripAndNonFiniteSanitization() throws {
        let raw = TakeSummary(
            durationSeconds: .nan,
            averageWPM: -10,
            targetWPM: 150,
            spokenWordsCompleted: 12,
            totalSpokenWords: 10,
            completionRatio: .infinity,
            retakeCount: -2,
            longestPauseSeconds: -.infinity
        )
        XCTAssertEqual(raw.durationSeconds, 0)
        XCTAssertEqual(raw.averageWPM, 0)
        XCTAssertEqual(raw.completionRatio, 0)
        XCTAssertEqual(raw.retakeCount, 0)
        XCTAssertEqual(raw.longestPauseSeconds, 0)

        let valid = TakeSummary(
            durationSeconds: 42.5,
            averageWPM: 148,
            targetWPM: 150,
            spokenWordsCompleted: 105,
            totalSpokenWords: 120,
            completionRatio: 0.875,
            retakeCount: 2,
            longestPauseSeconds: 2.3
        )
        let data = try JSONEncoder().encode(valid)
        let decoded = try JSONDecoder().decode(TakeSummary.self, from: data)
        XCTAssertEqual(decoded, valid)
    }

    func testTakeTranscriptRecordLegacyDecodeAndUnknownMarkerKindFallback() throws {
        let legacyJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "scriptTitle": "Legacy Take",
          "createdAt": 1700000000,
          "durationSeconds": 18.5,
          "targetWPM": 150,
          "wordTimings": [
            {
              "wordIndex": 0,
              "text": "Hello",
              "startSeconds": 0.5,
              "endSeconds": 1.0,
              "passIndex": 0
            }
          ],
          "markers": [
            {
              "id": "66666666-7777-8888-9999-aaaaaaaaaaaa",
              "kind": "futureMarkerTypeFromV2",
              "timestampSeconds": 3.0,
              "label": "Future Marker",
              "wordIndex": 0
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(TakeTranscriptRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.scriptTitle, "Legacy Take")
        XCTAssertNil(decoded.scriptID)
        XCTAssertNil(decoded.obsAnchored)
        XCTAssertNil(decoded.obsOutputFilename)
        XCTAssertEqual(decoded.markers.first?.kind, .manual)
    }

    func testTimelineRecorderBidirectionalAnchorStart() {
        let script = PromptScript("One two three four five six")
        let spoken = script.words.filter { !$0.isAnnotation }

        // Direction 1: anchor earlier than initial start shifts events forward
        var shiftForward = TakeTimelineRecorder(script: script)
        shiftForward.markStart(at: 100.0)
        shiftForward.recordProgress(characterOffset: spoken[1].characterRange.upperBound, at: 101.0)
        shiftForward.addManualMarker(label: "Beat", at: 101.5)
        shiftForward.anchorStart(at: 98.0, label: "OBS Record Start", isOBSAnchored: true)

        let forwardRecord = shiftForward.makeRecord(at: 103.0, scriptTitle: "Shift Forward", targetWPM: 150)
        XCTAssertEqual(forwardRecord.obsAnchored, true)
        XCTAssertEqual(forwardRecord.markers.filter { $0.kind == .goodTakeStart }.count, 1)
        XCTAssertEqual(forwardRecord.markers.first(where: { $0.kind == .goodTakeStart })?.timestampSeconds, 0)
        let beatForward = forwardRecord.markers.first(where: { $0.label == "Beat" })
        XCTAssertEqual(beatForward?.timestampSeconds ?? -1, 3.5, accuracy: 0.01)

        // Direction 2: anchor later than initial start drops pre-OBS words/markers cleanly
        var dropPreOBS = TakeTimelineRecorder(script: script)
        dropPreOBS.markStart(at: 100.0)
        dropPreOBS.recordProgress(characterOffset: spoken[1].characterRange.upperBound, at: 101.0)
        dropPreOBS.addManualMarker(label: "Too Early", at: 101.2)
        dropPreOBS.anchorStart(at: 105.0, label: "OBS Record Start", isOBSAnchored: true)
        dropPreOBS.recordProgress(characterOffset: spoken[3].characterRange.upperBound, at: 106.5)
        dropPreOBS.addManualMarker(label: "In Sync", at: 107.0)

        let droppedRecord = dropPreOBS.makeRecord(at: 108.0, scriptTitle: "Drop Pre-OBS", targetWPM: 150)
        XCTAssertFalse(droppedRecord.markers.contains(where: { $0.label == "Too Early" }))
        XCTAssertEqual(droppedRecord.markers.first(where: { $0.label == "In Sync" })?.timestampSeconds ?? -1, 2.0, accuracy: 0.01)
        XCTAssertEqual(droppedRecord.markers.filter { $0.kind == .goodTakeStart }.count, 1)
        XCTAssertTrue(droppedRecord.wordTimings.allSatisfy { $0.startSeconds >= 0 && $0.endSeconds >= $0.startSeconds })
    }

    func testMultiPageLinearNonZeroStartAndBackwardRevisitKeepMonotonicCaptions() {
        let p1 = PromptScript("Alpha beta gamma")
        let p2 = PromptScript("Delta epsilon zeta")
        let p3 = PromptScript("Eta theta iota")

        // Start on Page 2 (index 1), jump back to Page 1 (index 0), then Page 3 (index 2), then revisit Page 1
        var recorder = TakeTimelineRecorder(script: p2, initialPageIndex: 1)
        recorder.anchorStart(at: 50.0, label: "OBS Record Start", isOBSAnchored: true)
        recorder.recordProgress(characterOffset: p2.words[2].characterRange.upperBound, at: 52.0, isRetake: false)

        recorder.switchToPage(index: 0, script: p1, at: 53.0)
        recorder.recordProgress(characterOffset: p1.words[2].characterRange.upperBound, at: 55.0, isRetake: false)

        recorder.switchToPage(index: 2, script: p3, at: 56.0)
        recorder.recordProgress(characterOffset: p3.words[2].characterRange.upperBound, at: 58.0, isRetake: false)

        // Revisit Page 1 at a later timestamp
        recorder.switchToPage(index: 0, script: p1, at: 59.0)
        recorder.recordProgress(characterOffset: p1.words[2].characterRange.upperBound, at: 61.0, isRetake: false)

        let record = recorder.makeRecord(at: 62.0, scriptTitle: "Multi Page", targetWPM: 150)
        XCTAssertEqual(record.markers.filter { $0.kind == .retake }.count, 0, "Page transitions must not create phantom retakes")
        XCTAssertEqual(record.markers.filter { $0.kind == .pageBreak }.count, 3)
        XCTAssertEqual(record.markers.first(where: { $0.kind == .goodTakeStart })?.timestampSeconds, 0)

        let clean = record.resolvedWordTimings(cleanPassOnly: true)
        for i in 1..<clean.count {
            XCTAssertGreaterThanOrEqual(clean[i].startSeconds, clean[i - 1].startSeconds)
        }

        let cues = CaptionExporter.buildCues(from: record)
        XCTAssertFalse(cues.isEmpty)
        for i in 0..<cues.count {
            XCTAssertGreaterThan(cues[i].endSeconds, cues[i].startSeconds)
            if i > 0 {
                XCTAssertGreaterThanOrEqual(cues[i].startSeconds, cues[i - 1].endSeconds)
            }
        }
    }

    func testNLEExportersHandleFrameRatesGapCoverageSMPTEAndEscaping() {
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Title\u{0007}\r\nLine2",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 10.0,
            targetWPM: 150,
            wordTimings: [],
            markers: [
                TakeMarker(kind: .manual, timestampSeconds: 14.5, label: "Late\r\nMarker\u{000B}", wordIndex: 0)
            ]
        )

        XCTAssertEqual(TakeExportFormat.normalizedFrameRate(24), 24)
        XCTAssertEqual(TakeExportFormat.normalizedFrameRate(25), 25)
        XCTAssertEqual(TakeExportFormat.normalizedFrameRate(30), 30)
        XCTAssertEqual(TakeExportFormat.normalizedFrameRate(60), 60)
        XCTAssertEqual(TakeExportFormat.normalizedFrameRate(29), 30)
        XCTAssertEqual(TakeExportFormat.normalizedFrameRate(0), 30)

        for fps in TakeExportFormat.supportedFrameRates {
            let fcpxml = NLEMarkerExporter.exportFCPXML(from: record, frameRate: fps)
            XCTAssertFalse(fcpxml.contains("\u{0007}"))
            XCTAssertFalse(fcpxml.contains("\u{000B}"))
            XCTAssertTrue(fcpxml.contains("frameDuration=\"1/\(fps)s\""))
            // Gap duration must cover marker at 14.5s + 1 frame even though durationSeconds was 10.0s
            let minFrames = Int((14.5 * Double(fps)).rounded()) + 1
            XCTAssertTrue(fcpxml.contains("duration=\"\(minFrames)/\(fps)s\""))

            let edl = NLEMarkerExporter.exportDaVinciEDL(from: record, frameRate: fps)
            XCTAssertTrue(edl.contains("Late Marker"))
            // Ensure EDL in/out timecodes differ by 1 frame (never identical tcIn == tcOut)
            let eventLine = edl.split(separator: "\n").first { $0.hasPrefix("001 ") }
            XCTAssertNotNil(eventLine)
            let tokens = eventLine!.split(separator: " ")
            XCTAssertGreaterThanOrEqual(tokens.count, 8)
            XCTAssertNotEqual(tokens[4], tokens[5], "EDL timecode in and out must differ by 1 frame at \(fps)fps")

            let csv = NLEMarkerExporter.exportPremiereCSV(from: record, frameRate: fps)
            XCTAssertFalse(csv.contains("\r"))
        }

        // CSV formula injection neutralization (CWE-1236) + extreme/non-finite timestamps never trap
        let hostileRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "=HYPERLINK(\"http://evil\")",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: .infinity,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Safe ---> arrow\u{0007}", startSeconds: 1e20, endSeconds: .nan, passIndex: 0)
            ],
            markers: [
                TakeMarker(kind: .manual, timestampSeconds: 1e20, label: "=SUM(A1:A2)\r\nNext", wordIndex: 0),
                TakeMarker(kind: .manual, timestampSeconds: 2.0, label: "+cmd|' /C calc'!A0", wordIndex: 0)
            ]
        )
        let hostileCSV = NLEMarkerExporter.exportPremiereCSV(from: hostileRecord, frameRate: 30)
        XCTAssertTrue(hostileCSV.contains("'=SUM(A1:A2) Next"))
        XCTAssertTrue(hostileCSV.contains("'+cmd|' /C calc'!A0"))
        XCTAssertFalse(hostileCSV.contains("\r"))
        let hostileVTT = CaptionExporter.exportVTT(from: hostileRecord)
        XCTAssertTrue(hostileVTT.contains("Safe -&gt; arrow"))
        XCTAssertFalse(hostileVTT.contains("Safe --> arrow"))
        XCTAssertFalse(hostileVTT.contains("Safe ---> arrow"))
        XCTAssertFalse(hostileVTT.contains("\u{0007}"))

        XCTAssertEqual(
            TakeExportFormat.srt.suggestedFilename(baseTitle: "  My --- Video!!  ", takeNumber: 3),
            "My-Video-Take-3.srt"
        )
        XCTAssertEqual(
            TakeExportFormat.srt.suggestedFilename(baseTitle: "My Video", takeNumber: 0),
            "My-Video.srt"
        )
    }

    @MainActor
    func testTakeSessionControllerGuardsZeroWordAbortsDoubleFinalizeAndLiveScriptUpdates() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteTakeSessionTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = TakeHistoryStore(persistence: TakeHistoryPersistence(baseDirectoryURL: tempDir))
        let controller = TakeSessionController()
        let scriptID = UUID()
        let script = PromptScript("Hello studio creators ready to roll")

        // 1. Aborted 0-word, 0-marker take does NOT persist
        controller.beginSession(
            script: script,
            pageIndex: 0,
            scriptID: scriptID,
            scriptTitle: "Session Test",
            targetWPM: 150,
            awaitingOBSStart: true
        )
        XCTAssertTrue(controller.isAwaitingOBSStart)
        XCTAssertNil(controller.timerAnchorDate)
        XCTAssertNil(controller.finalizeAndPersist(at: 10.0, store: store))
        XCTAssertTrue(store.entries.isEmpty)

        // 2. failOBSArming clears awaiting state and sets timerAnchorDate
        controller.failOBSArming(message: "OBS timed out")
        XCTAssertFalse(controller.isAwaitingOBSStart)
        XCTAssertNotNil(controller.timerAnchorDate)
        XCTAssertEqual(controller.obsSyncStatusMessage, "OBS timed out")

        // 3. Single manual marker take persists
        controller.addManualMarker(label: "Good intro", at: 12.0)
        let firstSave = controller.finalizeAndPersist(at: 14.0, store: store, isCompletionFreeze: true)
        XCTAssertNotNil(firstSave)
        XCTAssertTrue(controller.didPersistLastTake)
        XCTAssertEqual(store.entries.count, 1)

        // 4. Subsequent finalizeAndPersist without mutations returns frozen snapshot (no duration bloat)
        let secondSave = controller.finalizeAndPersist(at: 20.0, store: store, isCompletionFreeze: false)
        XCTAssertEqual(secondSave?.record.id, firstSave?.record.id)
        XCTAssertEqual(secondSave?.summary.durationSeconds, firstSave?.summary.durationSeconds)
        XCTAssertEqual(store.entries.count, 1)

        // 5. Post-completion progress & implicit backward rewind clears completedAt so duration reflects resumed read
        controller.recordProgress(characterOffset: 20, at: 20.5, isRetake: false, overlayContent: nil)
        controller.recordProgress(characterOffset: 5, at: 21.0, isRetake: false, overlayContent: nil)
        let resumedSave = controller.finalizeAndPersist(at: 25.0, store: store)
        XCTAssertNotNil(resumedSave)
        XCTAssertGreaterThan(resumedSave?.summary.durationSeconds ?? 0, firstSave?.summary.durationSeconds ?? 0)

        // 6. Live script update (Director Mode) preserves session and clamps cursor cleanly
        controller.updateLiveScript(PromptScript("Short script"))
        controller.recordProgress(characterOffset: 5, at: 26.0, isRetake: false, overlayContent: nil)
        let updatedSave = controller.finalizeAndPersist(at: 27.0, store: store)
        XCTAssertNotNil(updatedSave)
        XCTAssertEqual(store.entries.count, 1)

        // 7. Invalid/empty dante:// URL returns false without mutating launchedExternally
        let isolatedService = TextreamService(takeHistoryStore: store)
        XCTAssertFalse(isolatedService.handleURL(URL(string: "dante://noop")!))
        XCTAssertFalse(isolatedService.handleURL(URL(string: "dante://read?text=%20%20")!))
        XCTAssertFalse(isolatedService.launchedExternally)
    }

    @MainActor
    func testTakeHistoryPersistenceAndStoreLifecycle() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteTakeHistoryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = TakeHistoryPersistence(baseDirectoryURL: tempDir)
        let store = TakeHistoryStore(persistence: persistence)
        let scriptA = UUID()
        let scriptB = UUID()

        let sameDate = Date(timeIntervalSince1970: 1_700_000_123.456)
        let id1 = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let id2 = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

        let record1 = TakeTranscriptRecord(
            id: id1,
            scriptTitle: "Script A",
            createdAt: sameDate,
            durationSeconds: 20,
            targetWPM: 150,
            wordTimings: [WordTimingSample(wordIndex: 0, text: "Hi", startSeconds: 0.1, endSeconds: 0.5, passIndex: 0)],
            markers: [TakeMarker(kind: .goodTakeStart, timestampSeconds: 0, label: "OBS Start", wordIndex: 0)],
            scriptID: scriptA,
            obsAnchored: true
        )
        let record2 = TakeTranscriptRecord(
            id: id2,
            scriptTitle: "Script A",
            createdAt: sameDate,
            durationSeconds: 25,
            targetWPM: 150,
            wordTimings: [],
            markers: [TakeMarker(kind: .manual, timestampSeconds: 1.0, label: "Cue", wordIndex: 0)],
            scriptID: scriptA,
            obsAnchored: false
        )
        let summary = TakeSummary(
            durationSeconds: 20,
            averageWPM: 150,
            targetWPM: 150,
            spokenWordsCompleted: 50,
            totalSpokenWords: 50,
            completionRatio: 1.0,
            retakeCount: 0,
            longestPauseSeconds: 0.5
        )

        XCTAssertNotNil(store.saveTake(record: record1, summary: summary, scriptID: scriptA, obsAnchored: true))
        XCTAssertNotNil(store.saveTake(record: record2, summary: summary, scriptID: scriptA, obsAnchored: false))

        // Deterministic Take #1 / Take #2 ordering even with identical createdAt
        XCTAssertEqual(store.takeCount(forScriptID: scriptA), 2)
        XCTAssertEqual(store.takeNumber(for: id1), 1)
        XCTAssertEqual(store.takeNumber(for: id2), 2)
        XCTAssertEqual(store.latestExportableEntry?.id, id2)
        XCTAssertEqual(store.latestExportableEntry?.hasCaptions, false)

        // Attach OBS filename synchronously to index + sidecar, then verify upsert preserves it
        store.attachOBSOutputFilename("clip_001.mkv", to: id1)
        store.flushBackgroundIO()
        XCTAssertEqual(store.entries.first(where: { $0.id == id1 })?.obsOutputFilename, "clip_001.mkv")
        XCTAssertEqual(store.loadRecord(for: id1)?.obsOutputFilename, "clip_001.mkv")

        // Upsert with nil filename must preserve existing obsOutputFilename and createdAt
        let updatedRecord1 = TakeTranscriptRecord(
            id: id1,
            scriptTitle: "Script A Renamed",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            durationSeconds: 22,
            targetWPM: 150,
            wordTimings: record1.wordTimings,
            markers: record1.markers,
            scriptID: scriptA,
            obsAnchored: true
        )
        _ = store.saveTake(record: updatedRecord1, summary: summary, scriptID: scriptA, obsAnchored: true)
        let upserted = store.entries.first(where: { $0.id == id1 })
        XCTAssertEqual(upserted?.obsOutputFilename, "clip_001.mkv")
        XCTAssertEqual(upserted?.createdAt.timeIntervalSince1970 ?? 0, sameDate.timeIntervalSince1970, accuracy: 0.002)

        // Restart reload preserves takes and fractional ISO-8601 timestamps
        let reloadedStore = TakeHistoryStore(persistence: TakeHistoryPersistence(baseDirectoryURL: tempDir))
        XCTAssertEqual(reloadedStore.entries.count, 2)
        XCTAssertEqual(reloadedStore.takeCount(forScriptID: scriptA), 2)
        XCTAssertEqual(reloadedStore.takeCount(forScriptID: scriptB), 0)

        // Missing sidecar detection
        persistence.deleteSidecar(for: id2)
        reloadedStore.refreshSidecarAvailability()
        XCTAssertTrue(reloadedStore.missingSidecarIDs.contains(id2))
        XCTAssertEqual(reloadedStore.latestExportableEntry?.id, id1)

        // Delete takes scoped strictly to scriptA
        let orphanRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "External File",
            createdAt: Date(),
            durationSeconds: 10,
            targetWPM: 150,
            wordTimings: record1.wordTimings,
            markers: [],
            scriptID: nil
        )
        _ = reloadedStore.saveTake(record: orphanRecord, summary: summary, scriptID: nil, obsAnchored: false)
        reloadedStore.deleteTakes(forScriptID: scriptA)
        XCTAssertEqual(reloadedStore.takeCount(forScriptID: scriptA), 0)
        XCTAssertEqual(reloadedStore.entries.count, 1)
        XCTAssertEqual(reloadedStore.entries.first?.id, orphanRecord.id)

        // Retention cap prunes oldest entry and deletes its sidecar
        let prunedDir = tempDir.appendingPathComponent("pruned", isDirectory: true)
        let prunedPersistence = TakeHistoryPersistence(baseDirectoryURL: prunedDir)
        let prunedStore = TakeHistoryStore(persistence: prunedPersistence, pruneOrphansOnLaunch: false)
        let oldestID = UUID()
        let newestID = UUID()
        let oldestRec = TakeTranscriptRecord(
            id: oldestID, scriptTitle: "Old", createdAt: Date(timeIntervalSince1970: 1_700_000_001),
            durationSeconds: 10, targetWPM: 150, wordTimings: record1.wordTimings, markers: []
        )
        let newestRec = TakeTranscriptRecord(
            id: newestID, scriptTitle: "New", createdAt: Date(timeIntervalSince1970: 1_700_000_050),
            durationSeconds: 10, targetWPM: 150, wordTimings: record1.wordTimings, markers: []
        )
        _ = prunedStore.saveTake(record: oldestRec, summary: summary, scriptID: nil, obsAnchored: false, maxRetainedTakes: 1)
        XCTAssertTrue(prunedPersistence.hasSidecar(for: oldestID))
        _ = prunedStore.saveTake(record: newestRec, summary: summary, scriptID: nil, obsAnchored: false, maxRetainedTakes: 1)
        XCTAssertEqual(prunedStore.entries.map(\.id), [newestID])
        XCTAssertFalse(prunedPersistence.hasSidecar(for: oldestID))
        XCTAssertTrue(prunedPersistence.hasSidecar(for: newestID))

        // Orphan pruning removes stale mac-take UUID sidecars while preserving iOS PHAsset hashed sidecars
        let orphanUUID = UUID()
        let orphanFile = prunedPersistence.sidecarPersistence.directoryURL
            .appendingPathComponent("\(PersistedTakeEntry.canonicalSidecarKey(for: orphanUUID)).json")
        let iosAssetFile = prunedPersistence.sidecarPersistence.directoryURL.appendingPathComponent("a1b2c3d4e5f6a1b2c3d4e5f6.json")
        try Data("{}".utf8).write(to: orphanFile)
        try Data("{}".utf8).write(to: iosAssetFile)
        let oldDate = Date(timeIntervalSinceNow: -3600)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: orphanFile.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: iosAssetFile.path)
        TakeHistoryPersistence.pruneOrphanSidecars(
            in: prunedPersistence.sidecarPersistence.directoryURL,
            knownIDs: [newestID],
            olderThan: 60
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: iosAssetFile.path))

        // Lossy per-entry decode skips corrupt entry WITHOUT discarding subsequent valid entry
        let lossyDir = tempDir.appendingPathComponent("lossy", isDirectory: true)
        let lossyHistoryDir = lossyDir.appendingPathComponent("TakeHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: lossyHistoryDir, withIntermediateDirectories: true)
        let validID = UUID()
        let lossyJSON = """
        {
          "version": 1,
          "entries": [
            { "id": "not-a-uuid", "scriptTitle": "Broken" },
            {
              "id": "\(validID.uuidString)",
              "scriptTitle": "Surviving Take",
              "createdAt": "2026-11-30T12:00:00.000Z",
              "summary": {
                "durationSeconds": 12.0,
                "averageWPM": 150,
                "targetWPM": 150,
                "spokenWordsCompleted": 30,
                "totalSpokenWords": 30,
                "completionRatio": 1.0,
                "retakeCount": 0,
                "longestPauseSeconds": 0.4
              },
              "wordTimingCount": 30,
              "markerCount": 1,
              "obsAnchored": true
            }
          ]
        }
        """
        try Data(lossyJSON.utf8).write(to: lossyHistoryDir.appendingPathComponent("index.json"))
        let lossyStore = TakeHistoryStore(persistence: TakeHistoryPersistence(baseDirectoryURL: lossyDir), pruneOrphansOnLaunch: false)
        XCTAssertEqual(lossyStore.entries.count, 1)
        XCTAssertEqual(lossyStore.entries.first?.id, validID)

        // Future schema version guard detects version BEFORE decoding entries (even if schema changed)
        let futureDir = tempDir.appendingPathComponent("future", isDirectory: true)
        let futureHistoryDir = futureDir.appendingPathComponent("TakeHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: futureHistoryDir, withIntermediateDirectories: true)
        let futureIndex = """
        { "version": 99, "entries": { "v99Schema": true } }
        """
        try Data(futureIndex.utf8).write(to: futureHistoryDir.appendingPathComponent("index.json"))
        let futureStore = TakeHistoryStore(persistence: TakeHistoryPersistence(baseDirectoryURL: futureDir), pruneOrphansOnLaunch: false)
        if case .unsupportedVersion(let v) = futureStore.loadResult {
            XCTAssertEqual(v, 99)
        } else {
            XCTFail("Expected unsupportedVersion load result, got \(futureStore.loadResult)")
        }
        XCTAssertTrue(futureStore.isReadOnlyFutureVersion)
        XCTAssertNil(futureStore.saveTake(record: orphanRecord, summary: summary, scriptID: nil, obsAnchored: false))

        // Corrupt index is backed up cleanly
        let corruptDir = tempDir.appendingPathComponent("corrupt", isDirectory: true)
        let corruptHistoryDir = corruptDir.appendingPathComponent("TakeHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptHistoryDir, withIntermediateDirectories: true)
        try Data("{not valid json".utf8).write(to: corruptHistoryDir.appendingPathComponent("index.json"))
        let corruptStore = TakeHistoryStore(persistence: TakeHistoryPersistence(baseDirectoryURL: corruptDir), pruneOrphansOnLaunch: false)
        XCTAssertEqual(corruptStore.loadResult, .corrupted)
        let filesInCorrupt = try FileManager.default.contentsOfDirectory(atPath: corruptHistoryDir.path)
        XCTAssertTrue(filesInCorrupt.contains(where: { $0.hasPrefix("index.corrupt-") }))
    }

    func testMultiPageChapterMarkersInlineHeadingsAndPremiereCSVSanitization() {
        let page1 = PromptScript("# Hook\nWelcome back creators.\n# Deep Dive\nLet us explore chapters.")
        let page2 = PromptScript("Final call to action today.")

        var recorder = TakeTimelineRecorder(script: page1)
        recorder.markStart(at: 100.0, chapterTitle: "Opening")
        let p1Spoken = page1.words.filter { !$0.isAnnotation }
        recorder.recordProgress(characterOffset: p1Spoken[2].characterRange.upperBound, at: 102.0)
        // Cross inline "# Deep Dive" heading into spoken word "Let"
        recorder.recordProgress(characterOffset: p1Spoken[6].characterRange.upperBound, at: 105.0)
        // Switch to page 2 with explicit chapter title
        recorder.switchPage(to: page2, pageIndex: 1, chapterTitle: "=SUM(A1) Outro", at: 108.0)
        let p2Spoken = page2.words.filter { !$0.isAnnotation }
        recorder.recordProgress(characterOffset: p2Spoken.last!.characterRange.upperBound, at: 111.0)

        let record = recorder.makeRecord(at: 112.0, scriptTitle: "Multi-Page Take", targetWPM: 150)
        let chapterLabels = record.markers.filter { $0.kind == .chapter }.map(\.label)
        XCTAssertTrue(chapterLabels.contains("Opening"))
        XCTAssertTrue(chapterLabels.contains("Deep Dive"))
        XCTAssertTrue(chapterLabels.contains("=SUM(A1) Outro"))
        XCTAssertFalse(record.markers.contains { $0.kind == .retake })

        // FCPXML includes posterOffset="0s" on chapter-markers
        let fcpxml = NLEMarkerExporter.exportFCPXML(from: record, frameRate: 30)
        XCTAssertTrue(fcpxml.contains("posterOffset=\"0s\""))

        // Premiere CSV neutralizes spreadsheet formula injection on leading '='
        let csv = NLEMarkerExporter.exportPremiereCSV(from: record, frameRate: 30)
        XCTAssertTrue(csv.contains("'=SUM(A1) Outro"))
        XCTAssertFalse(csv.contains("\n=SUM(A1)"))

        // Estimated record from DanteScript generates chapter markers from pageTitles + inline headings
        let script = DanteScript(
            title: "Estimated Script",
            pages: ["Welcome to chapter one.", "Closing remarks here."],
            targetWPM: 150,
            pageTitles: ["Intro", "Outro"]
        )
        let estimated = TakeTranscriptRecord.estimatedRecord(from: script)
        XCTAssertEqual(estimated.markers.filter { $0.kind == .chapter }.map(\.label), ["Intro", "Outro"])
    }

    func testInitialPageIndexRevisitAndCSVFormulaSanitization() {
        let page0 = PromptScript("Intro page zero.")
        let page1 = PromptScript("Second page start.")
        var recorder = TakeTimelineRecorder(script: page1, initialPageIndex: 1)
        recorder.markStart(at: 200.0, chapterTitle: "+cmd|' /C calc'!A0")
        recorder.recordProgress(characterOffset: page1.characterCount, at: 202.0)

        // Navigate back to page 0 then revisit page 1: page 1 must reuse its word base (0) with higher passIndex
        recorder.switchPage(to: page0, pageIndex: 0, chapterTitle: "-2+3", at: 203.0)
        recorder.recordProgress(characterOffset: page0.characterCount, at: 205.0)
        recorder.switchPage(to: page1, pageIndex: 1, chapterTitle: "-3.5", at: 206.0)
        recorder.recordProgress(characterOffset: page1.characterCount, at: 208.0)

        let record = recorder.makeRecord(at: 209.0, scriptTitle: "Page1 Start", targetWPM: 150)
        let cleanWords = record.resolvedWordTimings(cleanPassOnly: true)
        XCTAssertEqual(cleanWords.count, 6) // 3 words on page1 + 3 words on page0, deduplicated cleanly

        let csv = NLEMarkerExporter.exportPremiereCSV(from: record, frameRate: 30)
        XCTAssertTrue(csv.contains("'+cmd|' /C calc'!A0"))
        XCTAssertTrue(csv.contains("'-2+3"))
        // Plain signed numeric literal "-3.5" remains unprefixed
        XCTAssertTrue(csv.contains("\n-3.5,"))
    }

    @MainActor
    func testInitialChapterLifecycleAcrossOBSArmingPreRollAndRebase() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteChapterLifecycleTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = TakeHistoryStore(persistence: TakeHistoryPersistence(baseDirectoryURL: tempDir))

        let script = PromptScript("Hello world creators today.")
        let firstWordEnd = script.words.first!.characterRange.upperBound
        var fakeClock: TimeInterval = 10.0
        let controller = TakeSessionController(script: script, targetWPM: 150, clock: { fakeClock })

        // 1. awaitingOBSStart -> anchorToOBSStart preserves Page 1 chapterTitle at 0s without tripping hasMeaningfulContent on 0-word abort
        controller.beginSession(
            script: script,
            pageIndex: 0,
            chapterTitle: "Opening Hook",
            scriptID: nil,
            scriptTitle: "Chapter Test",
            targetWPM: 150,
            awaitingOBSStart: true
        )
        XCTAssertFalse(controller.hasMeaningfulContent)
        controller.anchorToOBSStart(at: 100.0)
        XCTAssertFalse(controller.hasMeaningfulContent)
        XCTAssertNil(controller.finalizeAndPersist(at: 102.0, store: store))
        let obsAnchoredRecord = controller.currentRecord(at: 102.0)
        let obsChapter = obsAnchoredRecord.markers.first { $0.kind == .chapter }
        XCTAssertEqual(obsChapter?.label, "Opening Hook")
        XCTAssertEqual(obsChapter?.timestampSeconds, 0)

        controller.recordProgress(characterOffset: firstWordEnd, at: 103.0)
        XCTAssertTrue(controller.hasMeaningfulContent)
        let obsFinalRecord = controller.currentRecord(at: 104.0)
        XCTAssertEqual(obsFinalRecord.markers.filter { $0.kind == .chapter }.map(\.label), ["Opening Hook"])

        // 2. awaitingOBSStart -> failOBSArming preserves Page 1 chapterTitle on first spoken word
        fakeClock = 200.0
        controller.beginSession(
            script: script,
            pageIndex: 0,
            chapterTitle: "Fallback Intro",
            scriptID: nil,
            scriptTitle: "Fallback Test",
            targetWPM: 150,
            awaitingOBSStart: true
        )
        controller.failOBSArming(message: "OBS timed out")
        XCTAssertFalse(controller.hasMeaningfulContent)
        controller.recordProgress(characterOffset: firstWordEnd, at: 205.0)
        let fallbackRecord = controller.currentRecord(at: 207.0)
        XCTAssertEqual(fallbackRecord.markers.filter { $0.kind == .chapter }.map(\.label), ["Fallback Intro"])
        XCTAssertEqual(fallbackRecord.markers.first { $0.kind == .chapter }?.timestampSeconds, 0)

        // 3. awaitingPreRoll -> mid-pre-roll OBS anchor -> markLiveStart preserves Page 1 chapterTitle & OBS anchor
        fakeClock = 300.0
        controller.beginSession(
            script: script,
            pageIndex: 0,
            chapterTitle: "Pre-Roll Hook",
            scriptID: nil,
            scriptTitle: "Pre-Roll Test",
            targetWPM: 150,
            awaitingPreRoll: true
        )
        controller.anchorToOBSStart(at: 301.5)
        controller.markLiveStart()
        XCTAssertTrue(controller.isOBSAnchored)
        XCTAssertFalse(controller.hasMeaningfulContent)
        let preRollRecord = controller.currentRecord(at: 303.0)
        XCTAssertEqual(preRollRecord.markers.first { $0.kind == .chapter }?.label, "Pre-Roll Hook")
        XCTAssertEqual(preRollRecord.markers.first { $0.kind == .chapter }?.timestampSeconds, 0)

        // 4. Local titled launch keeps timelineRecorder and pacingEngine start-aligned on first spoken word
        fakeClock = 400.0
        controller.beginSession(
            script: script,
            pageIndex: 0,
            chapterTitle: "Local Opening",
            scriptID: nil,
            scriptTitle: "Local Test",
            targetWPM: 150
        )
        XCTAssertFalse(controller.hasMeaningfulContent)
        controller.recordProgress(characterOffset: firstWordEnd, at: 410.0)
        let localSummary = controller.currentSummary(at: 415.0)
        let localRecord = controller.currentRecord(at: 415.0)
        XCTAssertEqual(localSummary.durationSeconds, 5.0, accuracy: 0.01)
        XCTAssertEqual(localRecord.durationSeconds, 5.0, accuracy: 0.01)
        XCTAssertEqual(localRecord.markers.first { $0.kind == .chapter }?.label, "Local Opening")
        XCTAssertEqual(localRecord.markers.first { $0.kind == .chapter }?.timestampSeconds, 0)

        // 5. Forward & backward anchorStart rebases pin initial chapter at 0s without tripping hasMeaningfulContent
        var recorder = TakeTimelineRecorder(script: script, initialPageIndex: 0, initialChapterTitle: "Pinned Intro")
        recorder.anchorStart(at: 500.0, label: "OBS Record Start", isOBSAnchored: true)
        XCTAssertFalse(recorder.hasMeaningfulContent)
        // Backward rebase (shift > 0)
        recorder.anchorStart(at: 498.0, label: "OBS Record Start", isOBSAnchored: true)
        XCTAssertFalse(recorder.hasMeaningfulContent)
        let afterBackward = recorder.makeRecord(at: 502.0, scriptTitle: "Rebase", targetWPM: 150)
        let backwardChapter = afterBackward.markers.first { $0.kind == .chapter }
        XCTAssertEqual(backwardChapter?.label, "Pinned Intro")
        XCTAssertEqual(backwardChapter?.timestampSeconds, 0)
        // Forward rebase (shift < 0) must NOT drop initial chapter
        recorder.anchorStart(at: 501.0, label: "OBS Record Start", isOBSAnchored: true)
        XCTAssertFalse(recorder.hasMeaningfulContent)
        let afterForward = recorder.makeRecord(at: 503.0, scriptTitle: "Rebase", targetWPM: 150)
        let forwardChapter = afterForward.markers.first { $0.kind == .chapter }
        XCTAssertEqual(forwardChapter?.label, "Pinned Intro")
        XCTAssertEqual(forwardChapter?.timestampSeconds, 0)

        // 6. Inline `# Heading` at offset 0 does NOT trip hasMeaningfulContent on 0-word OBS-anchored progress
        let headedScript = PromptScript("# Cold Open\nWelcome back everyone.")
        var headedRecorder = TakeTimelineRecorder(script: headedScript)
        headedRecorder.anchorStart(at: 600.0, label: "OBS Record Start", isOBSAnchored: true)
        headedRecorder.recordProgress(characterOffset: 0, at: 601.0)
        XCTAssertFalse(headedRecorder.hasMeaningfulContent)
        let spokenWordEnd = headedScript.words.first(where: { !$0.isAnnotation })!.characterRange.upperBound
        headedRecorder.recordProgress(characterOffset: spokenWordEnd, at: 602.0)
        XCTAssertTrue(headedRecorder.hasMeaningfulContent)
        let headedRecord = headedRecorder.makeRecord(at: 603.0, scriptTitle: "Headed", targetWPM: 150)
        XCTAssertEqual(headedRecord.markers.filter { $0.kind == .chapter }.map(\.label), ["Cold Open"])

        // 7. Switching page before speaking treats destination page as start (0-word abort stays non-meaningful,
        //    multi-hop pre-speech flips never shadow frame 0 in EDL/FCPXML, and forward OBS rebase keeps P3 pinned at 0s)
        let page2 = PromptScript("Second page content.")
        let page3 = PromptScript("Third page closing lines.")
        var switchBeforeSpeak = TakeTimelineRecorder(script: script, initialPageIndex: 0, initialChapterTitle: "Stale Page 1")
        switchBeforeSpeak.switchToPage(index: 1, script: page2, chapterTitle: "Skipped Page 2", at: 700.0)
        XCTAssertFalse(switchBeforeSpeak.hasMeaningfulContent)
        switchBeforeSpeak.switchToPage(index: 2, script: page3, chapterTitle: "Actual Page 3", at: 701.0)
        XCTAssertFalse(switchBeforeSpeak.hasMeaningfulContent)
        switchBeforeSpeak.recordProgress(characterOffset: page3.characterCount, at: 702.0)
        // Forward OBS rebase after speaking on P3 must keep "Actual Page 3" pinned at 0s
        switchBeforeSpeak.anchorStart(at: 702.5, label: "OBS Record Start", isOBSAnchored: true)
        let switchedRecord = switchBeforeSpeak.makeRecord(at: 704.0, scriptTitle: "Switched", targetWPM: 150)
        XCTAssertEqual(switchedRecord.markers.filter { $0.kind == .chapter }.map(\.label), ["Actual Page 3"])
        XCTAssertEqual(switchedRecord.markers.first { $0.kind == .chapter }?.timestampSeconds, 0)
        let switchedEDL = NLEMarkerExporter.exportDaVinciEDL(from: switchedRecord, frameRate: 30)
        XCTAssertTrue(switchedEDL.contains("|C:ResolveColorBlue |M:Actual Page 3 |D:1"))
        XCTAssertFalse(switchedEDL.contains("Skipped Page 2"))

        // 8. Forward rebase dropping a pre-OBS inline `# Heading` allows re-emitting it on re-read
        var rebaseHeadingRecorder = TakeTimelineRecorder(script: headedScript)
        rebaseHeadingRecorder.markStart(at: 800.0)
        rebaseHeadingRecorder.recordProgress(characterOffset: spokenWordEnd, at: 801.0)
        XCTAssertEqual(rebaseHeadingRecorder.makeRecord(at: 801.5, scriptTitle: "H", targetWPM: 150).markers.filter { $0.kind == .chapter }.count, 1)
        // Forward rebase to 805.0 drops the 801.0 heading marker and clears its emitted offset
        rebaseHeadingRecorder.anchorStart(at: 805.0, label: "OBS Record Start", isOBSAnchored: true)
        rebaseHeadingRecorder.recordProgress(characterOffset: 0, at: 805.5, isRetake: true)
        rebaseHeadingRecorder.recordProgress(characterOffset: spokenWordEnd, at: 806.0)
        let reemittedRecord = rebaseHeadingRecorder.makeRecord(at: 807.0, scriptTitle: "H", targetWPM: 150)
        XCTAssertEqual(reemittedRecord.markers.filter { $0.kind == .chapter }.map(\.label), ["Cold Open"])
    }

    @MainActor
    func testEDLQuantizedFramePriorityAndExternalPageTitleIsolation() {
        // 1. EDL & FCPXML quantized-frame collision: .chapter at 0.004s beats .goodTakeStart at 0.000s on frame 0 @ 30fps
        let collidingRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "EDL Collision",
            createdAt: Date(),
            durationSeconds: 10,
            targetWPM: 150,
            wordTimings: [],
            markers: [
                TakeMarker(kind: .goodTakeStart, timestampSeconds: 0.0, label: "OBS Record Start", wordIndex: 0),
                TakeMarker(kind: .chapter, timestampSeconds: 0.004, label: "Act One", wordIndex: 0)
            ]
        )
        let edl = NLEMarkerExporter.exportDaVinciEDL(from: collidingRecord, frameRate: 30)
        XCTAssertTrue(edl.contains("|C:ResolveColorBlue |M:Act One |D:1"))
        XCTAssertFalse(edl.contains("OBS Record Start"))

        let fcpxml = NLEMarkerExporter.exportFCPXML(from: collidingRecord, frameRate: 30)
        XCTAssertTrue(fcpxml.contains("<chapter-marker start=\"0/30s\" duration=\"1/30s\" value=\"Act One\" posterOffset=\"0s\" note=\"Chapter\"/>"))
        XCTAssertFalse(fcpxml.contains("<chapter-marker start=\"0/30s\" duration=\"1/30s\" value=\"OBS Record Start\""))

        let nbspFormulaRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "CSV Whitespace",
            createdAt: Date(),
            durationSeconds: 5,
            targetWPM: 150,
            wordTimings: [],
            markers: [
                TakeMarker(kind: .manual, timestampSeconds: 1.0, label: "\u{00A0}=SUM(A1)", wordIndex: 0)
            ]
        )
        let nbspCSV = NLEMarkerExporter.exportPremiereCSV(from: nbspFormulaRecord, frameRate: 30)
        XCTAssertTrue(nbspCSV.contains("'\u{00A0}=SUM(A1),"))

        // 2. External/ad-hoc launch clears overlayContent.pageTitles via updatePageInfo()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteServicePageTitleTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = TakeHistoryStore(persistence: TakeHistoryPersistence(baseDirectoryURL: tempDir))
        let service = TextreamService(takeHistoryStore: store)
        service.pages = ["Page one words", "Page two words"]
        service.pageTitles = ["Intro", "Outro"]
        service.launchedExternally = false
        service.updatePageInfo()
        XCTAssertEqual(service.overlayController.overlayContent.pageTitles, ["Intro", "Outro"])
        XCTAssertEqual(service.overlayController.overlayContent.currentPageTitle, "Intro")

        service.launchedExternally = true
        service.updatePageInfo()
        XCTAssertTrue(service.overlayController.overlayContent.pageTitles.isEmpty)
        XCTAssertNil(service.overlayController.overlayContent.currentPageTitle)
        XCTAssertEqual(service.overlayController.overlayContent.pageCount, 1)
    }

    // MARK: - Issue #59: Exact-Spelling Word-Aligned Transcript JSON & Premiere Pro Static Transcript

    private static func isLowercaseRFC4122UUIDv4(_ value: String) -> Bool {
        let chars = Array(value)
        guard chars.count == 36 else { return false }
        let dashIndices: Set<Int> = [8, 13, 18, 23]
        for (idx, ch) in chars.enumerated() {
            if dashIndices.contains(idx) {
                if ch != "-" { return false }
            } else {
                let isLowerHex = (ch >= "0" && ch <= "9") || (ch >= "a" && ch <= "f")
                if !isLowerHex { return false }
            }
        }
        // Version nibble = '4', RFC 4122 variant nibble in ['8', '9', 'a', 'b']
        guard chars[14] == "4" else { return false }
        return chars[19] == "8" || chars[19] == "9" || chars[19] == "a" || chars[19] == "b"
    }

    func testTranscriptJSONCleanPassAndFullTakeCodableRoundTripAndSchema() throws {
        // Real PromptMatcher + TakeTimelineRecorder Smart Retake workflow
        let scriptText = "Welcome back creators. Today we ship DanteFX transcripts."
        let script = PromptScript(scriptText)
        let spoken = script.words.filter { !$0.isAnnotation }
        var matcher = PromptMatcher(source: script, smartRetakeEnabled: true)
        var recorder = TakeTimelineRecorder(script: script, initialChapterTitle: "Opening")
        recorder.markStart(at: 100.0)

        let firstEvent = matcher.matchWithEvent(transcript: "Welcome back creators today we")
        XCTAssertNotEqual(firstEvent, .unchanged)
        recorder.recordProgress(characterOffset: matcher.recognizedCharacterCount, at: 102.0)

        // Smart retake back to sentence 2 ("Today")
        let sentenceTwoOffset = script.sentenceStartOffsets[1]
        recorder.recordProgress(characterOffset: sentenceTwoOffset, at: 102.8, isRetake: true)
        recorder.recordProgress(characterOffset: spoken.last?.characterRange.upperBound ?? script.characterCount, at: 105.6)

        let fractionalCreatedAt = Date(timeIntervalSince1970: 1_700_000_123.456)
        let record = recorder.makeRecord(
            at: 106.2,
            scriptTitle: "Issue 59 Round Trip",
            targetWPM: 155,
            createdAt: fractionalCreatedAt,
            localeIdentifier: "en-US"
        )

        // Clean-pass round-trip equality (quantized whole-second ISO-8601 createdAt)
        let cleanBuilt = TranscriptJSONExporter.buildWordAlignedDocument(
            from: record,
            options: TranscriptExportOptions(mode: .cleanPass)
        )
        let cleanData1 = try TranscriptJSONExporter.exportWordAlignedJSONData(
            from: record,
            options: TranscriptExportOptions(mode: .cleanPass)
        )
        let cleanData2 = try TranscriptJSONExporter.exportWordAlignedJSONData(
            from: record,
            options: TranscriptExportOptions(mode: .cleanPass)
        )
        XCTAssertEqual(cleanData1, cleanData2, "JSON export must be byte-for-byte deterministic")

        let decoder = TranscriptJSONExporter.makeDecoder()
        let cleanDecoded = try decoder.decode(WordAlignedTranscriptDocument.self, from: cleanData1)
        XCTAssertEqual(cleanDecoded, cleanBuilt)
        XCTAssertEqual(cleanDecoded.createdAt.timeIntervalSince1970, 1_700_000_123.0, accuracy: 0.0001)
        XCTAssertEqual(cleanDecoded.schemaVersion, WordAlignedTranscriptDocument.currentSchemaVersion)
        XCTAssertEqual(cleanDecoded.format, WordAlignedTranscriptDocument.formatIdentifier)
        XCTAssertEqual(cleanDecoded.mode, .cleanPass)
        XCTAssertEqual(cleanDecoded.language, "en-US")
        XCTAssertEqual(
            cleanDecoded.segments.flatMap(\.words).map(\.word),
            ["Welcome", "back", "creators.", "Today", "we", "ship", "DanteFX", "transcripts."]
        )
        XCTAssertEqual(cleanDecoded.wordCount, 8)

        // Raw JSON schema check for Issue #59 contract keys: { word, start, end, confidence, passIndex } + speakers
        let rawObj = try XCTUnwrap(JSONSerialization.jsonObject(with: cleanData1) as? [String: Any])
        let rawSpeakers = try XCTUnwrap(rawObj["speakers"] as? [[String: Any]])
        XCTAssertEqual(rawSpeakers.count, 1)
        XCTAssertNotNil(rawSpeakers[0]["id"] as? String)
        XCTAssertEqual(rawSpeakers[0]["name"] as? String, "Speaker 1")

        let rawSegments = try XCTUnwrap(rawObj["segments"] as? [[String: Any]])
        XCTAssertFalse(rawSegments.isEmpty)
        let firstRawWord = try XCTUnwrap((rawSegments[0]["words"] as? [[String: Any]])?.first)
        XCTAssertEqual(firstRawWord["word"] as? String, "Welcome")
        XCTAssertNotNil(firstRawWord["start"] as? Double)
        XCTAssertNotNil(firstRawWord["end"] as? Double)
        XCTAssertNotNil(firstRawWord["startMs"] as? Int)
        XCTAssertNotNil(firstRawWord["endMs"] as? Int)
        XCTAssertNotNil(firstRawWord["confidence"] as? Double)
        XCTAssertNotNil(firstRawWord["score"] as? Double)
        XCTAssertNotNil(firstRawWord["passIndex"] as? Int)

        for seg in cleanDecoded.segments {
            XCTAssertEqual(seg.start, Double(seg.startMs) / 1000.0, accuracy: 0.000001)
            XCTAssertEqual(seg.end, Double(seg.endMs) / 1000.0, accuracy: 0.000001)
            XCTAssertEqual(seg.durationMs, max(0, seg.endMs - seg.startMs))
            for w in seg.words {
                XCTAssertEqual(w.start, Double(w.startMs) / 1000.0, accuracy: 0.000001)
                XCTAssertEqual(w.end, Double(w.endMs) / 1000.0, accuracy: 0.000001)
                XCTAssertGreaterThanOrEqual(w.endMs, w.startMs)
                XCTAssertEqual(w.confidence, w.score, accuracy: 0.000001)
            }
        }

        // Full-take mode retains discarded pass-0 words AND splits segments across pass boundaries
        let fullData = try TranscriptJSONExporter.exportWordAlignedJSONData(
            from: record,
            options: TranscriptExportOptions(mode: .fullTake)
        )
        let fullDecoded = try decoder.decode(WordAlignedTranscriptDocument.self, from: fullData)
        XCTAssertEqual(fullDecoded.mode, .fullTake)
        XCTAssertGreaterThan(fullDecoded.wordCount, cleanDecoded.wordCount)
        XCTAssertTrue(fullDecoded.segments.allSatisfy { seg in
            Set(seg.words.map(\.passIndex)).count == 1
        }, "Full-take mode must split segments cleanly on passIndex transitions")

        // Overlapping word burst invariant: segment.endMs == max(words.endMs) even if final word ends earlier
        let burstRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Overlapping Burst",
            createdAt: fractionalCreatedAt,
            durationSeconds: 3.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "First", startSeconds: 0.200, endSeconds: 1.500, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "second", startSeconds: 0.600, endSeconds: 0.900, passIndex: 0),
            ],
            markers: []
        )
        let burstDoc = TranscriptJSONExporter.buildWordAlignedDocument(from: burstRecord)
        XCTAssertEqual(burstDoc.segments.count, 1)
        XCTAssertEqual(burstDoc.segments[0].startMs, 200)
        XCTAssertEqual(burstDoc.segments[0].endMs, 1500)
        XCTAssertEqual(burstDoc.segments[0].durationMs, 1300)
    }

    func testTranscriptJSONExactSpellingPunctuationUnicodeAndPronunciationDictionary() throws {
        // 1. Exact casing, punctuation, abbreviations, CJK, Arabic RTL, ZWJ emoji, and Persian ZWNJ
        let unicodeTokens = [
            "iPhone", "16", "Pro,", "Next.js", "OAuth2", "C++", ".NET", "Dante's",
            "\"Smart", "Follow!\"", "$99/mo", "Dr.", "Müller", "visits", "東京", "世界。",
            "مرحبا", "بالعالم؟", "👩‍💻", "می\u{200C}خواهم"
        ]
        let unicodeSamples = unicodeTokens.enumerated().map { idx, tok in
            let s = Double(idx) * 0.35
            return WordTimingSample(wordIndex: idx, text: tok, startSeconds: s, endSeconds: s + 0.30, passIndex: 0)
        }
        let unicodeRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Exact Spelling & Unicode",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 10.0,
            targetWPM: 150,
            wordTimings: unicodeSamples,
            markers: [],
            localeIdentifier: "en-US"
        )
        let unicodeDoc = TranscriptJSONExporter.buildWordAlignedDocument(from: unicodeRecord)
        let exportedWords = unicodeDoc.segments.flatMap(\.words)
        XCTAssertEqual(exportedWords.map(\.word), unicodeTokens)
        // "Dr." must NOT trigger end-of-sentence so "Dr. Müller" remains in the same segment
        XCTAssertFalse(TranscriptJSONExporter.isEndOfSentence("Dr."))
        XCTAssertTrue(TranscriptJSONExporter.isEndOfSentence("世界。"))
        XCTAssertTrue(TranscriptJSONExporter.isEndOfSentence("بالعالم؟"))
        XCTAssertTrue(TranscriptJSONExporter.isEndOfSentence("Follow!\""))
        XCTAssertTrue(unicodeDoc.segments.contains { $0.text.contains("Dr. Müller") })
        // Verify ZWJ emoji and Persian ZWNJ survived sanitization intact
        XCTAssertTrue(exportedWords.contains { $0.word == "👩‍💻" })
        XCTAssertTrue(exportedWords.contains { $0.word == "می\u{200C}خواهم" })

        // 2. PronunciationDictionary canonical trie tests:
        //    single-word, multi-word, overlapping longest-match, abbreviation, project-over-personal,
        //    wrapper+possessive, punctuation-owning terms without double-punctuation, mid-brand retake,
        //    ASR alias non-rewriting, comma clause barrier, and permutation determinism.
        let scriptID = UUID()
        let entries: [PronunciationEntry] = [
            PronunciationEntry(term: "dantefx", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "DanteFX", localeIdentifier: "en-US", scope: .project(scriptID)),
            PronunciationEntry(
                term: "DaVinci Resolve",
                asrRecognitionAliases: ["da vinci"],
                localeIdentifier: "en-US",
                scope: .personal
            ),
            PronunciationEntry(term: "Apple", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "Apple Vision", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "Apple Vision Pro", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "Dr. Müller", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "NVIDIA", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: ".NET", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "Inc.", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "Yahoo!", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "Dante's", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "Alpha", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "Alpha Beta", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "Beta Gamma Delta", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "Dante Studio", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "Dante Studio's Pro", localeIdentifier: "en-US", scope: .personal),
            PronunciationEntry(term: "(G)I-DLE", localeIdentifier: "en-US", scope: .personal),
        ]
        let dictForward = PronunciationDictionary(entries: entries)
        let dictReversed = PronunciationDictionary(entries: entries.reversed())

        let dictSamples: [WordTimingSample] = [
            // Single-word project-over-personal override
            WordTimingSample(wordIndex: 0, text: "dantefx", startSeconds: 0.1, endSeconds: 0.4, passIndex: 0),
            // Clean-pass mid-brand retake ("davinci" pass 0 + "resolve" pass 1 -> "DaVinci Resolve")
            WordTimingSample(wordIndex: 1, text: "davinci", startSeconds: 0.4, endSeconds: 0.7, passIndex: 0),
            WordTimingSample(wordIndex: 2, text: "oops", startSeconds: 0.7, endSeconds: 1.0, passIndex: 0),
            WordTimingSample(wordIndex: 2, text: "resolve", startSeconds: 1.1, endSeconds: 1.4, passIndex: 1),
            // Overlapping longest match: "apple vision pro" -> "Apple Vision Pro"
            WordTimingSample(wordIndex: 3, text: "apple", startSeconds: 1.4, endSeconds: 1.6, passIndex: 1),
            WordTimingSample(wordIndex: 4, text: "vision", startSeconds: 1.6, endSeconds: 1.8, passIndex: 1),
            WordTimingSample(wordIndex: 5, text: "pro", startSeconds: 1.8, endSeconds: 2.0, passIndex: 1),
            // Abbreviation entry: "dr. müller" -> "Dr. Müller"
            WordTimingSample(wordIndex: 6, text: "dr.", startSeconds: 2.0, endSeconds: 2.2, passIndex: 1),
            WordTimingSample(wordIndex: 7, text: "müller", startSeconds: 2.2, endSeconds: 2.4, passIndex: 1),
            // Wrapper + possessive + trailing punctuation: "(nvidia's)," -> "(NVIDIA's),"
            WordTimingSample(wordIndex: 8, text: "(nvidia's),", startSeconds: 2.4, endSeconds: 2.7, passIndex: 1),
            // Punctuation-owning canonical terms: no double punctuation
            WordTimingSample(wordIndex: 9, text: ".net", startSeconds: 2.7, endSeconds: 2.9, passIndex: 1),
            WordTimingSample(wordIndex: 10, text: "inc.", startSeconds: 2.9, endSeconds: 3.1, passIndex: 1),
            WordTimingSample(wordIndex: 11, text: "yahoo!", startSeconds: 3.1, endSeconds: 3.3, passIndex: 1),
            WordTimingSample(wordIndex: 12, text: "dante's", startSeconds: 3.3, endSeconds: 3.5, passIndex: 1),
            // ASR alias ("da vinci") must NEVER falsely rewrite ordinary prose
            WordTimingSample(wordIndex: 13, text: "da", startSeconds: 3.5, endSeconds: 3.7, passIndex: 1),
            WordTimingSample(wordIndex: 14, text: "vinci", startSeconds: 3.7, endSeconds: 3.9, passIndex: 1),
            // Comma clause barrier prevents merging "davinci, resolve"
            WordTimingSample(wordIndex: 15, text: "davinci,", startSeconds: 3.9, endSeconds: 4.1, passIndex: 1),
            WordTimingSample(wordIndex: 16, text: "resolve", startSeconds: 4.1, endSeconds: 4.3, passIndex: 1),
            // Shorter non-overlapping fallback: "Beta Gamma Delta" beats "Alpha Beta", falling back to "Alpha"
            WordTimingSample(wordIndex: 17, text: "alpha", startSeconds: 4.3, endSeconds: 4.5, passIndex: 1),
            WordTimingSample(wordIndex: 18, text: "beta", startSeconds: 4.5, endSeconds: 4.7, passIndex: 1),
            WordTimingSample(wordIndex: 19, text: "gamma", startSeconds: 4.7, endSeconds: 4.9, passIndex: 1),
            WordTimingSample(wordIndex: 20, text: "delta", startSeconds: 4.9, endSeconds: 5.1, passIndex: 1),
            // Multi-peel interior branching: non-terminal "Dante Studio's Pro" branch must not drop "Dante Studio" possessive
            WordTimingSample(wordIndex: 21, text: "dante", startSeconds: 5.1, endSeconds: 5.3, passIndex: 1),
            WordTimingSample(wordIndex: 22, text: "studio's", startSeconds: 5.3, endSeconds: 5.5, passIndex: 1),
            WordTimingSample(wordIndex: 23, text: "workflow", startSeconds: 5.5, endSeconds: 5.7, passIndex: 1),
            // Uppercase possessive & leading-wrapper canonical term
            WordTimingSample(wordIndex: 24, text: "dantefx'S", startSeconds: 5.7, endSeconds: 5.9, passIndex: 1),
            WordTimingSample(wordIndex: 25, text: "(g)i-dle,", startSeconds: 5.9, endSeconds: 6.1, passIndex: 1),
        ]

        let dictRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Dictionary Canonicalization",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 7.0,
            targetWPM: 150,
            wordTimings: dictSamples,
            markers: [],
            scriptID: scriptID,
            localeIdentifier: "en-US"
        )

        let forwardData = try TranscriptJSONExporter.exportWordAlignedJSONData(
            from: dictRecord,
            options: TranscriptExportOptions(mode: .cleanPass, pronunciationDictionary: dictForward)
        )
        let reversedData = try TranscriptJSONExporter.exportWordAlignedJSONData(
            from: dictRecord,
            options: TranscriptExportOptions(mode: .cleanPass, pronunciationDictionary: dictReversed)
        )
        XCTAssertEqual(forwardData, reversedData, "Permuted dictionary order must yield identical JSON")

        let decoded = try TranscriptJSONExporter.makeDecoder().decode(WordAlignedTranscriptDocument.self, from: forwardData)
        let words = decoded.segments.flatMap(\.words).map(\.word)
        XCTAssertEqual(words, [
            "DanteFX",
            "DaVinci", "Resolve",
            "Apple", "Vision", "Pro",
            "Dr.", "Müller",
            "(NVIDIA's),",
            ".NET", "Inc.", "Yahoo!", "Dante's",
            "da", "vinci",
            "davinci,", "resolve",
            "Alpha", "Beta", "Gamma", "Delta",
            "Dante", "Studio's", "workflow",
            "DanteFX'S",
            "(G)I-DLE,"
        ])

        // Mutated/untrusted PronunciationEntry.term must still be sanitized before insertion into JSON
        var mutatedEntry = PronunciationEntry(term: "CleanTerm", localeIdentifier: "en-US", scope: .personal)
        mutatedEntry.term = "CleanTerm\u{202E}\u{0007}\u{2028}" + String(repeating: "\u{0301}", count: 25)
        let untrustedDict = PronunciationDictionary(entries: [mutatedEntry])
        let untrustedRec = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Untrusted Dictionary",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 1.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "cleanterm" + String(repeating: "\u{0301}", count: 4), startSeconds: 0.1, endSeconds: 0.5, passIndex: 0)
            ],
            markers: [],
            localeIdentifier: "en-US"
        )
        let sanitizedDictJSON = String(
            decoding: try TranscriptJSONExporter.exportWordAlignedJSONData(
                from: untrustedRec,
                options: TranscriptExportOptions(pronunciationDictionary: untrustedDict)
            ),
            as: UTF8.self
        )
        XCTAssertFalse(sanitizedDictJSON.contains("\u{202E}"))
        XCTAssertFalse(sanitizedDictJSON.contains("\u{0007}"))
        XCTAssertFalse(sanitizedDictJSON.contains("\u{2028}"))
    }

    func testPremiereProStaticTranscriptV1StrictSchemaLanguageAndSpeakerValidation() throws {
        // Includes case-insensitive speaker dedup ("Host" vs "HOST"), exact 0.9->1.4 duration (0.5),
        // standalone punctuation token ("—"), and an overlapping burst across speaker turns.
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Premiere Strict Schema",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 6.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Hello", startSeconds: 0.9, endSeconds: 1.4, passIndex: 0, speaker: "Host", confidence: 0.97),
                WordTimingSample(wordIndex: 1, text: "—", startSeconds: 1.4, endSeconds: 1.5, passIndex: 0, speaker: "Host", confidence: 1.0),
                WordTimingSample(wordIndex: 2, text: "world.", startSeconds: 1.5, endSeconds: 2.8, passIndex: 0, speaker: "Host", confidence: 0.95),
                // Overlapping speaker turn starting at 2.3s while previous word ended at 2.8s
                WordTimingSample(wordIndex: 3, text: "Welcome", startSeconds: 2.3, endSeconds: 2.9, passIndex: 0, speaker: "Guest", confidence: 0.92),
                WordTimingSample(wordIndex: 4, text: "back!", startSeconds: 3.1, endSeconds: 3.6, passIndex: 0, speaker: "HOST", confidence: 0.99),
            ],
            markers: [],
            localeIdentifier: "en-GB"
        )

        let data = try TranscriptJSONExporter.exportPremiereProJSONData(from: record)
        let jsonText = try XCTUnwrap(String(data: data, encoding: .utf8))
        // Exact decimal arithmetic: 1.4 - 0.9 == 0.5 (no IEEE-754 0.5000000000000001 artifact)
        XCTAssertFalse(jsonText.contains("0.5000000000000001"))

        // Strict additionalProperties: false validator against Adobe Premiere Pro v1.0.0 schema
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(root.keys), Set(["language", "segments", "speakers"]))
        let rootLang = try XCTUnwrap(root["language"] as? String)
        XCTAssertEqual(rootLang, "en-gb")
        XCTAssertTrue(PremiereLanguageCodeMapper.supportedCodes.contains(rootLang))

        let speakers = try XCTUnwrap(root["speakers"] as? [[String: Any]])
        XCTAssertEqual(speakers.count, 2, "\"Host\" and \"HOST\" must deduplicate to one speaker")
        var speakerIDs = Set<String>()
        for speaker in speakers {
            XCTAssertEqual(Set(speaker.keys), Set(["id", "name"]))
            let sid = try XCTUnwrap(speaker["id"] as? String)
            XCTAssertTrue(Self.isLowercaseRFC4122UUIDv4(sid), "Speaker ID must be lowercase RFC 4122 UUID v4: \(sid)")
            speakerIDs.insert(sid)
        }

        let segments = try XCTUnwrap(root["segments"] as? [[String: Any]])
        XCTAssertEqual(segments.count, 3)
        var previousSegmentEnd: Double = 0
        for (idx, seg) in segments.enumerated() {
            XCTAssertEqual(Set(seg.keys), Set(["duration", "language", "speaker", "start", "words"]))
            let segSpeaker = try XCTUnwrap(seg["speaker"] as? String)
            XCTAssertTrue(speakerIDs.contains(segSpeaker), "Segment speaker UUID must exist in speakers[]")
            let segStart = try XCTUnwrap(seg["start"] as? Double)
            let segDuration = try XCTUnwrap(seg["duration"] as? Double)
            XCTAssertGreaterThanOrEqual(segStart, 0)
            XCTAssertGreaterThanOrEqual(segDuration, 0)
            if idx > 0 {
                XCTAssertGreaterThanOrEqual(
                    segStart + 0.0005,
                    previousSegmentEnd,
                    "Premiere segments must never overlap"
                )
            }
            previousSegmentEnd = segStart + segDuration

            let words = try XCTUnwrap(seg["words"] as? [[String: Any]])
            XCTAssertFalse(words.isEmpty)
            for w in words {
                XCTAssertEqual(Set(w.keys), Set(["confidence", "duration", "eos", "start", "tags", "text", "type"]))
                let wType = try XCTUnwrap(w["type"] as? String)
                XCTAssertTrue(wType == "word" || wType == "punctuation")
            }
        }

        // Direct buildPremiereDocument in .fullTake mode also clamps overlaps unconditionally
        let fullTakePremiere = TranscriptJSONExporter.buildPremiereDocument(
            from: record,
            options: TranscriptExportOptions(mode: .fullTake)
        )
        for idx in 1..<fullTakePremiere.segments.count {
            let prev = fullTakePremiere.segments[idx - 1]
            let curr = fullTakePremiere.segments[idx]
            XCTAssertGreaterThanOrEqual(curr.start + 0.0005, prev.start + prev.duration)
        }

        // Verify exact decoded word values: duration 0.5, standalone punctuation type, and Host/HOST UUID match
        let decoded = try TranscriptJSONExporter.makeDecoder().decode(PremiereTranscriptDocument.self, from: data)
        XCTAssertEqual(decoded.segments[0].words[0].duration, 0.5, accuracy: 0.000001)
        XCTAssertEqual(decoded.segments[0].words[0].type, "word")
        XCTAssertEqual(decoded.segments[0].words[1].type, "punctuation")
        XCTAssertEqual(decoded.segments[0].speaker, decoded.segments[2].speaker)

        // All 30 Adobe LanguageCode enum values + regional/script/extension fallbacks + "??-??" unknown fallback
        XCTAssertEqual(PremiereLanguageCodeMapper.supportedCodes.count, 30)
        for code in PremiereLanguageCodeMapper.supportedCodes {
            if code == PremiereLanguageCodeMapper.unknownCode {
                XCTAssertEqual(PremiereLanguageCodeMapper.map(nil), code)
            } else {
                XCTAssertEqual(PremiereLanguageCodeMapper.map(code.uppercased()), code)
            }
        }
        XCTAssertEqual(PremiereLanguageCodeMapper.map("en-AU"), "en-us")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("en-Latn-US-x-gb"), "en-us")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("zh-Hans"), "cmn-hans")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("zh-Hant"), "cmn-hant")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("zh-CN"), "cmn-hans")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("zh-TW"), "cmn-hant")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("zh-Hans-CN"), "cmn-hans")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("zh-Hant-TW"), "cmn-hant")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("zh-HK"), "zh-hk")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("pt"), "pt-br")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("pt-AO"), "pt-br")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("pt-PT"), "pt-pt")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("pt-BR"), "pt-br")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("no-NO"), "nb-no")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("nb-NO"), "nb-no")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("tl-PH"), "fil-ph")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("fil-PH"), "fil-ph")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("tr-TR"), "tr-tr")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("pl-PL"), "pl-pl")
        XCTAssertEqual(PremiereLanguageCodeMapper.map("ar-SA"), "??-??")
        XCTAssertEqual(PremiereLanguageCodeMapper.map(""), "??-??")

        // 0-word take emits valid schema with empty segments and default speaker
        let emptyRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Empty Take",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 0,
            targetWPM: 150,
            wordTimings: [],
            markers: [],
            localeIdentifier: "fr-FR"
        )
        let emptyPremiere = TranscriptJSONExporter.buildPremiereDocument(from: emptyRecord)
        XCTAssertEqual(emptyPremiere.language, "fr-fr")
        XCTAssertTrue(emptyPremiere.segments.isEmpty)
        XCTAssertEqual(emptyPremiere.speakers.count, 1)
        XCTAssertTrue(Self.isLowercaseRFC4122UUIDv4(emptyPremiere.speakers[0].id))
    }

    func testTranscriptJSONMultiSpeakerPageRevisitsOBSRebaseAndHostileInputs() throws {
        // 1. Multi-speaker turns & deterministic UUIDs
        let multiSpeakerRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Podcast Interview",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 8.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Welcome", startSeconds: 0.2, endSeconds: 0.6, passIndex: 0, speaker: "Host", confidence: 0.96),
                WordTimingSample(wordIndex: 1, text: "everyone.", startSeconds: 0.6, endSeconds: 1.1, passIndex: 0, speaker: "Host", confidence: 0.94),
                WordTimingSample(wordIndex: 2, text: "Thanks", startSeconds: 1.3, endSeconds: 1.7, passIndex: 0, speaker: "Guest", confidence: 0.91),
                WordTimingSample(wordIndex: 3, text: "for", startSeconds: 1.7, endSeconds: 1.9, passIndex: 0, speaker: "Guest", confidence: 0.92),
                WordTimingSample(wordIndex: 4, text: "having", startSeconds: 1.9, endSeconds: 2.3, passIndex: 0, speaker: "Guest", confidence: 0.90),
                WordTimingSample(wordIndex: 5, text: "me.", startSeconds: 2.3, endSeconds: 2.7, passIndex: 0, speaker: "Guest", confidence: 0.93),
                WordTimingSample(wordIndex: 6, text: "Let's", startSeconds: 2.9, endSeconds: 3.3, passIndex: 0, speaker: "Host", confidence: 0.98),
                WordTimingSample(wordIndex: 7, text: "begin!", startSeconds: 3.3, endSeconds: 3.8, passIndex: 0, speaker: "Host", confidence: 0.97),
            ],
            markers: [],
            localeIdentifier: "en-US"
        )
        let multiDoc = TranscriptJSONExporter.buildWordAlignedDocument(from: multiSpeakerRecord)
        XCTAssertEqual(multiDoc.speakers.map(\.name), ["Host", "Guest"])
        XCTAssertEqual(multiDoc.segments.map(\.speaker), ["Host", "Guest", "Host"])
        XCTAssertEqual(multiDoc.segments[0].speakerId, multiDoc.segments[2].speakerId)
        XCTAssertNotEqual(multiDoc.segments[0].speakerId, multiDoc.segments[1].speakerId)

        // Verify metadata preservation across record transforms, estimatedRecord, and KineticCaptionPlanner
        let obsTagged = multiSpeakerRecord.withOBSOutputFilename("clip.mov").withScriptTitle("Renamed Podcast")
        XCTAssertEqual(obsTagged.localeIdentifier, "en-US")
        XCTAssertEqual(obsTagged.wordTimings.first?.speaker, "Host")
        XCTAssertEqual(obsTagged.wordTimings.first?.confidence ?? -1, 0.96, accuracy: 0.0001)

        let localizedScript = DanteScript(
            title: "Estimated Localized",
            pages: ["Bonjour studio creators."],
            targetWPM: 150,
            localeIdentifier: "fr-FR"
        )
        let estimated = TakeTranscriptRecord.estimatedRecord(from: localizedScript)
        XCTAssertEqual(estimated.scriptID, localizedScript.id)
        XCTAssertEqual(estimated.localeIdentifier, "fr-FR")

        let kineticPlan = KineticCaptionPlanner.buildPlan(
            segments: [
                KineticCaptionSegmentInput(
                    sceneTitle: "Scene 1",
                    spokenText: "Welcome everyone.",
                    timelineStartSeconds: 0.0,
                    durationSeconds: 4.0,
                    transcriptRecord: multiSpeakerRecord
                )
            ],
            scriptTitle: "Stitched",
            targetWPM: 150
        )
        XCTAssertEqual(kineticPlan.stitchedTranscriptRecord.localeIdentifier, "en-US")
        XCTAssertEqual(kineticPlan.stitchedTranscriptRecord.wordTimings.first?.speaker, "Host")
        XCTAssertEqual(kineticPlan.stitchedTranscriptRecord.wordTimings.first?.confidence ?? -1, 0.96, accuracy: 0.0001)

        // 2. Multi-page revisit (P1 -> P2 -> P1) + OBS backward/forward rebase
        let p1 = PromptScript("Alpha beta gamma.")
        let p2 = PromptScript("Delta epsilon zeta.")
        var recorder = TakeTimelineRecorder(script: p1, initialPageIndex: 0)
        recorder.markStart(at: 50.0)
        recorder.recordProgress(characterOffset: p1.characterCount, at: 52.0)
        recorder.switchToPage(index: 1, script: p2, at: 53.0)
        recorder.recordProgress(characterOffset: p2.characterCount, at: 55.0)
        recorder.switchToPage(index: 0, script: p1, at: 56.0)
        recorder.recordProgress(characterOffset: p1.characterCount, at: 58.0)
        recorder.anchorStart(at: 49.0, label: "OBS Record Start", isOBSAnchored: true)
        recorder.anchorStart(at: 51.0, label: "OBS Record Start", isOBSAnchored: true)
        let revisitRecord = recorder.makeRecord(at: 59.0, scriptTitle: "Revisit", targetWPM: 150, localeIdentifier: "de-DE")
        let cleanRevisit = TranscriptJSONExporter.buildWordAlignedDocument(from: revisitRecord, options: .init(mode: .cleanPass))
        let fullRevisit = TranscriptJSONExporter.buildWordAlignedDocument(from: revisitRecord, options: .init(mode: .fullTake))
        XCTAssertEqual(cleanRevisit.language, "de-DE")
        XCTAssertGreaterThan(fullRevisit.wordCount, cleanRevisit.wordCount)
        let cleanStarts = cleanRevisit.segments.flatMap(\.words).map(\.startMs)
        for idx in 1..<cleanStarts.count {
            XCTAssertGreaterThanOrEqual(cleanStarts[idx], cleanStarts[idx - 1])
        }

        // 3. Disk-level legacy sidecar JSON without speaker / confidence / localeIdentifier + mergeUpsert locale preservation
        let legacyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteLegacySidecar-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: legacyDir) }
        let legacyPersistence = TakeHistoryPersistence(baseDirectoryURL: legacyDir)
        let legacyID = try XCTUnwrap(UUID(uuidString: "22222222-3333-4444-5555-666666666666"))
        let legacySidecarURL = legacyPersistence.sidecarPersistence.fileURL(
            for: PersistedTakeEntry.canonicalSidecarKey(for: legacyID)
        )
        try FileManager.default.createDirectory(at: legacySidecarURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacyISOJSON = """
        {
          "id": "\(legacyID.uuidString)",
          "scriptTitle": "Legacy Sidecar",
          "createdAt": "2026-11-30T12:00:00Z",
          "durationSeconds": 4.0,
          "targetWPM": 150,
          "wordTimings": [
            { "wordIndex": 0, "text": "Legacy", "startSeconds": 0.2, "endSeconds": 0.6, "passIndex": 0 }
          ],
          "markers": []
        }
        """
        try Data(legacyISOJSON.utf8).write(to: legacySidecarURL)
        let legacyRecord = try XCTUnwrap(legacyPersistence.loadRecord(for: legacyID))
        XCTAssertNil(legacyRecord.localeIdentifier)
        XCTAssertNil(legacyRecord.wordTimings.first?.speaker)
        XCTAssertNil(legacyRecord.wordTimings.first?.confidence)
        let legacyExport = TranscriptJSONExporter.buildWordAlignedDocument(from: legacyRecord)
        XCTAssertEqual(legacyExport.wordCount, 1)
        XCTAssertEqual(legacyExport.speakers.first?.name, "Speaker 1")

        let upsertSummary = TakeSummary(
            durationSeconds: 4.0,
            averageWPM: 150,
            targetWPM: 150,
            spokenWordsCompleted: 1,
            totalSpokenWords: 1,
            completionRatio: 1.0,
            retakeCount: 0,
            longestPauseSeconds: 0.0
        )
        let stampedUpsert = TakeTranscriptRecord(
            id: legacyID,
            scriptTitle: "Upserted Take",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 4.0,
            targetWPM: 150,
            wordTimings: legacyRecord.wordTimings,
            markers: [],
            localeIdentifier: "es-ES"
        )
        let merged = TakeHistoryPersistence.mergeUpsert(
            record: stampedUpsert,
            summary: upsertSummary,
            scriptID: nil,
            obsAnchored: false,
            obsOutputFilename: nil,
            into: []
        )
        XCTAssertEqual(merged.effectiveRecord.localeIdentifier, "es-ES")
        XCTAssertTrue(legacyPersistence.saveSidecar(merged.effectiveRecord, for: legacyID))
        XCTAssertEqual(legacyPersistence.loadRecord(for: legacyID)?.localeIdentifier, "es-ES")

        // 4. Hostile inputs: NaN pass 1 must NOT clobber valid pass 0; non-finite/extreme timestamps clamp;
        //    control/RLO/line-separator/Zalgo characters sanitized; obsOutputFilename path NEVER leaks.
        let zalgo = "Z" + String(repeating: "\u{0301}", count: 30) + "algo"
        let hostileRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Evil\u{0007}\u{202E}Title\u{2028}Line\u{2029}Break",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: .infinity,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Survivor", startSeconds: 0.5, endSeconds: 1.0, passIndex: 0, speaker: "Host\u{202E}\u{0007}", confidence: 0.9),
                // Corrupt NaN pass-1 sample for wordIndex 0 must be discarded so pass-0 "Survivor" wins
                WordTimingSample(wordIndex: 0, text: "Corrupted", startSeconds: .nan, endSeconds: .infinity, passIndex: 1, speaker: "Host", confidence: .nan),
                // Inverted/negative/huge timestamps & Zalgo word
                WordTimingSample(wordIndex: 1, text: "\(zalgo)\u{0007}\u{202E}", startSeconds: -5.0, endSeconds: -10.0, passIndex: 0, speaker: "Host", confidence: 5.0),
                WordTimingSample(wordIndex: 2, text: "FarFuture", startSeconds: 1e20, endSeconds: 1e20 + 1, passIndex: 0, speaker: "Host", confidence: -2.0),
            ],
            markers: [
                TakeMarker(kind: .manual, timestampSeconds: 2.0, label: "Cue\u{0007}\u{202E}\u{2028}Safe", wordIndex: 0)
            ],
            obsOutputFilename: "/Users/victim/Desktop/../../../secret.mov",
            localeIdentifier: "en-US"
        )
        let hostileWordData = try TranscriptJSONExporter.exportWordAlignedJSONData(from: hostileRecord)
        let hostilePremiereData = try TranscriptJSONExporter.exportPremiereProJSONData(from: hostileRecord)
        let hostileWordJSON = String(decoding: hostileWordData, as: UTF8.self)
        let hostilePremiereJSON = String(decoding: hostilePremiereData, as: UTF8.self)
        for payload in [hostileWordJSON, hostilePremiereJSON] {
            XCTAssertFalse(payload.contains("\u{0007}"))
            XCTAssertFalse(payload.contains("\u{202E}"))
            XCTAssertFalse(payload.contains("\u{2028}"))
            XCTAssertFalse(payload.contains("\u{2029}"))
            XCTAssertFalse(payload.contains("secret.mov"), "Hostile obsOutputFilename must never leak into transcript JSON")
            XCTAssertFalse(payload.contains("/Users/victim"), "Local filesystem path must never leak into transcript JSON")
        }

        let hostileDoc = try TranscriptJSONExporter.makeDecoder().decode(
            WordAlignedTranscriptDocument.self,
            from: hostileWordData
        )
        let cleanHostileWords = hostileDoc.segments.flatMap(\.words)
        let survivorWord = try XCTUnwrap(cleanHostileWords.first { $0.wordIndex == 0 })
        XCTAssertEqual(survivorWord.word, "Survivor", "NaN pass 1 must not clobber valid pass 0 word")
        XCTAssertFalse(cleanHostileWords.contains { $0.word == "Corrupted" })
        // Zalgo combining marks capped (original had 30 combining marks; sanitized must have far fewer)
        let zalgoWord = try XCTUnwrap(cleanHostileWords.first { $0.wordIndex == 1 })
        XCTAssertLessThan(zalgoWord.word.unicodeScalars.count, 16)
        XCTAssertGreaterThanOrEqual(zalgoWord.startMs, 0)
        XCTAssertGreaterThanOrEqual(zalgoWord.endMs, zalgoWord.startMs)
        XCTAssertEqual(zalgoWord.confidence, 1.0, accuracy: 0.0001)
        let farWord = try XCTUnwrap(cleanHostileWords.first { $0.wordIndex == 2 })
        XCTAssertEqual(farWord.confidence, 0.0, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(farWord.endMs, Int((TranscriptJSONExporter.maxExportSeconds * 1000.0).rounded()))
    }

    @MainActor
    func testTakeExportFormatTranscriptContractLocaleIsolationAndConstrainedUI() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteTranscriptContractTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Format mode enforcement: .transcriptJSONFullTake MUST emit "full_take" even if caller passes .cleanPass options
        let sampleRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Mode Enforcement",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 6.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "First", startSeconds: 0.2, endSeconds: 0.6, passIndex: 0),
                WordTimingSample(wordIndex: 0, text: "First", startSeconds: 1.2, endSeconds: 1.6, passIndex: 1),
                WordTimingSample(wordIndex: 1, text: "line.", startSeconds: 1.6, endSeconds: 2.1, passIndex: 1),
            ],
            markers: [],
            localeIdentifier: "en-US"
        )
        let cleanForcedOpts = TranscriptExportOptions(mode: .cleanPass)
        let fullTakeRendered = TakeExportFormat.transcriptJSONFullTake.render(
            record: sampleRecord,
            transcriptOptions: cleanForcedOpts
        )
        let fullTakeData = TakeExportFormat.transcriptJSONFullTake.renderData(
            record: sampleRecord,
            transcriptOptions: cleanForcedOpts
        )
        XCTAssertEqual(fullTakeData, Data(fullTakeRendered.utf8))
        let decodedFull = try TranscriptJSONExporter.makeDecoder().decode(
            WordAlignedTranscriptDocument.self,
            from: fullTakeData
        )
        XCTAssertEqual(decodedFull.mode, .fullTake)
        XCTAssertEqual(decodedFull.wordCount, 3)

        // 2. Strict locale precedence & isolation in TextreamService.resolvedTranscriptExportOptions
        //    Order: record.localeIdentifier > matching record.scriptID locale > global speechLocale (never unrelated activeScript)
        let scriptAID = UUID()
        let scriptBID = UUID()
        let store = TakeHistoryStore(persistence: TakeHistoryPersistence(baseDirectoryURL: tempDir))
        let service = TextreamService(
            takeHistoryStore: store,
            transcriptDictionaryProvider: { PronunciationDictionary() },
            transcriptScriptLocaleProvider: { id in
                if id == scriptAID { return "ja-JP" }
                if id == scriptBID { return "es-ES" }
                return nil
            },
            transcriptGlobalLocaleProvider: { "fr-FR" }
        )
        let scriptAUnstampedTake = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Script A Take",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 2.0,
            targetWPM: 150,
            wordTimings: [WordTimingSample(wordIndex: 0, text: "東京", startSeconds: 0.1, endSeconds: 0.5, passIndex: 0)],
            markers: [],
            scriptID: scriptAID,
            localeIdentifier: nil
        )
        let optsForScriptA = service.resolvedTranscriptExportOptions(for: scriptAUnstampedTake)
        XCTAssertEqual(optsForScriptA.fallbackLocaleIdentifier, "ja-JP")
        let docForScriptA = TranscriptJSONExporter.buildWordAlignedDocument(from: scriptAUnstampedTake, options: optsForScriptA)
        XCTAssertEqual(docForScriptA.language, "ja-JP")

        let stampedTake = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Stamped Take",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 2.0,
            targetWPM: 150,
            wordTimings: [WordTimingSample(wordIndex: 0, text: "Hallo", startSeconds: 0.1, endSeconds: 0.5, passIndex: 0)],
            markers: [],
            scriptID: scriptAID,
            localeIdentifier: "de-DE"
        )
        let optsForStamped = service.resolvedTranscriptExportOptions(for: stampedTake)
        let docForStamped = TranscriptJSONExporter.buildWordAlignedDocument(from: stampedTake, options: optsForStamped)
        XCTAssertEqual(docForStamped.language, "de-DE", "Recorded localeIdentifier must beat script & global fallback")

        let externalUnstampedTake = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "External Quick Read",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 2.0,
            targetWPM: 150,
            wordTimings: [WordTimingSample(wordIndex: 0, text: "Bonjour", startSeconds: 0.1, endSeconds: 0.5, passIndex: 0)],
            markers: [],
            scriptID: nil,
            localeIdentifier: nil
        )
        let optsForExternal = service.resolvedTranscriptExportOptions(for: externalUnstampedTake)
        XCTAssertEqual(optsForExternal.fallbackLocaleIdentifier, "fr-FR")

        // 3. TakeSessionController.beginSession preserves localeIdentifier on currentRecord & finalizeAndPersist
        let sessionScript = PromptScript("안녕하세요 크리에이터 여러분.")
        let controller = TakeSessionController(script: sessionScript, targetWPM: 150)
        controller.beginSession(
            script: sessionScript,
            pageIndex: 0,
            scriptID: scriptAID,
            scriptTitle: "Korean Session",
            targetWPM: 150,
            localeIdentifier: "ko-KR"
        )
        controller.recordProgress(characterOffset: sessionScript.characterCount, at: 10.0)
        XCTAssertEqual(controller.currentRecord(at: 12.0).localeIdentifier, "ko-KR")
        let persisted = try XCTUnwrap(controller.finalizeAndPersist(at: 12.5, store: store))
        XCTAssertEqual(persisted.record.localeIdentifier, "ko-KR")
        XCTAssertEqual(store.loadRecord(for: persisted.record.id)?.localeIdentifier, "ko-KR")

        // 4. Non-tautological constrained-width NSHostingView checks (using maxWidth, not fixed width, so chip overflow fails)
        let worstCaseSummary = TakeSummary(
            durationSeconds: 9_171,
            averageWPM: 152,
            targetWPM: 150,
            spokenWordsCompleted: 12_000,
            totalSpokenWords: 12_000,
            completionRatio: 1.0,
            retakeCount: 14,
            longestPauseSeconds: 6.4
        )
        let worstCaseRoughCut = RoughCutSummary(
            originalDurationSeconds: 9_171,
            roughCutDurationSeconds: 5_319,
            retakeSecondsRemoved: 2_252,
            silenceSecondsRemoved: 1_600,
            keptClipCount: 48,
            discardedRetakeClipCount: 14
        )
        let palette = DantePalette(colorScheme: .dark)

        let compactSummaryHost = NSHostingView(
            rootView: StudioTakeSummaryView(
                summary: worstCaseSummary,
                takeRecord: sampleRecord,
                palette: palette,
                isSavedToHistory: true,
                onRequestExport: { _, _ in },
                roughCutSummary: worstCaseRoughCut,
                compact: true
            )
            .frame(maxWidth: 278)
        )
        compactSummaryHost.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(compactSummaryHost.fittingSize.width, 278)
        XCTAssertLessThanOrEqual(compactSummaryHost.fittingSize.height, 144)

        let fullSummaryHost = NSHostingView(
            rootView: StudioTakeSummaryView(
                summary: worstCaseSummary,
                takeRecord: sampleRecord,
                palette: palette,
                isSavedToHistory: true,
                onRequestExport: { _, _ in },
                roughCutSummary: worstCaseRoughCut,
                compact: false
            )
            .frame(maxWidth: 384)
        )
        fullSummaryHost.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(fullSummaryHost.fittingSize.width, 384)

        let uiSuiteName = "TakeExportTests.UI.\(UUID().uuidString)"
        let uiDefaults = UserDefaults(suiteName: uiSuiteName)
        defer { uiDefaults?.removePersistentDomain(forName: uiSuiteName) }
        let isolatedSettings = NotchSettings(defaults: uiDefaults ?? .standard, notifyServices: false)
        _ = store.saveTake(record: sampleRecord, summary: worstCaseSummary, scriptID: scriptAID, obsAnchored: true)
        let embeddedHistoryHost = NSHostingView(
            rootView: TakesHistoryView(
                store: store,
                settings: isolatedSettings,
                scriptID: scriptAID,
                scriptTitle: "Long Studio Episode Title",
                presentationStyle: .embedded,
                onRequestExport: { _, _, _, _, _ in }
            )
            .frame(maxWidth: 396)
        )
        embeddedHistoryHost.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(embeddedHistoryHost.fittingSize.width, 396)
    }

    func testSMPTE24HourWrappingEDLBoundaryStrictTimecodeParseAndLocaleForwarding() async throws {
        // 1. NDF formatSMPTE wraps hours modulo 24 cleanly (matching DF and integer FPS formatters).
        let frames24h30 = 24 * 3600 * 30
        XCTAssertEqual(
            NLEMarkerExporter.formatSMPTE(frameNumber: frames24h30, timebase: .fps30),
            "00:00:00:00"
        )
        XCTAssertEqual(
            NLEMarkerExporter.formatSMPTE(frameNumber: frames24h30 + 30 * 65 + 7, timebase: .fps30),
            "00:01:05:07"
        )
        let frames24h23976 = 24 * 3600 * 24
        XCTAssertEqual(
            NLEMarkerExporter.formatSMPTE(frameNumber: frames24h23976 + 24, timebase: .fps23_976),
            "00:00:01:00"
        )

        // 2. exportDaVinciEDL stops cleanly at maxEDLInFrame instead of emitting duplicate clamped events.
        let nearRolloverConfig = try XCTUnwrap(ExportTimecodeConfig.parse(smpte: "23:59:58:00", timebase: .fps30))
        let lateMarkersRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Midnight Rollover",
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            durationSeconds: 15.0,
            targetWPM: 150,
            wordTimings: [],
            markers: [
                TakeMarker(kind: .chapter, timestampSeconds: 0.5, label: "Before Midnight", wordIndex: 0),
                TakeMarker(kind: .manual, timestampSeconds: 1.5, label: "Still Valid", wordIndex: 1),
                TakeMarker(kind: .manual, timestampSeconds: 4.0, label: "Past Midnight 1", wordIndex: 2),
                TakeMarker(kind: .manual, timestampSeconds: 8.0, label: "Past Midnight 2", wordIndex: 3),
            ]
        )
        let edl = NLEMarkerExporter.exportDaVinciEDL(
            from: lateMarkersRecord,
            timebase: .fps30,
            startTimecodeSeconds: nearRolloverConfig.startTimecodeSeconds
        )
        XCTAssertTrue(edl.contains("|M:Before Midnight"))
        XCTAssertTrue(edl.contains("|M:Still Valid"))
        XCTAssertFalse(edl.contains("|M:Past Midnight 1"), "Markers past 24h maxEDLInFrame must not clamp and duplicate")
        XCTAssertFalse(edl.contains("|M:Past Midnight 2"))

        // 3. Strict ExportTimecodeConfig.parse: rejects empty subsequences and mixed delimiters.
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: "01::02:03", timebase: .fps30))
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: ":01:02:03:04", timebase: .fps30))
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: "01:02:03:04:", timebase: .fps30))
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: "01;02:03:04", timebase: .fps30))
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: "01:02;03:04", timebase: .fps30))
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: "01:02:03;04", timebase: .fps30))
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: "01:02:03;04", timebase: .fps23_976))
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: "01;02:03;04", timebase: .fps29_97DF))
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: "01;02;03;04", timebase: .fps29_97DF))
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: "+1:02:03:04", timebase: .fps30))
        XCTAssertNotNil(ExportTimecodeConfig.parse(smpte: "01:02:03:04", timebase: .fps30))
        XCTAssertNotNil(ExportTimecodeConfig.parse(smpte: "00:01:00;02", timebase: .fps29_97DF))

        // 4. TakeExportFormat.render forwards record.localeIdentifier for SRT and VTT.
        let rtlRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Arabic Lesson",
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            durationSeconds: 3.0,
            targetWPM: 140,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Hello", startSeconds: 0.2, endSeconds: 0.8, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "world", startSeconds: 0.8, endSeconds: 1.4, passIndex: 0),
            ],
            markers: [],
            localeIdentifier: "ar-SA"
        )
        let renderedVTT = TakeExportFormat.vtt.render(record: rtlRecord, frameRate: 30)
        XCTAssertTrue(renderedVTT.contains("Language: ar-SA"))
        XCTAssertTrue(renderedVTT.contains("\u{2068}\u{200F}"))
        let renderedSRT = TakeExportFormat.srt.render(record: rtlRecord, timecodeConfig: .cinema23_976)
        XCTAssertTrue(renderedSRT.contains("\u{2068}\u{200F}"))
        let renderedVTTConfig = TakeExportFormat.vtt.render(record: rtlRecord, timecodeConfig: .cinema23_976)
        XCTAssertTrue(renderedVTTConfig.contains("Language: ar-SA"))

        // 5. ScriptPublishingBundle.computeRevisionHash covers vttContent, description metadata,
        //    social hashtags/CTA, and assetLicenseLedger; PublishingBundleStore backs up corrupt JSON.
        let scriptID = UUID()
        let baseBundle = ScriptPublishingBundle(
            scriptID: scriptID,
            descriptionPack: ScriptDescriptionPack(
                shortSummary: "Summary A",
                fullDescription: "Full description body",
                keyTakeaways: ["Point 1"],
                hashtags: ["#dante"],
                pinnedComment: "Comment A",
                sourceReferences: [
                    SourceReferenceLink(label: "Docs", urlString: "https://usedante.app", verifiedLocal: true, rationale: "Cited")
                ]
            ),
            captionPacks: [
                LocalizedCaptionPack(
                    localeIdentifier: "en-US",
                    displayLanguage: "English",
                    cueCount: 1,
                    srtContent: "1\n00:00:00,000 --> 00:00:01,000\nHi\n",
                    vttContent: "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nHi\n"
                )
            ],
            socialCaptions: [
                SocialPostCaption(platform: .linkedIn, caption: "Ship fast", hashtags: ["#video"], callToAction: "Watch now")
            ],
            assetLicenseLedger: [
                MediaAssetLicenseEntry(assetName: "Track 1", kind: .music, licenseStatus: .licensedOwned, sourceProvider: "Epidemic")
            ]
        )
        let baseHash = baseBundle.computeRevisionHash(scriptText: "Hello", winningTitle: "Title")

        var vttChanged = baseBundle
        vttChanged.captionPacks[0].vttContent += "NOTE v2\n"
        XCTAssertNotEqual(vttChanged.computeRevisionHash(scriptText: "Hello", winningTitle: "Title"), baseHash)

        var descChanged = baseBundle
        descChanged.descriptionPack?.pinnedComment = "Comment B"
        XCTAssertNotEqual(descChanged.computeRevisionHash(scriptText: "Hello", winningTitle: "Title"), baseHash)

        var socialChanged = baseBundle
        socialChanged.socialCaptions[0].callToAction = "Subscribe today"
        XCTAssertNotEqual(socialChanged.computeRevisionHash(scriptText: "Hello", winningTitle: "Title"), baseHash)

        var ledgerChanged = baseBundle
        ledgerChanged.assetLicenseLedger[0].licenseStatus = .unknownUnverified
        XCTAssertNotEqual(ledgerChanged.computeRevisionHash(scriptText: "Hello", winningTitle: "Title"), baseHash)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteCorruptBundleTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let bundleStore = PublishingBundleStore(directoryURL: tempDir)
        let corruptURL = bundleStore.fileURL(for: scriptID)
        let corruptRaw = Data("{ broken json payload".utf8)
        try corruptRaw.write(to: corruptURL)

        let loaded = await bundleStore.load(scriptID: scriptID, forceDiskRead: true)
        XCTAssertEqual(loaded.scriptID, scriptID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptURL.path), "Corrupt file must be moved aside into a backup")
        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        let backupName = try XCTUnwrap(files.first(where: { $0.contains(".corrupt-") && $0.hasSuffix(".json") }))
        let backupData = try Data(contentsOf: tempDir.appendingPathComponent(backupName))
        XCTAssertEqual(backupData, corruptRaw)
    }
}
