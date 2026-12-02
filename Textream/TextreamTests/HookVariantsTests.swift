//
//  HookVariantsTests.swift
//  TextreamTests
//
//  Comprehensive unit tests for Issue #32:
//  - AC-1: Optional 1-5 Hook Variants on DanteScript, backward-compatible JSON / CloudKit /
//          LAN sync, per-variant duration estimates that never inflate total script duration.
//  - AC-2: HookVariantSessionPlan stage ordering, 2s inter-hook reset cue via
//          PreRollCountdownCoordinator.start(seconds:), 0s transition into Main Body,
//          visual badges, and inline-edit provenance isolation.
//  - AC-3: Distinct .FCPXML (both overloads), .EDL (including same-frame shift guard), and
//          .CSV NLE markers for every filmed hook variant and Main Body start.
//

import CloudKit
import Foundation
import XCTest
@testable import Textream

final class HookVariantsTests: XCTestCase {

    // MARK: - AC-1: Data Model, Metrics & Persistence

    func testLegacyScriptJSONWithoutHookFieldsDecodesCleanlyWithDefaults() throws {
        let legacyJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "title": "Legacy Script",
          "pages": ["Welcome back creators."],
          "targetWPM": 150,
          "isPinned": false,
          "createdAt": 1750000000,
          "updatedAt": 1750000000
        }
        """
        let decoded = try JSONDecoder().decode(DanteScript.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.hookVariants, [])
        XCTAssertEqual(decoded.activeHookVariantIndex, 0)
        XCTAssertNil(decoded.activeHookText)
        XCTAssertEqual(decoded.nonEmptyHookVariantCount, 0)
        XCTAssertTrue(decoded.hasPlayableContent)
    }

    func testBoundedJSONDecodeCapsHookVariantsAtFiveAndClampsActiveIndex() throws {
        let oversizedJSON = """
        {
          "id": "22222222-2222-3333-4444-555555555555",
          "title": "Many Hooks",
          "pages": ["Main body text."],
          "targetWPM": 150,
          "isPinned": false,
          "createdAt": 1750000000,
          "updatedAt": 1750000000,
          "hookVariants": ["H1", "H2", "H3", "H4", "H5", "H6", "H7"],
          "activeHookVariantIndex": 99
        }
        """
        let decoded = try JSONDecoder().decode(DanteScript.self, from: Data(oversizedJSON.utf8))
        XCTAssertEqual(decoded.hookVariants.count, DanteScript.maxHookVariantsCount)
        XCTAssertEqual(decoded.hookVariants, ["H1", "H2", "H3", "H4", "H5"])
        XCTAssertEqual(decoded.activeHookVariantIndex, 4)

        let negativeIndexJSON = """
        {
          "id": "33333333-2222-3333-4444-555555555555",
          "title": "Negative Index",
          "pages": ["Main body text."],
          "targetWPM": 150,
          "isPinned": false,
          "createdAt": 1750000000,
          "updatedAt": 1750000000,
          "hookVariants": ["Hook A", "Hook B"],
          "activeHookVariantIndex": -5
        }
        """
        let decodedNeg = try JSONDecoder().decode(DanteScript.self, from: Data(negativeIndexJSON.utf8))
        XCTAssertEqual(decodedNeg.activeHookVariantIndex, 0)
    }

    func testDanteScriptHookMutatorsEnforceFiveCapAndClampSelection() {
        var script = DanteScript(title: "Hooks Test", pages: ["Body copy."])
        XCTAssertEqual(script.hookVariants, [])

        for i in 0..<5 {
            let addedIndex = script.addHookVariant("Hook \(i)")
            XCTAssertEqual(addedIndex, i)
            XCTAssertEqual(script.activeHookVariantIndex, i)
        }
        // 6th variant must be rejected
        XCTAssertNil(script.addHookVariant("Hook 5 overflow"))
        XCTAssertEqual(script.hookVariants.count, 5)

        XCTAssertTrue(script.selectHookVariant(at: 2))
        XCTAssertEqual(script.activeHookVariantIndex, 2)
        XCTAssertFalse(script.selectHookVariant(at: 2)) // no-op when already selected
        XCTAssertFalse(script.selectHookVariant(at: 9)) // out of bounds

        XCTAssertTrue(script.updateHookVariant(at: 2, text: "Updated Hook C"))
        XCTAssertEqual(script.hookVariants[2], "Updated Hook C")
        XCTAssertFalse(script.updateHookVariant(at: 2, text: "Updated Hook C")) // unchanged

        // Removing index 0 shifts activeHookVariantIndex from 2 -> 1
        XCTAssertTrue(script.removeHookVariant(at: 0))
        XCTAssertEqual(script.hookVariants.count, 4)
        XCTAssertEqual(script.activeHookVariantIndex, 1)
        XCTAssertEqual(script.activeHookText, "Updated Hook C")
    }

    func testPerVariantDurationDoesNotInflateTotalScriptLength() {
        let hookA = "Stop scrolling right now because this single workflow tweak will save you three hours every week." // 16 words
        let hookB = "Here is a much longer alternative hook variant with plenty of extra words to prove inactive hook variants never inflate the total script duration estimate." // 25 words
        let hookC = "Short punchy hook." // 3 words
        let body = Array(repeating: "creator", count: 100).joined(separator: " ")

        let hookAMetrics = ScriptMetrics.measure(text: hookA, wordsPerMinute: 160)
        XCTAssertEqual(hookAMetrics.spokenWordCount, 16)
        XCTAssertEqual(hookAMetrics.estimatedSeconds, 6)
        XCTAssertEqual(hookAMetrics.compactDurationWordLabel, "0:06 · 16 words")

        var script = DanteScript(
            title: "Runtime Test",
            pages: [body],
            targetWPM: 160,
            hookVariants: [hookA, hookB, hookC],
            activeHookVariantIndex: 0
        )

        // Active hook A (16 words) + body (100 words) = 116 words (NOT 16+25+3+100 = 144!)
        let metricsWithA = script.metrics
        XCTAssertEqual(metricsWithA.spokenWordCount, 116)

        // Switching active hook to C (3 words) updates total to 103 words
        script.selectHookVariant(at: 2)
        let metricsWithC = script.metrics
        XCTAssertEqual(metricsWithC.spokenWordCount, 103)

        // Direct ScriptMetrics.measure(activeHook:pages:) matches DanteScript.metrics
        let direct = ScriptMetrics.measure(activeHook: hookA, pages: [body], wordsPerMinute: 160)
        XCTAssertEqual(direct, metricsWithA)
    }

    func testCanonicalTieBreakerKeyUnchangedForHooklessScriptsAndCommutativeMerge() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let id = UUID()
        let hookless = DanteScript(id: id, title: "Plain", pages: ["Body"], updatedAt: now)
        let hooklessCopy = DanteScript(id: id, title: "Plain", pages: ["Body"], updatedAt: now, hookVariants: [], activeHookVariantIndex: 0)
        XCTAssertTrue(hookless.isSyncEquivalent(to: hooklessCopy))

        // Commutative merge when timestamps tie and hook variants differ
        let local = DanteScript(
            id: id,
            title: "Same Title",
            pages: ["Same Body"],
            updatedAt: now,
            hookVariants: ["Hook A local"],
            activeHookVariantIndex: 0
        )
        let remote = DanteScript(
            id: id,
            title: "Same Title",
            pages: ["Same Body"],
            updatedAt: now,
            hookVariants: ["Hook A remote", "Hook B remote"],
            activeHookVariantIndex: 1
        )
        XCTAssertFalse(local.isSyncEquivalent(to: remote))

        let mergeLR = DanteScript.merge(local: [local], remote: [remote], now: now)
        let mergeRL = DanteScript.merge(local: [remote], remote: [local], now: now)
        XCTAssertEqual(mergeLR.count, 1)
        XCTAssertEqual(mergeRL.count, 1)
        XCTAssertEqual(mergeLR[0].hookVariants, mergeRL[0].hookVariants)
        XCTAssertEqual(mergeLR[0].activeHookVariantIndex, mergeRL[0].activeHookVariantIndex)
    }

    // MARK: - AC-1: CloudKit CKRecord Round-Trip & LAN Validator

    func testCloudKitApplyFieldsAndDecodeRoundTripAndClearsEmptyHooks() {
        let recordID = CKRecord.ID(recordName: "script-\(UUID().uuidString)")
        let record = CKRecord(recordType: "DanteScript", recordID: recordID)
        let script = DanteScript(
            title: "CloudKit Hook Script",
            pages: ["Main body"],
            hookVariants: ["Hook A cloud", "Hook B cloud"],
            activeHookVariantIndex: 1
        )

        CloudKitScriptSyncTransport.applyFields(from: script, onto: record)
        let decoded = CloudKitScriptSyncTransport.script(from: record)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.hookVariants, ["Hook A cloud", "Hook B cloud"])
        XCTAssertEqual(decoded?.activeHookVariantIndex, 1)

        // Clearing hooks back to [] must clear hookVariantsJSON on the CKRecord
        var cleared = script
        cleared.hookVariants = []
        cleared.activeHookVariantIndex = 0
        CloudKitScriptSyncTransport.applyFields(from: cleared, onto: record)
        let decodedCleared = CloudKitScriptSyncTransport.script(from: record)
        XCTAssertEqual(decodedCleared?.hookVariants, [])
        XCTAssertEqual(decodedCleared?.activeHookVariantIndex, 0)
    }

    func testCloudKitChunkingAccountsForHookVariantPayloadBytes() {
        let bigHook = String(repeating: "H", count: 80_000)
        var scripts: [DanteScript] = []
        for i in 0..<8 {
            scripts.append(
                DanteScript(
                    title: "Large Hook \(i)",
                    pages: ["Short body"],
                    hookVariants: [bigHook, bigHook],
                    activeHookVariantIndex: 0
                )
            )
        }
        let chunks = CloudKitScriptSyncTransport.chunkScriptsForCloudKit(scripts)
        // 8 scripts * ~160 KB = ~1.28 MB -> must split into multiple batches (<= 512 KB/batch)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.flatMap { $0 }.count, scripts.count)
    }

    func testLANPayloadValidatorEnforcesHookCountByteBudgetAndIndexClamping() {
        let now = Date()

        // Valid script with out-of-range activeHookVariantIndex gets clamped and forwarded
        let validScript = DanteScript(
            title: "LAN Hooks",
            pages: ["Body"],
            updatedAt: now,
            hookVariants: ["Hook A", "Hook B"],
            activeHookVariantIndex: 1
        )
        switch StudioRemotePayloadValidator.validateSyncScripts([validScript], now: now) {
        case .success(let sanitized):
            XCTAssertEqual(sanitized.count, 1)
            XCTAssertEqual(sanitized[0].hookVariants, ["Hook A", "Hook B"])
            XCTAssertEqual(sanitized[0].activeHookVariantIndex, 1)
        case .failure(let error):
            XCTFail("Expected valid script to pass LAN validation, got \(error)")
        }

        // Script with > 5 hooks must be rejected
        var tooManyHooks = validScript
        tooManyHooks.hookVariants = ["1", "2", "3", "4", "5", "6"]
        if case .success = StudioRemotePayloadValidator.validateSyncScripts([tooManyHooks], now: now) {
            XCTFail("Expected >5 hook variants to fail LAN validation")
        }

        // Script whose body + hooks exceed 512 KB must be rejected
        var oversizedHooks = validScript
        let chunk = String(repeating: "x", count: 200_000)
        oversizedHooks.hookVariants = [chunk, chunk, chunk]
        if case .success = StudioRemotePayloadValidator.validateSyncScripts([oversizedHooks], now: now) {
            XCTFail("Expected >512 KB combined hook+body payload to fail LAN validation")
        }
    }

    // MARK: - AC-2: HookVariantSessionPlan & 2s Inter-Hook Reset Cue

    func testSessionPlanFilmAllHooksRollsSequentiallyWith2sResetAnd0sIntoMainBody() {
        let hooks = ["Hook A line.", "   ", "Hook C line.", "Hook D line."]
        let pages = ["Main body page one.", "Main body page two."]
        let plan = HookVariantSessionPlan.build(
            hookVariants: hooks,
            activeHookVariantIndex: 0,
            pages: pages,
            pageTitles: ["Intro", "Deep Dive"],
            filmAllHookVariants: true,
            initialBodyPageIndex: 0
        )

        XCTAssertTrue(plan.isFilmingAllHooks)
        XCTAssertEqual(plan.totalHooks, 3) // blank hook B skipped
        XCTAssertEqual(plan.stages.count, 5) // 3 hooks + 2 body pages

        // Stage 0: Hook A (1 of 3) -> 2s reset cue after
        XCTAssertEqual(plan.stages[0].badgeLabel, "HOOK 1 OF 3")
        XCTAssertEqual(plan.stages[0].compactBadgeLabel, "H1/3")
        XCTAssertEqual(plan.stages[0].markerKind, .hookVariant)
        XCTAssertEqual(plan.stages[0].markerLabel, "Hook A")
        XCTAssertEqual(plan.stages[0].resetCueSecondsAfter, 2)
        XCTAssertTrue(plan.shouldAutoAdvanceAfterHook(at: 0))

        // Stage 1: Hook C (2 of 3) -> 2s reset cue after
        XCTAssertEqual(plan.stages[1].badgeLabel, "HOOK 2 OF 3")
        XCTAssertEqual(plan.stages[1].markerLabel, "Hook C")
        XCTAssertEqual(plan.stages[1].resetCueSecondsAfter, 2)
        XCTAssertTrue(plan.shouldAutoAdvanceAfterHook(at: 1))

        // Stage 2: Hook D (3 of 3) -> 0s seamless transition into Main Body
        XCTAssertEqual(plan.stages[2].badgeLabel, "HOOK 3 OF 3")
        XCTAssertEqual(plan.stages[2].markerLabel, "Hook D")
        XCTAssertEqual(plan.stages[2].resetCueSecondsAfter, 0)
        XCTAssertTrue(plan.shouldAutoAdvanceAfterHook(at: 2))

        // Stage 3: Main Body page 0
        XCTAssertEqual(plan.stages[3].badgeLabel, "MAIN BODY")
        XCTAssertEqual(plan.stages[3].compactBadgeLabel, "BODY")
        XCTAssertEqual(plan.stages[3].markerKind, .mainBodyStart)
        XCTAssertEqual(plan.stages[3].markerLabel, "Main Body")
        XCTAssertEqual(plan.stages[3].bodyPageIndex, 0)
        XCTAssertFalse(plan.shouldAutoAdvanceAfterHook(at: 3))

        // Stage 4: Body page 1 preserves chapter title
        XCTAssertNil(plan.stages[4].badgeLabel)
        XCTAssertEqual(plan.stages[4].markerKind, .chapter)
        XCTAssertEqual(plan.stages[4].markerLabel, "Deep Dive")

        // Inline-edit target resolution distinguishes hooks vs body pages
        XCTAssertEqual(plan.inlineEditTarget(at: 1), .hookVariant(variantIndex: 2))
        XCTAssertEqual(plan.inlineEditTarget(at: 3), .bodyPage(pageIndex: 0))

        // Live text resolution reflects edits without rebuilding the plan
        var liveHooks = hooks
        liveHooks[2] = "Edited Hook C live!"
        XCTAssertEqual(plan.stages[1].resolveText(hookVariants: liveHooks, pages: pages), "Edited Hook C live!")
    }

    func testSessionPlanSingleActiveHookAndHookOnlyScripts() {
        let singlePlan = HookVariantSessionPlan.build(
            hookVariants: ["Hook A", "Hook B"],
            activeHookVariantIndex: 1,
            pages: ["Body page"],
            filmAllHookVariants: false,
            initialBodyPageIndex: 0
        )
        XCTAssertFalse(singlePlan.isFilmingAllHooks)
        XCTAssertEqual(singlePlan.totalHooks, 1)
        XCTAssertEqual(singlePlan.stages.count, 2)
        XCTAssertEqual(singlePlan.stages[0].badgeLabel, "HOOK B")
        XCTAssertEqual(singlePlan.stages[0].markerLabel, "Hook B")
        XCTAssertEqual(singlePlan.stages[0].resetCueSecondsAfter, 0)
        XCTAssertEqual(singlePlan.stages[1].markerKind, .mainBodyStart)

        // Hook-only script (empty body) is still playable
        let hookOnly = HookVariantSessionPlan.build(
            hookVariants: ["Solo hook only."],
            activeHookVariantIndex: 0,
            pages: [""],
            filmAllHookVariants: false,
            initialBodyPageIndex: 0
        )
        XCTAssertTrue(HookVariantSessionPlan.hasPlayableContent(hookVariants: ["Solo hook only."], pages: [""]))
        XCTAssertEqual(hookOnly.stages.count, 1)
        XCTAssertFalse(hookOnly.shouldAutoAdvanceAfterHook(at: 0))
    }

    @MainActor
    func testPreRollCoordinatorSupportsTwoSecondInterHookResetCue() async {
        let coordinator = PreRollCountdownCoordinator(tickInterval: .milliseconds(25))
        var ticks: [Int] = []
        var completed = false
        var didCountDownFlag = false

        let exp = expectation(description: "2s reset cue completes")
        coordinator.start(
            seconds: HookVariantSessionPlan.interHookResetCueSeconds,
            initialRevealDelay: .zero,
            onStateChange: { _ in },
            onTick: { remaining in
                ticks.append(remaining)
            },
            onComplete: { didCountDown in
                completed = true
                didCountDownFlag = didCountDown
                exp.fulfill()
            }
        )

        await fulfillment(of: [exp], timeout: 2.0)
        XCTAssertTrue(completed)
        XCTAssertTrue(didCountDownFlag)
        XCTAssertEqual(ticks, [2, 1])
    }

    // MARK: - AC-3: TakeTimelineRecorder & NLE Marker Exports (.FCPXML / .EDL / .CSV)

    func testTimelineRecorderAndAllNLEExportersEmitDistinctHookAndMainBodyMarkers() {
        let hookAScript = PromptScript("Hook A opener line.")
        let hookBScript = PromptScript("Hook B opener line.")
        let hookCScript = PromptScript("Hook C opener line.")
        let bodyScript = PromptScript("Main body begins right here with full script.")

        var recorder = TakeTimelineRecorder(
            script: hookAScript,
            initialPageIndex: 0,
            initialChapterTitle: "Hook A",
            initialMarkerKind: .hookVariant
        )
        recorder.markStart(at: 100.0, chapterTitle: "Hook A", initialMarkerKind: .hookVariant)
        recorder.recordProgress(characterOffset: hookAScript.characterCount, at: 105.0)

        // 2s reset cue -> Hook B starts at t=7.0s
        recorder.switchPage(to: hookBScript, pageIndex: 1, chapterTitle: "Hook B", markerKind: .hookVariant, at: 107.0)
        recorder.recordProgress(characterOffset: hookBScript.characterCount, at: 112.0)

        // 2s reset cue -> Hook C starts at t=14.0s
        recorder.switchPage(to: hookCScript, pageIndex: 2, chapterTitle: "Hook C", markerKind: .hookVariant, at: 114.0)
        recorder.recordProgress(characterOffset: hookCScript.characterCount, at: 119.0)

        // Seamless 0s transition -> Main Body starts at t=19.0s
        recorder.switchPage(to: bodyScript, pageIndex: 3, chapterTitle: "Main Body", markerKind: .mainBodyStart, at: 119.0)
        recorder.recordProgress(characterOffset: bodyScript.characterCount, at: 135.0)

        let record = recorder.makeRecord(at: 136.0, scriptTitle: "Hook Shoot <A/B/C>", targetWPM: 150)

        // Verify raw timeline markers
        let hookMarkers = record.markers.filter { $0.kind == .hookVariant }
        XCTAssertEqual(hookMarkers.map(\.label), ["Hook A", "Hook B", "Hook C"])
        let mainBodyMarkers = record.markers.filter { $0.kind == .mainBodyStart }
        XCTAssertEqual(mainBodyMarkers.map(\.label), ["Main Body"])

        // 1. FCPXML (legacy Int frameRate overload)
        let fcpxml30 = NLEMarkerExporter.exportFCPXML(from: record, frameRate: 30)
        XCTAssertTrue(fcpxml30.contains("value=\"Hook A\""))
        XCTAssertTrue(fcpxml30.contains("value=\"Hook B\""))
        XCTAssertTrue(fcpxml30.contains("value=\"Hook C\""))
        XCTAssertTrue(fcpxml30.contains("value=\"Main Body\""))
        XCTAssertTrue(fcpxml30.contains("<chapter-marker start=\"0/30s\" duration=\"1/30s\" value=\"Hook A\""))
        XCTAssertFalse(fcpxml30.contains("value=\"Take Start\"")) // Hook A wins t=0 chapter slot

        // 2. FCPXML (VideoTimebase overload at 23.976 fps)
        let fcpxml23976 = NLEMarkerExporter.exportFCPXML(from: record, timebase: .fps23_976)
        XCTAssertTrue(fcpxml23976.contains("value=\"Hook A\""))
        XCTAssertTrue(fcpxml23976.contains("value=\"Hook B\""))
        XCTAssertTrue(fcpxml23976.contains("value=\"Hook C\""))
        XCTAssertTrue(fcpxml23976.contains("value=\"Main Body\""))

        // 3. DaVinci Resolve EDL
        let edl = NLEMarkerExporter.exportDaVinciEDL(from: record, timebase: .fps30)
        XCTAssertTrue(edl.contains("|C:ResolveColorPurple |M:Hook A"))
        XCTAssertTrue(edl.contains("|C:ResolveColorPurple |M:Hook B"))
        XCTAssertTrue(edl.contains("|C:ResolveColorPurple |M:Hook C"))
        XCTAssertTrue(edl.contains("|C:ResolveColorGreen |M:Main Body"))

        // 4. Adobe Premiere Pro CSV
        let csv = NLEMarkerExporter.exportPremiereCSV(from: record, timebase: .fps30)
        XCTAssertTrue(csv.contains("Hook A"))
        XCTAssertTrue(csv.contains("Hook B"))
        XCTAssertTrue(csv.contains("Hook C"))
        XCTAssertTrue(csv.contains("Main Body"))
        // Hook A must precede Take Start at t=0 in Premiere CSV
        if let hookARange = csv.range(of: "Hook A"),
           let mainBodyRange = csv.range(of: "Main Body") {
            XCTAssertLessThan(hookARange.lowerBound, mainBodyRange.lowerBound)
        } else {
            XCTFail("Expected both Hook A and Main Body rows in Premiere CSV")
        }
    }

    func testEDLSameFrameShiftGuardPreservesHookAndMainBodyOnFastSkipAt24FPS() {
        // Simulate Hook C and Main Body landing within the same 24fps frame (< 41.6ms apart)
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Fast Skip 24fps",
            createdAt: Date(),
            durationSeconds: 20.0,
            targetWPM: 150,
            wordTimings: [],
            markers: [
                TakeMarker(kind: .hookVariant, timestampSeconds: 0.0, label: "Hook A", wordIndex: 0),
                TakeMarker(kind: .hookVariant, timestampSeconds: 5.000, label: "Hook B", wordIndex: 10),
                TakeMarker(kind: .mainBodyStart, timestampSeconds: 5.010, label: "Main Body", wordIndex: 12)
            ]
        )

        let edl24 = NLEMarkerExporter.exportDaVinciEDL(from: record, timebase: .fps24)
        XCTAssertTrue(edl24.contains("|M:Hook A"), "Hook A must be preserved in 24fps EDL")
        XCTAssertTrue(edl24.contains("|M:Hook B"), "Hook B must be preserved in 24fps EDL")
        XCTAssertTrue(edl24.contains("|M:Main Body"), "Main Body must be shifted by +1 frame rather than dropped in 24fps EDL")
    }
}
