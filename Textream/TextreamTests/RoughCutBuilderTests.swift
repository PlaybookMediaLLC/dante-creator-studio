//
//  RoughCutBuilderTests.swift
//  TextreamTests
//
//  Comprehensive non-tautological unit, integration, DOM/DTD, inverse-SMPTE,
//  security, and UI-hosting tests for Issue #35 Auto-Rough-Cut Timeline Export.
//

import AppKit
import SwiftUI
import XCTest
@testable import Textream

final class RoughCutBuilderTests: XCTestCase {

    // MARK: - AC-1: Deterministic Clean-Pass Solver & Breath Padding

    func testSolverRemovesShortRetakesAndLongSilencesWithExactBreathPadding() {
        // Words 0..1 spoken cleanly [1.0, 2.0]
        // Stumble pass 0 on word 2 at [2.2, 2.7] (only 0.5s — shorter than 1.2s minSilence!)
        // Clean pass 1 on words 2..3 at [2.9, 4.0]
        // Dead-air silence of 2.5s ([4.0, 6.5])
        // Words 4..5 spoken cleanly at [6.5, 7.8]
        // Short trailing silence of 0.4s (< 1.2s) to duration 8.2s -> kept to 8.2s
        let samples: [WordTimingSample] = [
            WordTimingSample(wordIndex: 0, text: "Hello", startSeconds: 1.0, endSeconds: 1.5, passIndex: 0),
            WordTimingSample(wordIndex: 1, text: "world.", startSeconds: 1.5, endSeconds: 2.0, passIndex: 0),
            WordTimingSample(wordIndex: 2, text: "Today", startSeconds: 2.2, endSeconds: 2.7, passIndex: 0), // stumbled
            WordTimingSample(wordIndex: 2, text: "Today", startSeconds: 2.9, endSeconds: 3.4, passIndex: 1),
            WordTimingSample(wordIndex: 3, text: "works.", startSeconds: 3.4, endSeconds: 4.0, passIndex: 1),
            WordTimingSample(wordIndex: 4, text: "Final", startSeconds: 6.5, endSeconds: 7.1, passIndex: 1),
            WordTimingSample(wordIndex: 5, text: "line.", startSeconds: 7.1, endSeconds: 7.8, passIndex: 1),
        ]
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Solver Demo",
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            durationSeconds: 8.2,
            targetWPM: 150,
            wordTimings: samples,
            markers: []
        )

        let options = RoughCutOptions(
            minSilenceToCutSeconds: 1.2,
            prePadSeconds: 0.12,
            postPadSeconds: 0.18,
            keepRetakesAsDisabledClips: false
        )
        let plan = RoughCutBuilder.build(from: record, options: options)

        XCTAssertTrue(plan.isAvailable)
        XCTAssertEqual(plan.clips.count, 3)

        // Clip 0: leading 1.0s < 1.2s with no leading retake -> starts at 0.0; postPad 0.18 -> 2.18 (clamped <= 2.20 discarded start!)
        XCTAssertEqual(plan.clips[0].sourceStartSeconds, 0.0, accuracy: 0.001)
        XCTAssertEqual(plan.clips[0].sourceEndSeconds, 2.18, accuracy: 0.001)

        // Clip 1: prePad 0.12 -> 2.78 (clamped >= 2.70 discarded end!), postPad 0.18 -> 4.18
        XCTAssertEqual(plan.clips[1].sourceStartSeconds, 2.78, accuracy: 0.001)
        XCTAssertEqual(plan.clips[1].sourceEndSeconds, 4.18, accuracy: 0.001)

        // Clip 2: prePad 0.12 -> 6.38; trailing 0.4s < 1.2s -> extends cleanly to 8.2
        XCTAssertEqual(plan.clips[2].sourceStartSeconds, 6.38, accuracy: 0.001)
        XCTAssertEqual(plan.clips[2].sourceEndSeconds, 8.20, accuracy: 0.001)

        // Contiguous record timeline
        XCTAssertEqual(plan.clips[0].recordStartSeconds, 0.0, accuracy: 0.001)
        XCTAssertEqual(plan.clips[1].recordStartSeconds, plan.clips[0].recordEndSeconds, accuracy: 0.001)
        XCTAssertEqual(plan.clips[2].recordStartSeconds, plan.clips[1].recordEndSeconds, accuracy: 0.001)

        // Exact additive savings accounting
        XCTAssertEqual(
            plan.summary.retakeSecondsRemoved + plan.summary.silenceSecondsRemoved,
            plan.summary.totalSavedSeconds,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            plan.summary.roughCutDurationSeconds + plan.summary.totalSavedSeconds,
            plan.summary.originalDurationSeconds,
            accuracy: 0.0001
        )
        XCTAssertEqual(plan.summary.retakeSecondsRemoved, 0.60, accuracy: 0.001) // [2.18, 2.78]
        XCTAssertEqual(plan.summary.silenceSecondsRemoved, 2.20, accuracy: 0.001) // [4.18, 6.38]

        // Determinism check: repeated builds yield identical plans
        XCTAssertEqual(plan, RoughCutBuilder.build(from: record, options: options))
    }

    func testSolverCutsLeadingAndTrailingSilenceExceedingThresholdAndNeverBleedsIntoRetake() {
        let samples: [WordTimingSample] = [
            WordTimingSample(wordIndex: 0, text: "First", startSeconds: 3.0, endSeconds: 3.5, passIndex: 0),
            // Discarded retake starts only 0.04s after word 0 -> postPad 0.18 MUST clamp to 3.54!
            WordTimingSample(wordIndex: 1, text: "uhh", startSeconds: 3.54, endSeconds: 4.10, passIndex: 0),
            // Clean pass starts only 0.05s after discarded -> prePad 0.12 MUST clamp to 4.10!
            WordTimingSample(wordIndex: 1, text: "great", startSeconds: 4.15, endSeconds: 4.60, passIndex: 1),
        ]
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Tight Retake",
            createdAt: Date(),
            durationSeconds: 10.0,
            targetWPM: 150,
            wordTimings: samples,
            markers: []
        )

        let plan = RoughCutBuilder.build(from: record)
        XCTAssertEqual(plan.clips.count, 2)
        // Leading 3.0s >= 1.2s -> trimmed to 3.0 - 0.12 = 2.88
        XCTAssertEqual(plan.clips[0].sourceStartSeconds, 2.88, accuracy: 0.001)
        // Clamped against discarded retake start 3.54 (never 3.68!)
        XCTAssertEqual(plan.clips[0].sourceEndSeconds, 3.54, accuracy: 0.001)
        // Clamped against discarded retake end 4.10 (never 4.03!)
        XCTAssertEqual(plan.clips[1].sourceStartSeconds, 4.10, accuracy: 0.001)
        // Trailing 5.4s >= 1.2s -> trimmed to 4.60 + 0.18 = 4.78
        XCTAssertEqual(plan.clips[1].sourceEndSeconds, 4.78, accuracy: 0.001)
    }

    func testSolverMergesSilenceBridgedByPaddingButNeverMergesAcrossRetake() {
        // Silence gap = 0.4s, minSilence = 0.3s, prePad = 0.25s, postPad = 0.25s -> padding bridges silence (merge!)
        let silenceRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Short Silence",
            createdAt: Date(),
            durationSeconds: 3.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Alpha", startSeconds: 0.2, endSeconds: 1.0, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "Beta", startSeconds: 1.4, endSeconds: 2.2, passIndex: 0),
            ],
            markers: []
        )
        let aggressiveOptions = RoughCutOptions(
            minSilenceToCutSeconds: 0.3,
            prePadSeconds: 0.25,
            postPadSeconds: 0.25
        )
        let silencePlan = RoughCutBuilder.build(from: silenceRecord, options: aggressiveOptions)
        XCTAssertEqual(silencePlan.clips.count, 1)

        // Same gap length, but with a discarded retake inside -> MUST NOT merge!
        let retakeRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Short Retake",
            createdAt: Date(),
            durationSeconds: 3.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Alpha", startSeconds: 0.2, endSeconds: 1.0, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "Beta", startSeconds: 1.05, endSeconds: 1.35, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "Beta", startSeconds: 1.4, endSeconds: 2.2, passIndex: 1),
            ],
            markers: []
        )
        let retakePlan = RoughCutBuilder.build(from: retakeRecord, options: aggressiveOptions)
        XCTAssertEqual(retakePlan.clips.count, 2)
        XCTAssertLessThanOrEqual(retakePlan.clips[0].sourceEndSeconds, 1.05 + 0.001)
        XCTAssertGreaterThanOrEqual(retakePlan.clips[1].sourceStartSeconds, 1.35 - 0.001)
    }

    func testSolverHandlesZeroWordsSingleWordAndHostileNonFiniteTimestamps() {
        // 0-word marker-only take must NOT claim 100% savings or emit clips
        let markerOnly = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Marker Only",
            createdAt: Date(),
            durationSeconds: 30.0,
            targetWPM: 150,
            wordTimings: [],
            markers: [TakeMarker(kind: .manual, timestampSeconds: 5.0, label: "Note", wordIndex: 0)]
        )
        let emptyPlan = RoughCutBuilder.build(from: markerOnly)
        XCTAssertFalse(emptyPlan.isAvailable)
        XCTAssertFalse(emptyPlan.summary.isAvailable)
        XCTAssertFalse(emptyPlan.summary.hasCuts)
        XCTAssertEqual(emptyPlan.summary.totalSavedSeconds, 0)
        XCTAssertEqual(emptyPlan.summary.savedPercentage, 0)
        XCTAssertEqual(emptyPlan.summary.badgeText, "")

        // Single-word take
        let singleWord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "One Word",
            createdAt: Date(),
            durationSeconds: 1.0,
            targetWPM: 150,
            wordTimings: [WordTimingSample(wordIndex: 0, text: "Action", startSeconds: 0.2, endSeconds: 0.6, passIndex: 0)],
            markers: []
        )
        let singlePlan = RoughCutBuilder.build(from: singleWord)
        XCTAssertEqual(singlePlan.clips.count, 1)
        XCTAssertFalse(singlePlan.summary.hasCuts)
        XCTAssertEqual(singlePlan.summary.badgeText, "Rough Cut ready · Clean take (no cuts needed)")

        // Hostile NaN / Infinity / negative / inverted timings must never crash Array.sorted or emit non-finite values
        let hostile = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Hostile Timings",
            createdAt: Date(),
            durationSeconds: .nan,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "NaNStart", startSeconds: .nan, endSeconds: 1.0, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "InfEnd", startSeconds: 1.0, endSeconds: .infinity, passIndex: 0),
                WordTimingSample(wordIndex: 2, text: "Inverted", startSeconds: 3.0, endSeconds: 2.0, passIndex: 0),
                WordTimingSample(wordIndex: 3, text: "Negative", startSeconds: -5.0, endSeconds: -1.0, passIndex: 0),
            ],
            markers: []
        )
        let hostilePlan = RoughCutBuilder.build(from: hostile)
        XCTAssertTrue(hostilePlan.isAvailable)
        XCTAssertTrue(hostilePlan.summary.totalSavedSeconds.isFinite)
        XCTAssertTrue(hostilePlan.summary.savedPercentage.isFinite)
        for clip in hostilePlan.clips {
            XCTAssertGreaterThan(clip.sourceEndSeconds, clip.sourceStartSeconds)
            XCTAssertGreaterThanOrEqual(clip.sourceStartSeconds, 0)
        }
    }

    func testRealTakeTimelineRecorderAndPromptMatcherIntegration() {
        // 1. Mid-sentence Smart Retake + 3-pass nested stumble + OBS forward/backward anchorStart
        let text = "Welcome creators to the studio breakdown today. Calibrating acoustic panels eliminates echo quickly. Exporting clean timelines saves editing hours."
        let script = PromptScript(text)
        let spoken = script.words.filter { !$0.isAnnotation }
        var matcher = PromptMatcher(source: script, smartRetakeEnabled: true)
        var recorder = TakeTimelineRecorder(script: script, initialChapterTitle: "Intro")

        recorder.markStart(at: 100.0)
        let pass0Forward = matcher.matchWithEvent(
            transcript: "Welcome creators to the studio breakdown today calibrating acoustic panels eliminates"
        )
        XCTAssertNotEqual(pass0Forward, .unchanged)
        XCTAssertGreaterThan(matcher.recognizedCharacterCount, 0)
        recorder.recordProgress(characterOffset: matcher.recognizedCharacterCount, at: 106.0)

        // Pass 1 stumble -> Smart Retake rewinds to sentence 2
        let sentenceTwoStart = script.sentenceStartOffsets[1]
        recorder.recordProgress(characterOffset: sentenceTwoStart, at: 107.0, isRetake: true)
        recorder.recordProgress(characterOffset: spoken[10].characterRange.upperBound, at: 109.5)

        // Pass 2 stumble -> second consecutive retake back to sentence 2
        recorder.recordProgress(characterOffset: sentenceTwoStart, at: 110.5, isRetake: true)
        recorder.recordProgress(characterOffset: spoken[12].characterRange.upperBound, at: 114.0)
        // Pause 2.5s before sentence 3
        recorder.recordProgress(characterOffset: spoken.last?.characterRange.upperBound ?? script.characterCount, at: 119.5)

        // OBS backward anchor (OBS started 1.5s earlier than speech)
        recorder.anchorStart(at: 98.5, label: "OBS Record Start", isOBSAnchored: true)
        let record = recorder.makeRecord(
            at: 121.0,
            scriptTitle: "Studio Integration",
            targetWPM: 150,
            obsOutputFilename: "2026-12-02_studio_take1.mov"
        )

        let plan = RoughCutBuilder.build(from: record, options: RoughCutOptions(keepRetakesAsDisabledClips: true))
        XCTAssertTrue(plan.isAvailable)
        XCTAssertGreaterThanOrEqual(plan.clips.count, 2)
        XCTAssertGreaterThanOrEqual(plan.discardedRetakes.count, 2, "Nested 3-pass stumble should produce >= 2 discarded retake spans")
        XCTAssertGreaterThan(plan.summary.retakeSecondsRemoved, 0)
        XCTAssertEqual(
            plan.summary.retakeSecondsRemoved + plan.summary.silenceSecondsRemoved,
            plan.summary.totalSavedSeconds,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            plan.summary.roughCutDurationSeconds + plan.summary.totalSavedSeconds,
            plan.summary.originalDurationSeconds,
            accuracy: 0.0001
        )

        // 2. Partial multi-page revisit keeps strictly monotonic non-overlapping clips
        let page1 = PromptScript("Alpha beta gamma delta")
        let page2 = PromptScript("Epsilon zeta eta theta")
        let p1Spoken = page1.words.filter { !$0.isAnnotation }
        let p2Spoken = page2.words.filter { !$0.isAnnotation }

        var mpRecorder = TakeTimelineRecorder(script: page1, initialPageIndex: 0, initialChapterTitle: "Page One")
        mpRecorder.markStart(at: 10.0)
        mpRecorder.recordProgress(characterOffset: p1Spoken[3].characterRange.upperBound, at: 12.0)
        mpRecorder.switchToPage(index: 1, script: page2, chapterTitle: "Page Two", at: 14.0)
        mpRecorder.recordProgress(characterOffset: p2Spoken[3].characterRange.upperBound, at: 16.5)
        // Revisit page 1 and only re-read first 2 words (partial revisit)
        mpRecorder.switchToPage(index: 0, script: page1, chapterTitle: "Page One Revisit", at: 18.5)
        mpRecorder.recordProgress(characterOffset: p1Spoken[1].characterRange.upperBound, at: 20.0)

        let mpRecord = mpRecorder.makeRecord(at: 21.0, scriptTitle: "Multi Page", targetWPM: 150)
        let mpPlan = RoughCutBuilder.build(from: mpRecord)
        XCTAssertTrue(mpPlan.isAvailable)
        for idx in 1..<mpPlan.clips.count {
            XCTAssertGreaterThanOrEqual(mpPlan.clips[idx].sourceStartSeconds, mpPlan.clips[idx - 1].sourceEndSeconds)
        }
    }

    // MARK: - AC-2 & AC-3: FCPXML v1.10 DOM / DTD / Coordinate-Space & Disabled Retake Lanes

    func testFCPXMLValidatesDOMStructureRationalContinuityAndAll10Timebases() throws {
        let record = makeHybridTestRecord()

        for timebase in VideoTimebase.allCases {
            let xml = RoughCutBuilder.exportFCPXML(
                from: record,
                options: RoughCutOptions(keepRetakesAsDisabledClips: true),
                timebase: timebase
            )
            let validator = try FCPXMLDOMValidator.parse(xml: xml)
            try validator.assertValidRoughCut(
                expectedTimebase: timebase,
                expectDisabledRetakes: true
            )
        }
    }

    func testFCPXMLKeepRetakesDisabledOptionAndCrossClipGlobalLaneOccupancy() throws {
        // Construct a take where a LONG Retake 1 (6s) precedes a SHORT Clean Clip 1 (1.5s),
        // followed by Retake 2 (3s) preceding Clean Clip 2 (4s).
        // Retake 1 anchors at sequence 0s (occupying [0s, 6s) on lane 1),
        // Retake 2 anchors at sequence 1.5s — MUST be promoted to lane 2 so lane 1 NEVER collides!
        let samples: [WordTimingSample] = [
            // Long retake pass 0 on word 0..1: [0.5, 6.5]
            WordTimingSample(wordIndex: 0, text: "Long", startSeconds: 0.5, endSeconds: 3.5, passIndex: 0),
            WordTimingSample(wordIndex: 1, text: "stumble", startSeconds: 3.5, endSeconds: 6.5, passIndex: 0),
            // Short clean clip 0 (words 0..1): [7.0, 8.5] (1.5s duration)
            WordTimingSample(wordIndex: 0, text: "Long", startSeconds: 7.0, endSeconds: 7.7, passIndex: 1),
            WordTimingSample(wordIndex: 1, text: "stumble", startSeconds: 7.7, endSeconds: 8.5, passIndex: 1),
            // Retake 2 on word 2: [9.0, 12.0] (3.0s)
            WordTimingSample(wordIndex: 2, text: "Second", startSeconds: 9.0, endSeconds: 12.0, passIndex: 1),
            // Clean clip 1 (words 2..3): [12.5, 16.5] (4.0s)
            WordTimingSample(wordIndex: 2, text: "Second", startSeconds: 12.5, endSeconds: 14.5, passIndex: 2),
            WordTimingSample(wordIndex: 3, text: "clean", startSeconds: 14.5, endSeconds: 16.5, passIndex: 2),
            // Trailing discarded retake AFTER final clean word (words 4 overwritten? Simulate earlier word re-attempted late, or trailing discarded pass):
        ]
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Cross Clip Lanes",
            createdAt: Date(),
            durationSeconds: 17.0,
            targetWPM: 150,
            wordTimings: samples,
            markers: [
                TakeMarker(kind: .chapter, timestampSeconds: 0.0, label: "Opening Chapter", wordIndex: 0),
                TakeMarker(kind: .stageCue, timestampSeconds: 13.0, label: "B-Roll Overlay", wordIndex: 2),
            ],
            obsOutputFilename: "studio_clip.mov"
        )

        // Default keepRetakesAsDisabledClips = false emits ZERO disabled clips
        let cleanXML = RoughCutBuilder.exportFCPXML(from: record, options: .default, timebase: .fps30)
        let cleanDOM = try FCPXMLDOMValidator.parse(xml: cleanXML)
        try cleanDOM.assertValidRoughCut(expectedTimebase: .fps30, expectDisabledRetakes: false)
        XCTAssertEqual(cleanDOM.allDisabledClips.count, 0)

        // keepRetakesAsDisabledClips = true emits disabled clips on distinct global lanes (1 and 2!)
        let keepXML = RoughCutBuilder.exportFCPXML(
            from: record,
            options: RoughCutOptions(keepRetakesAsDisabledClips: true),
            timebase: .fps30
        )
        let keepDOM = try FCPXMLDOMValidator.parse(xml: keepXML)
        try keepDOM.assertValidRoughCut(expectedTimebase: .fps30, expectDisabledRetakes: true)
        XCTAssertEqual(keepDOM.allDisabledClips.count, 2)

        let lanes = Set(keepDOM.allDisabledClips.compactMap { Int($0.attributes["lane"] ?? "") })
        XCTAssertEqual(lanes, Set([1, 2]), "Overlapping cross-clip disabled retakes MUST allocate non-overlapping global lanes 1 & 2")

        // Pure silence take with zero retakes emits zero disabled clips even when keepRetakesAsDisabledClips = true
        let silenceOnly = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Pure Silence",
            createdAt: Date(),
            durationSeconds: 10.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Start", startSeconds: 0.2, endSeconds: 1.0, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "End", startSeconds: 5.0, endSeconds: 6.0, passIndex: 0),
            ],
            markers: []
        )
        let silenceXML = RoughCutBuilder.exportFCPXML(
            from: silenceOnly,
            options: RoughCutOptions(keepRetakesAsDisabledClips: true),
            timebase: .fps30
        )
        let silenceDOM = try FCPXMLDOMValidator.parse(xml: silenceXML)
        try silenceDOM.assertValidRoughCut(expectedTimebase: .fps30, expectDisabledRetakes: false)
        XCTAssertEqual(silenceDOM.allDisabledClips.count, 0)
    }

    func testFCPXMLKindAwareMarkerRemappingAndChapterDeduplication() throws {
        // Leading 3.0s silence with both .goodTakeStart and .chapter at 0.0s,
        // plus inter-page .chapter inside cut silence, exact clip-end marker, .stageCue, and .retake marker.
        let samples: [WordTimingSample] = [
            WordTimingSample(wordIndex: 0, text: "Intro", startSeconds: 3.0, endSeconds: 4.0, passIndex: 0),
            WordTimingSample(wordIndex: 1, text: "Hook", startSeconds: 4.0, endSeconds: 5.0, passIndex: 0),
            WordTimingSample(wordIndex: 2, text: "Section", startSeconds: 9.0, endSeconds: 10.0, passIndex: 0),
            WordTimingSample(wordIndex: 3, text: "Two", startSeconds: 10.0, endSeconds: 11.0, passIndex: 0),
        ]
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Marker Remap",
            createdAt: Date(),
            durationSeconds: 11.5,
            targetWPM: 150,
            wordTimings: samples,
            markers: [
                TakeMarker(kind: .goodTakeStart, timestampSeconds: 0.0, label: "OBS Record Start", wordIndex: 0),
                TakeMarker(kind: .chapter, timestampSeconds: 0.0, label: "Act One", wordIndex: 0),
                TakeMarker(kind: .retake, timestampSeconds: 5.5, label: "Retake marker should omit", wordIndex: 1),
                TakeMarker(kind: .chapter, timestampSeconds: 7.0, label: "Act Two", wordIndex: 2),
                TakeMarker(kind: .stageCue, timestampSeconds: 9.5, label: "B-Roll: Studio wide", wordIndex: 2),
                TakeMarker(kind: .manual, timestampSeconds: 11.5, label: "End boundary note", wordIndex: 3),
            ]
        )

        let xml = RoughCutBuilder.exportFCPXML(from: record, timebase: .fps30)
        let dom = try FCPXMLDOMValidator.parse(xml: xml)
        try dom.assertValidRoughCut(expectedTimebase: .fps30, expectDisabledRetakes: false)

        // .retake markers omitted from primary clean clips
        XCTAssertFalse(xml.contains("Retake marker should omit"))
        // Act One (.chapter) beats OBS Record Start (.goodTakeStart) at clip 0 start frame
        let clip0Chapters = dom.primaryClips[0].children.filter { $0.name == "chapter-marker" }
        XCTAssertEqual(clip0Chapters.count, 1)
        XCTAssertEqual(clip0Chapters[0].attributes["value"], "Act One")
        XCTAssertEqual(clip0Chapters[0].attributes["posterOffset"], "0s")

        // Act Two remapped forward onto clip 1 start frame (NOT end of clip 0)
        let clip1Chapters = dom.primaryClips[1].children.filter { $0.name == "chapter-marker" }
        XCTAssertEqual(clip1Chapters.count, 1)
        XCTAssertEqual(clip1Chapters[0].attributes["value"], "Act Two")

        // Stage cue emitted with completed="0"
        let brollMarker = dom.primaryClips[1].children.first { $0.attributes["value"] == "B-Roll: Studio wide" }
        XCTAssertEqual(brollMarker?.attributes["completed"], "0")

        // Zero-word take falls back gracefully to valid FCPXML v1.10 single-gap document
        let emptyRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Empty Fallback",
            createdAt: Date(),
            durationSeconds: 10.0,
            targetWPM: 150,
            wordTimings: [],
            markers: [TakeMarker(kind: .manual, timestampSeconds: 2.0, label: "Only Marker", wordIndex: 0)]
        )
        let fallbackXML = RoughCutBuilder.exportFCPXML(from: emptyRecord, timebase: .fps30)
        let fallbackParser = try FCPXMLDOMValidator.parse(xml: fallbackXML)
        XCTAssertEqual(fallbackParser.root?.attributes["version"], "1.10")
    }

    // MARK: - AC-2: CMX 3600 EDL Independent Inverse-SMPTE Validation Across All 10 Timebases

    func testEDLValidatesInverseSMPTEParityAcrossAll10TimebasesIncludingDropFrameBoundaries() throws {
        // Place clips straddling 00:01:00 (1-min drop mark), 00:02:00, and 00:10:00 (10-min non-drop mark)!
        let samples: [WordTimingSample] = [
            WordTimingSample(wordIndex: 0, text: "BeforeMin1", startSeconds: 58.0, endSeconds: 62.0, passIndex: 0),
            WordTimingSample(wordIndex: 1, text: "AfterMin2", startSeconds: 118.0, endSeconds: 123.0, passIndex: 0),
            WordTimingSample(wordIndex: 2, text: "AcrossMin10", startSeconds: 598.0, endSeconds: 604.0, passIndex: 0),
        ]
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Broadcast Master",
            createdAt: Date(),
            durationSeconds: 606.0,
            targetWPM: 150,
            wordTimings: samples,
            markers: [
                TakeMarker(kind: .chapter, timestampSeconds: 59.0, label: "Minute One", wordIndex: 0),
                TakeMarker(kind: .manual, timestampSeconds: 600.0, label: "Ten Minute Mark", wordIndex: 2),
            ],
            obsOutputFilename: "broadcast_A001.mov"
        )

        for timebase in VideoTimebase.allCases {
            let edl = RoughCutBuilder.exportEDL(from: record, timebase: timebase)
            let expectedFCM = timebase.isDropFrame ? "FCM: DROP FRAME" : "FCM: NON-DROP FRAME"
            XCTAssertTrue(edl.contains("TITLE: BROADCAST MASTER"))
            XCTAssertTrue(edl.contains(expectedFCM))
            XCTAssertTrue(edl.contains("* FROM CLIP NAME: broadcast_A001.mov"))
            XCTAssertTrue(edl.contains("* COMMENT: [Chapter] Minute One"))
            XCTAssertTrue(edl.contains("* COMMENT: [Marker] Ten Minute Mark"))

            let events = parseEDLEvents(edl)
            XCTAssertEqual(events.count, 3, "Expected 3 events for \(timebase.rawValue)")

            var expectedRecIn = 0
            for (idx, event) in events.enumerated() {
                XCTAssertEqual(event.number, String(format: "%03d", idx + 1))
                XCTAssertEqual(event.reel, "AX")
                XCTAssertEqual(event.track, "AA/V")
                XCTAssertEqual(event.editType, "C")

                let srcIn = try XCTUnwrap(Self.parseSMPTE(event.srcIn, timebase: timebase), "Invalid srcIn \(event.srcIn) at \(timebase)")
                let srcOut = try XCTUnwrap(Self.parseSMPTE(event.srcOut, timebase: timebase), "Invalid srcOut \(event.srcOut) at \(timebase)")
                let recIn = try XCTUnwrap(Self.parseSMPTE(event.recIn, timebase: timebase), "Invalid recIn \(event.recIn) at \(timebase)")
                let recOut = try XCTUnwrap(Self.parseSMPTE(event.recOut, timebase: timebase), "Invalid recOut \(event.recOut) at \(timebase)")

                let srcDur = srcOut - srcIn
                let recDur = recOut - recIn
                XCTAssertGreaterThanOrEqual(srcDur, 1)
                XCTAssertEqual(srcDur, recDur, "SRC vs REC frame mismatch at event \(event.number) (\(timebase))")
                XCTAssertEqual(recIn, expectedRecIn, "Non-contiguous record timeline at event \(event.number) (\(timebase))")
                expectedRecIn = recOut
            }
        }
    }

    func testEDLEnforces999EventCapAnd24HourSMPTECeiling() throws {
        // 1,050 separated words (2.0s apart) -> 1,050 clips, EDL MUST cap at 999 with no marker spill!
        var samples: [WordTimingSample] = []
        samples.reserveCapacity(1_050)
        for i in 0..<1_050 {
            let s = Double(i) * 3.0
            samples.append(WordTimingSample(wordIndex: i, text: "w\(i)", startSeconds: s, endSeconds: s + 0.5, passIndex: 0))
        }
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Marathon",
            createdAt: Date(),
            durationSeconds: 3_200.0,
            targetWPM: 150,
            wordTimings: samples,
            markers: [
                TakeMarker(kind: .manual, timestampSeconds: 3_050.0, label: "Clip 1017 marker must not spill", wordIndex: 1_016),
            ]
        )
        let edl = RoughCutBuilder.exportEDL(from: record, timebase: .fps30)
        let events = parseEDLEvents(edl)
        XCTAssertEqual(events.count, 999)
        XCTAssertEqual(events.last?.number, "999")
        XCTAssertFalse(edl.contains("1000  AX"))
        XCTAssertFalse(edl.contains("Clip 1017 marker must not spill"))

        // Extreme timestamp (1e20s) MUST clamp below 24h so every SMPTE timecode stays 11 chars (HH in 00..23)
        let extreme = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Extreme",
            createdAt: Date(),
            durationSeconds: 1e20,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Now", startSeconds: 1.0, endSeconds: 2.0, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "FarFuture", startSeconds: 1e12, endSeconds: 1e12 + 2.0, passIndex: 0),
            ],
            markers: []
        )
        for tb in [VideoTimebase.fps30, .fps29_97DF, .fps59_94DF] {
            let extremeEDL = RoughCutBuilder.exportEDL(from: extreme, timebase: tb)
            for ev in parseEDLEvents(extremeEDL) {
                XCTAssertEqual(ev.srcIn.count, 11)
                XCTAssertEqual(ev.srcOut.count, 11)
                XCTAssertEqual(ev.recIn.count, 11)
                XCTAssertEqual(ev.recOut.count, 11)
                let srcIn = try XCTUnwrap(Self.parseSMPTE(ev.srcIn, timebase: tb))
                let srcOut = try XCTUnwrap(Self.parseSMPTE(ev.srcOut, timebase: tb))
                XCTAssertGreaterThan(srcOut, srcIn)
            }
        }
    }

    // MARK: - AC-4: Exact Additive Savings Badge Formatting & UI Hosting

    func testRoughCutSummaryBadgeFormattingAllVariantsAndVoiceOverCopy() {
        // Exact Issue #35 reference example: 4m 18s = 258s out of 758s = 34.03% -> "34% faster"
        let both = RoughCutSummary(
            originalDurationSeconds: 758.0,
            roughCutDurationSeconds: 500.0,
            retakeSecondsRemoved: 180.0,
            silenceSecondsRemoved: 78.0,
            keptClipCount: 12,
            discardedRetakeClipCount: 5
        )
        XCTAssertEqual(both.badgeText, "Rough Cut ready · Cuts 4m 18s of retakes & silence (34% faster)")
        XCTAssertEqual(both.compactBadgeText, "Rough Cut · -4m 18s (34%)")
        XCTAssertEqual(both.tilePillText, "-4m 18s")
        XCTAssertEqual(
            both.accessibilityDescription,
            "Rough cut ready. Cuts 4 minutes 18 seconds of retakes and silence, 34 percent faster."
        )

        // Retakes only
        let retakesOnly = RoughCutSummary(
            originalDurationSeconds: 100.0,
            roughCutDurationSeconds: 80.0,
            retakeSecondsRemoved: 20.0,
            silenceSecondsRemoved: 0.0,
            keptClipCount: 2,
            discardedRetakeClipCount: 1
        )
        XCTAssertEqual(retakesOnly.badgeText, "Rough Cut ready · Cuts 20s of retakes (20% faster)")

        // Silence only
        let silenceOnly = RoughCutSummary(
            originalDurationSeconds: 100.0,
            roughCutDurationSeconds: 85.0,
            retakeSecondsRemoved: 0.0,
            silenceSecondsRemoved: 15.0,
            keptClipCount: 2,
            discardedRetakeClipCount: 0
        )
        XCTAssertEqual(silenceOnly.badgeText, "Rough Cut ready · Cuts 15s of silence (15% faster)")

        // Tiny non-zero cut (<0.5s, <1%) never renders "Cuts 0s" or "0% faster"
        let tiny = RoughCutSummary(
            originalDurationSeconds: 200.0,
            roughCutDurationSeconds: 199.7,
            retakeSecondsRemoved: 0.3,
            silenceSecondsRemoved: 0.0,
            keptClipCount: 2,
            discardedRetakeClipCount: 1
        )
        XCTAssertEqual(tiny.badgeText, "Rough Cut ready · Cuts <1s of retakes (<1% faster)")

        // Clean take
        let clean = RoughCutSummary(
            originalDurationSeconds: 45.0,
            roughCutDurationSeconds: 45.0,
            retakeSecondsRemoved: 0.0,
            silenceSecondsRemoved: 0.0,
            keptClipCount: 1,
            discardedRetakeClipCount: 0
        )
        XCTAssertEqual(clean.badgeText, "Rough Cut ready · Clean take (no cuts needed)")
        XCTAssertNil(clean.tilePillText)
    }

    func testTakeExportFormatContractFilenamesAndDispatch() {
        // Partition check: markerAndCaptionFormats + transcriptFormats + roughCutFormats == allCases without duplicates
        let combined = TakeExportFormat.markerAndCaptionFormats
            + TakeExportFormat.transcriptFormats
            + TakeExportFormat.roughCutFormats
        XCTAssertEqual(combined.count, TakeExportFormat.allCases.count)
        XCTAssertEqual(Set(combined), Set(TakeExportFormat.allCases))
        for format in TakeExportFormat.allCases {
            XCTAssertFalse(format.isRoughCutFormat && format.isTranscriptFormat)
        }
        let allFilenames = TakeExportFormat.allCases.map {
            $0.suggestedFilename(baseTitle: "My Video", takeNumber: 2)
        }
        XCTAssertEqual(Set(allFilenames).count, TakeExportFormat.allCases.count)

        // Filenames never collide between marker-only, transcript, and rough-cut exports
        XCTAssertEqual(TakeExportFormat.fcpxml.suggestedFilename(baseTitle: "My Video", takeNumber: 2), "My-Video-Take-2.fcpxml")
        XCTAssertEqual(TakeExportFormat.transcriptJSON.suggestedFilename(baseTitle: "My Video", takeNumber: 2), "My-Video-Take-2-Transcript.json")
        XCTAssertEqual(TakeExportFormat.transcriptJSONFullTake.suggestedFilename(baseTitle: "My Video", takeNumber: 2), "My-Video-Take-2-Transcript-FullTake.json")
        XCTAssertEqual(TakeExportFormat.premiereTranscriptJSON.suggestedFilename(baseTitle: "My Video", takeNumber: 2), "My-Video-Take-2-PremiereTranscript.json")
        XCTAssertEqual(TakeExportFormat.roughCutFCPXML.suggestedFilename(baseTitle: "My Video", takeNumber: 2), "My-Video-Take-2-RoughCut.fcpxml")
        XCTAssertEqual(TakeExportFormat.roughCutFCPXMLKeepRetakes.suggestedFilename(baseTitle: "My Video", takeNumber: 2), "My-Video-Take-2-RoughCut-WithRetakes.fcpxml")
        XCTAssertEqual(TakeExportFormat.roughCutEDL.suggestedFilename(baseTitle: "My Video"), "My-Video-RoughCut.edl")

        // Enablement gating: rough cut and transcript JSON require word timings, NOT markers
        XCTAssertTrue(TakeExportFormat.roughCutFCPXML.isEnabled(hasCaptions: true, hasMarkers: false))
        XCTAssertFalse(TakeExportFormat.roughCutFCPXML.isEnabled(hasCaptions: false, hasMarkers: true))
        XCTAssertTrue(TakeExportFormat.transcriptJSON.isEnabled(hasCaptions: true, hasMarkers: false))
        XCTAssertFalse(TakeExportFormat.transcriptJSON.isEnabled(hasCaptions: false, hasMarkers: true))
        XCTAssertTrue(TakeExportFormat.fcpxml.isEnabled(hasCaptions: false, hasMarkers: true))

        // Render dispatch forwards .roughCutFCPXMLKeepRetakes enabled="0"
        let record = makeHybridTestRecord()
        let cleanOut = TakeExportFormat.roughCutFCPXML.render(record: record, frameRate: 29) // unsupported fps snaps to 30
        let keepOut = TakeExportFormat.roughCutFCPXMLKeepRetakes.render(record: record, frameRate: 30)
        let edlOut = TakeExportFormat.roughCutEDL.render(record: record, frameRate: 30)
        XCTAssertTrue(cleanOut.contains("frameDuration=\"1/30s\""))
        XCTAssertFalse(cleanOut.contains("enabled=\"0\""))
        XCTAssertTrue(keepOut.contains("enabled=\"0\""))
        XCTAssertTrue(edlOut.contains("AA/V"))
    }

    // MARK: - Security & Adversarial Sanitization Tests

    func testAdversarialHostileFilenamesTitlesAndMarkersNeverBreakXMLOrEDLOrLeakPaths() throws {
        let hostileRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Q&A's \"4K\" <script>]]>\u{202E}\u{0007}\n002 AX AA/V C",
            createdAt: Date(),
            durationSeconds: 10.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Hello", startSeconds: 0.5, endSeconds: 1.5, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "world", startSeconds: 4.0, endSeconds: 5.0, passIndex: 0),
            ],
            markers: [
                TakeMarker(kind: .manual, timestampSeconds: 4.2, label: "Cue\r\n|Injected\u{202E}<!ENTITY x>", wordIndex: 1),
            ],
            obsOutputFilename: "/Users/victim/Desktop/../../../etc/Q&A's clip\u{202E}.mov"
        )

        let xml = RoughCutBuilder.exportFCPXML(from: hostileRecord, timebase: .fps30)
        let dom = try FCPXMLDOMValidator.parse(xml: xml)
        try dom.assertValidRoughCut(expectedTimebase: .fps30, expectDisabledRetakes: false)

        XCTAssertFalse(xml.contains("/Users/"))
        XCTAssertFalse(xml.contains(".."))
        XCTAssertFalse(xml.contains("\u{202E}"))
        XCTAssertFalse(xml.contains("\u{0007}"))
        // Verify strict single-segment percent-encoding of & ' and space in <media-rep src>
        XCTAssertTrue(xml.contains("src=\"file:///Q%26A%27s%20clip.mov\""))

        let edl = RoughCutBuilder.exportEDL(from: hostileRecord, timebase: .fps30)
        XCTAssertFalse(edl.contains("/Users/"))
        XCTAssertFalse(edl.contains("\u{202E}"))
        XCTAssertFalse(edl.contains("\r"))
        XCTAssertEqual(parseEDLEvents(edl).count, 2, "Injected newline in scriptTitle must not create a forged EDL event")

        // Very long filename preserves .mov extension in EDL
        let longName = String(repeating: "a", count: 160) + ".mov"
        let longEDL = RoughCutBuilder.exportEDL(from: hostileRecord, timebase: .fps30, mediaFilename: longName)
        let clipNameLine = try XCTUnwrap(longEDL.split(separator: "\n").first { $0.hasPrefix("* FROM CLIP NAME: ") })
        XCTAssertTrue(clipNameLine.hasSuffix(".mov"))
        XCTAssertLessThanOrEqual(clipNameLine.count, "* FROM CLIP NAME: ".count + 120)

        // Fallback when title is empty/punctuation-only produces non-empty placeholder
        let blankTitle = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "   ///   ",
            createdAt: Date(),
            durationSeconds: 3.0,
            targetWPM: 150,
            wordTimings: [WordTimingSample(wordIndex: 0, text: "Hi", startSeconds: 0.2, endSeconds: 0.8, passIndex: 0)],
            markers: []
        )
        XCTAssertEqual(RoughCutBuilder.resolveSafeMediaFilename(record: blankTitle), "dante-take-Source.mov")

        // Unicode noncharacters (U+FFFE/U+FFFF) in OBS filename and control/bidi-only title sanitize cleanly
        let noncharRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "\u{0007}\u{202E}\u{2028}\u{2029}",
            createdAt: Date(),
            durationSeconds: 4.0,
            targetWPM: 150,
            wordTimings: [WordTimingSample(wordIndex: 0, text: "Clean", startSeconds: 0.5, endSeconds: 1.5, passIndex: 0)],
            markers: [],
            obsOutputFilename: "\u{FFFE}\u{FFFF}"
        )
        let noncharXML = RoughCutBuilder.exportFCPXML(from: noncharRecord, timebase: .fps30)
        let noncharDOM = try FCPXMLDOMValidator.parse(xml: noncharXML)
        try noncharDOM.assertValidRoughCut(expectedTimebase: .fps30, expectDisabledRetakes: false)
        XCTAssertTrue(noncharXML.contains("name=\"Untitled Take — Rough Cut\""))
        XCTAssertFalse(noncharXML.contains("%EF%BF%BE"))
        XCTAssertFalse(noncharXML.contains("%EF%BF%BF"))
        let noncharEDL = RoughCutBuilder.exportEDL(from: noncharRecord, timebase: .fps30)
        let noncharClipLine = try XCTUnwrap(noncharEDL.split(separator: "\n").first { $0.hasPrefix("* FROM CLIP NAME: ") })
        XCTAssertTrue(noncharClipLine.hasSuffix("dante-take-Source.mov"))
    }

    func testDuplicateMarkerUUIDsAndZeroWordNaNMarkerNeverCrashFCPXMLOrEDL() throws {
        let sharedID = UUID()
        let duplicateMarkerRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Duplicate Marker IDs",
            createdAt: Date(),
            durationSeconds: 10.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Start", startSeconds: 1.0, endSeconds: 2.0, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "Middle", startSeconds: 2.1, endSeconds: 3.1, passIndex: 0),
                WordTimingSample(wordIndex: 2, text: "Finish", startSeconds: 3.2, endSeconds: 4.2, passIndex: 0),
            ],
            markers: [
                // Two chapter markers sharing the exact same UUID on the same frame
                TakeMarker(id: sharedID, kind: .chapter, timestampSeconds: 1.5, label: "Chapter A", wordIndex: 0),
                TakeMarker(id: sharedID, kind: .chapter, timestampSeconds: 1.5, label: "Chapter B", wordIndex: 0),
                // Same UUID again on a different frame in the same clip
                TakeMarker(id: sharedID, kind: .chapter, timestampSeconds: 3.5, label: "Chapter C", wordIndex: 2),
                // Non-finite timestamp marker must be safely ignored
                TakeMarker(kind: .manual, timestampSeconds: .nan, label: "Corrupt NaN", wordIndex: 0),
            ]
        )

        let xml = RoughCutBuilder.exportFCPXML(from: duplicateMarkerRecord, timebase: .fps30)
        let dom = try FCPXMLDOMValidator.parse(xml: xml)
        try dom.assertValidRoughCut(expectedTimebase: .fps30, expectDisabledRetakes: false)

        let clip = try XCTUnwrap(dom.primaryClips.first)
        let chapterMarkers = clip.children.filter { $0.name == "chapter-marker" }
        XCTAssertEqual(chapterMarkers.count, 2, "Duplicate chapter markers at same frame must collapse to one per frame")

        let edl = RoughCutBuilder.exportEDL(from: duplicateMarkerRecord, timebase: .fps30)
        XCTAssertFalse(parseEDLEvents(edl).isEmpty)

        // Zero-word record with a decoded NaN marker timestamp (simulating corrupt sidecar JSON)
        // must not crash NLEMarkerExporter fallback and must omit the corrupt NaN marker.
        let corruptMarkerJSON = Data(
            """
            {"id":"\(UUID().uuidString)","kind":"manual","timestampSeconds":"NaN","label":"Bad Timestamp","wordIndex":0}
            """.utf8
        )
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Inf",
            negativeInfinity: "-Inf",
            nan: "NaN"
        )
        let decodedNaNMarker = try decoder.decode(TakeMarker.self, from: corruptMarkerJSON)
        XCTAssertTrue(decodedNaNMarker.timestampSeconds.isNaN)

        let zeroWordNaNRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "NaN Marker Fallback",
            createdAt: Date(),
            durationSeconds: 5.0,
            targetWPM: 150,
            wordTimings: [],
            markers: [
                decodedNaNMarker,
                TakeMarker(kind: .chapter, timestampSeconds: 1.0, label: "Valid Marker", wordIndex: 0),
            ]
        )
        let fallbackXML = RoughCutBuilder.exportFCPXML(from: zeroWordNaNRecord, timebase: .fps30)
        let fallbackDOM = try FCPXMLDOMValidator.parse(xml: fallbackXML)
        XCTAssertEqual(fallbackDOM.root?.name, "fcpxml")
        XCTAssertTrue(fallbackXML.contains("Valid Marker"))
        XCTAssertFalse(fallbackXML.contains("Bad Timestamp"))
    }

    func testSidecarPersistenceRejectsSymlinksDirectoriesOversizedFilesAndPrunesStaleTempExports() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteRoughCutSec-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let persistence = TakeSidecarPersistence(directoryURL: tempDir)
        let targetFile = tempDir.appendingPathComponent("real-target.json")
        try Data("{}".utf8).write(to: targetFile)
        let symlinkURL = persistence.fileURL(for: "symlink-key")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetFile)

        XCTAssertFalse(persistence.exists(for: "symlink-key"))
        XCTAssertNil(persistence.load(for: "symlink-key"))

        // Directory at sidecar path must fail closed
        let dirKeyURL = persistence.fileURL(for: "dir-key")
        try FileManager.default.createDirectory(at: dirKeyURL, withIntermediateDirectories: true)
        XCTAssertFalse(persistence.exists(for: "dir-key"))
        XCTAssertNil(persistence.load(for: "dir-key"))

        // Sidecar exceeding 16 MB limit must fail closed
        let oversizedURL = persistence.fileURL(for: "oversized-key")
        FileManager.default.createFile(atPath: oversizedURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: oversizedURL)
        try handle.truncate(atOffset: UInt64(16 * 1024 * 1024 + 16))
        try handle.close()
        XCTAssertFalse(persistence.exists(for: "oversized-key"))
        XCTAssertNil(persistence.load(for: "oversized-key"))

        // Temporary rough-cut export writes into isolated per-test root with 0o700/0o600 permissions and prunes cleanly
        let isolatedExportRoot = tempDir.appendingPathComponent("TempExports", isDirectory: true)
        let record = makeHybridTestRecord()
        let exportedURL = try XCTUnwrap(
            persistence.writeTemporaryExport(
                record: record,
                format: .roughCutFCPXMLKeepRetakes,
                rootDirectory: isolatedExportRoot
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportedURL.path))
        XCTAssertTrue(exportedURL.lastPathComponent.hasSuffix("-RoughCut-WithRetakes.fcpxml"))

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: exportedURL.deletingLastPathComponent().path)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: exportedURL.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        TakeSidecarPersistence.pruneStaleTemporaryExports(
            olderThan: 0,
            now: Date().addingTimeInterval(60),
            in: isolatedExportRoot
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportedURL.path))
    }

    // MARK: - Store Caching & Constrained-Width macOS UI Hosting

    @MainActor
    func testTakeHistoryStoreRoughCutCacheAndConstrainedUIHosting() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteRoughCutHistory-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = TakeHistoryPersistence(baseDirectoryURL: tempDir)
        let store = TakeHistoryStore(persistence: persistence, pruneOrphansOnLaunch: false)
        let record = makeHybridTestRecord()
        let summary = TakeSummary(
            durationSeconds: record.durationSeconds,
            averageWPM: 150,
            targetWPM: 150,
            spokenWordsCompleted: 6,
            totalSpokenWords: 6,
            completionRatio: 1.0,
            retakeCount: 1,
            longestPauseSeconds: 2.5
        )

        let saved = store.saveTake(record: record, summary: summary, scriptID: nil, obsAnchored: false)
        XCTAssertNotNil(saved)
        XCTAssertNotNil(store.roughCutSummary(for: record.id))
        XCTAssertTrue(store.roughCutSummary(for: record.id)?.hasCuts == true)

        // Reload clears in-memory cache; background hydration repopulates it deterministically
        store.reloadFromDisk()
        XCTAssertNil(store.roughCutSummary(for: record.id))
        let entry = try XCTUnwrap(store.entries.first)
        store.hydrateRoughCutSummaryIfNeeded(for: entry)
        store.flushBackgroundIO()
        for _ in 0..<40 where store.roughCutSummary(for: record.id) == nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(store.roughCutSummary(for: record.id)?.hasCuts, true)

        // Missing/corrupt sidecar discovered during hydration marks missingSidecarIDs without retrying forever
        let corruptRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Corrupt Sidecar Take",
            createdAt: Date(),
            durationSeconds: 10.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Hello", startSeconds: 1.0, endSeconds: 2.0, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "world", startSeconds: 4.0, endSeconds: 5.0, passIndex: 0),
            ],
            markers: []
        )
        _ = store.saveTake(record: corruptRecord, summary: summary, scriptID: nil, obsAnchored: false)
        store.reloadFromDisk()
        let corruptSidecarURL = persistence.sidecarPersistence.fileURL(
            for: PersistedTakeEntry.canonicalSidecarKey(for: corruptRecord.id)
        )
        try Data("not-valid-json".utf8).write(to: corruptSidecarURL)
        let corruptEntry = try XCTUnwrap(store.entries.first(where: { $0.id == corruptRecord.id }))
        store.hydrateRoughCutSummaryIfNeeded(for: corruptEntry)
        store.flushBackgroundIO()
        for _ in 0..<40 where !store.missingSidecarIDs.contains(corruptRecord.id) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(store.missingSidecarIDs.contains(corruptRecord.id))
        XCTAssertNil(store.roughCutSummary(for: corruptRecord.id))

        // Constrained-width NSHostingView layout smoke check (310pt notch -> 278pt inner width & 396pt history popover)
        let palette = DantePalette(colorScheme: .dark)
        let summaryHost = NSHostingView(
            rootView: StudioTakeSummaryView(
                summary: summary,
                takeRecord: record,
                palette: palette,
                isSavedToHistory: true,
                compact: true
            )
            .frame(width: 278)
        )
        summaryHost.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(summaryHost.fittingSize.width, 278)
        XCTAssertGreaterThan(summaryHost.fittingSize.height, 40)
        XCTAssertLessThanOrEqual(summaryHost.fittingSize.height, 144)

        let suiteName = "RoughCutBuilderTests.UI.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)
        defer { defaults?.removePersistentDomain(forName: suiteName) }
        let isolatedSettings = NotchSettings(defaults: defaults ?? .standard, notifyServices: false)
        let historyHost = NSHostingView(
            rootView: TakesHistoryView(
                store: store,
                settings: isolatedSettings,
                scriptID: nil,
                scriptTitle: "Test",
                onRequestExport: { _, _, _, _, _ in }
            )
        )
        historyHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(historyHost.fittingSize.width, 300)

        // Delete evicts cache
        store.deleteTake(id: record.id)
        XCTAssertNil(store.roughCutSummary(for: record.id))
    }

    @MainActor
    func testCustomRoughCutOptionsEndToEndSettingsAndStoreInvalidation() async throws {
        let suiteName = "RoughCutBuilderTests.Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertTrue(settings.roughCutOptions.hasDefaultTiming)
        XCTAssertEqual(settings.roughCutMinSilenceSeconds, RoughCutOptions.defaultMinSilenceSeconds, accuracy: 0.0001)
        XCTAssertEqual(settings.roughCutPrePadSeconds, RoughCutOptions.defaultPrePadSeconds, accuracy: 0.0001)
        XCTAssertEqual(settings.roughCutPostPadSeconds, RoughCutOptions.defaultPostPadSeconds, accuracy: 0.0001)

        // Custom values persist across reloads and clamp hostile inputs safely
        settings.roughCutMinSilenceSeconds = 0.6
        settings.roughCutPrePadSeconds = 0.06
        settings.roughCutPostPadSeconds = 0.24
        XCTAssertFalse(settings.roughCutOptions.hasDefaultTiming)

        let reloaded = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(reloaded.roughCutMinSilenceSeconds, 0.6, accuracy: 0.0001)
        XCTAssertEqual(reloaded.roughCutPrePadSeconds, 0.06, accuracy: 0.0001)
        XCTAssertEqual(reloaded.roughCutPostPadSeconds, 0.24, accuracy: 0.0001)

        reloaded.roughCutMinSilenceSeconds = .nan
        reloaded.roughCutPrePadSeconds = -5.0
        reloaded.roughCutPostPadSeconds = 99.0
        XCTAssertEqual(reloaded.roughCutMinSilenceSeconds, RoughCutOptions.defaultMinSilenceSeconds, accuracy: 0.0001)
        XCTAssertEqual(reloaded.roughCutPrePadSeconds, RoughCutOptions.padRange.lowerBound, accuracy: 0.0001)
        XCTAssertEqual(reloaded.roughCutPostPadSeconds, RoughCutOptions.padRange.upperBound, accuracy: 0.0001)

        // Clamped values must persist to UserDefaults across reloads
        let postClampReloaded = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(postClampReloaded.roughCutMinSilenceSeconds, RoughCutOptions.defaultMinSilenceSeconds, accuracy: 0.0001)
        XCTAssertEqual(postClampReloaded.roughCutPrePadSeconds, RoughCutOptions.padRange.lowerBound, accuracy: 0.0001)
        XCTAssertEqual(postClampReloaded.roughCutPostPadSeconds, RoughCutOptions.padRange.upperBound, accuracy: 0.0001)

        reloaded.resetRoughCutDefaults()
        XCTAssertTrue(reloaded.roughCutOptions.hasDefaultTiming)

        // Store invalidates and rehydrates cached RoughCutSummary when active options change
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteRoughCutCustomOpts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = TakeHistoryStore(
            persistence: TakeHistoryPersistence(baseDirectoryURL: tempDir),
            pruneOrphansOnLaunch: false
        )

        // Record with a 0.9s silence gap (cut at 0.5s threshold, kept at 1.5s threshold)
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Custom Threshold Take",
            createdAt: Date(timeIntervalSince1970: 1_760_000_300),
            durationSeconds: 6.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "First", startSeconds: 0.2, endSeconds: 1.0, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "Second", startSeconds: 1.9, endSeconds: 2.8, passIndex: 0),
                WordTimingSample(wordIndex: 2, text: "Third", startSeconds: 5.0, endSeconds: 5.8, passIndex: 0),
            ],
            markers: []
        )
        let summary = TakeSummary(
            durationSeconds: 6.0,
            averageWPM: 150,
            targetWPM: 150,
            spokenWordsCompleted: 3,
            totalSpokenWords: 3,
            completionRatio: 1.0,
            retakeCount: 0,
            longestPauseSeconds: 2.2
        )

        let tightOptions = RoughCutOptions(minSilenceToCutSeconds: 0.5, prePadSeconds: 0.05, postPadSeconds: 0.05)
        let relaxedOptions = RoughCutOptions(minSilenceToCutSeconds: 1.5, prePadSeconds: 0.12, postPadSeconds: 0.18)

        _ = store.saveTake(
            record: record,
            summary: summary,
            scriptID: nil,
            obsAnchored: false,
            roughCutOptions: tightOptions
        )
        let tightSummary = try XCTUnwrap(store.roughCutSummary(for: record.id, options: tightOptions))
        XCTAssertEqual(tightSummary.keptClipCount, 3)
        XCTAssertNil(store.roughCutSummary(for: record.id, options: relaxedOptions))

        let entry = try XCTUnwrap(store.entries.first)
        store.hydrateRoughCutSummaryIfNeeded(for: entry, options: relaxedOptions)
        store.flushBackgroundIO()
        for _ in 0..<40 where store.roughCutSummary(for: record.id, options: relaxedOptions) == nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
        let relaxedSummary = try XCTUnwrap(store.roughCutSummary(for: record.id, options: relaxedOptions))
        XCTAssertEqual(relaxedSummary.keptClipCount, 2)
        XCTAssertGreaterThan(tightSummary.silenceSecondsRemoved, relaxedSummary.silenceSecondsRemoved)

        // Resetting NotchSettings restores default Rough Cut timing
        reloaded.roughCutMinSilenceSeconds = 2.4
        reloaded.resetToDefaults()
        XCTAssertTrue(reloaded.roughCutOptions.hasDefaultTiming)
    }

    func testNLEGoldenInteroperabilityFixturesFCPResolvePremiere() throws {
        // Realistic studio take: 1.6s lead-in, stumbled intro retake, 0.8s natural breath, 2.4s dead air, OBS filename
        let fixture = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Episode 14 — Auto Rough Cut",
            createdAt: Date(timeIntervalSince1970: 1_760_001_000),
            durationSeconds: 18.0,
            targetWPM: 155,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Hey", startSeconds: 1.6, endSeconds: 2.0, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "stumble", startSeconds: 2.0, endSeconds: 2.9, passIndex: 0),
                WordTimingSample(wordIndex: 0, text: "Hey", startSeconds: 3.5, endSeconds: 3.9, passIndex: 1),
                WordTimingSample(wordIndex: 1, text: "creators,", startSeconds: 3.9, endSeconds: 4.5, passIndex: 1),
                // 0.8s natural pause (kept at 1.2s default, cut at 0.5s tight threshold)
                WordTimingSample(wordIndex: 2, text: "today", startSeconds: 5.3, endSeconds: 5.9, passIndex: 1),
                WordTimingSample(wordIndex: 3, text: "we", startSeconds: 5.9, endSeconds: 6.4, passIndex: 1),
                // 2.4s dead air (cut at both 1.2s and 0.5s)
                WordTimingSample(wordIndex: 4, text: "ship", startSeconds: 8.8, endSeconds: 9.4, passIndex: 1),
                WordTimingSample(wordIndex: 5, text: "rough-cuts.", startSeconds: 9.4, endSeconds: 10.2, passIndex: 1),
            ],
            markers: [
                TakeMarker(kind: .chapter, timestampSeconds: 0.0, label: "Hook", wordIndex: 0),
                TakeMarker(kind: .retake, timestampSeconds: 3.2, label: "Retake Intro", wordIndex: 0),
                TakeMarker(kind: .stageCue, timestampSeconds: 5.5, label: "B-Roll: Timeline", wordIndex: 2),
                TakeMarker(kind: .manual, timestampSeconds: 9.0, label: "CTA Graphic", wordIndex: 4),
            ],
            obsOutputFilename: "2026-12-02_Studio-CamA.mov"
        )

        let allowedFCPXMLElements: Set<String> = [
            "fcpxml", "resources", "format", "asset", "media-rep",
            "library", "event", "project", "sequence", "spine",
            "asset-clip", "marker", "chapter-marker",
        ]

        // Flagship NLE timebases across Final Cut Pro, DaVinci Resolve, and Adobe Premiere Pro
        let flagshipTimebases: [VideoTimebase] = [
            .fps23_976, .fps24, .fps25, .fps29_97DF, .fps29_97NDF, .fps30, .fps59_94DF, .fps60,
        ]

        let defaultKeep = RoughCutOptions(keepRetakesAsDisabledClips: true)
        let tightClean = RoughCutOptions(minSilenceToCutSeconds: 0.5, prePadSeconds: 0.04, postPadSeconds: 0.06)

        for tb in flagshipTimebases {
            // 1. FCPXML v1.10 DTD header, grammar allowlist, B-lane disabled retakes & rational math
            let xml = RoughCutBuilder.exportFCPXML(from: fixture, options: defaultKeep, timebase: tb)
            XCTAssertTrue(xml.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE fcpxml>\n"))
            XCTAssertTrue(xml.contains("src=\"file:///2026-12-02_Studio-CamA.mov\""))
            let dom = try FCPXMLDOMValidator.parse(xml: xml)
            try dom.assertValidRoughCut(expectedTimebase: tb, expectDisabledRetakes: true)
            XCTAssertEqual(dom.primaryClips.count, 2, "Default 1.2s threshold must keep 0.8s breath and cut 2.4s dead air at \(tb)")
            XCTAssertTrue(dom.allElementNames.isSubset(of: allowedFCPXMLElements), "Unexpected FCPXML element at \(tb)")

            // Tight 0.5s silence threshold splits across the 0.8s pause too (3 primary clips)
            let tightXML = RoughCutBuilder.exportFCPXML(from: fixture, options: tightClean, timebase: tb)
            let tightDOM = try FCPXMLDOMValidator.parse(xml: tightXML)
            try tightDOM.assertValidRoughCut(expectedTimebase: tb, expectDisabledRetakes: false)
            XCTAssertEqual(tightDOM.primaryClips.count, 3, "Tight 0.5s threshold must cut 0.8s pause at \(tb)")

            // 2. DaVinci Resolve / Premiere Pro CMX 3600 EDL conformance
            let edl = RoughCutBuilder.exportEDL(from: fixture, options: .default, timebase: tb)
            let lines = edl.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            XCTAssertTrue(lines.first?.hasPrefix("TITLE: ") == true)
            XCTAssertEqual(lines[1], tb.isDropFrame ? "FCM: DROP FRAME" : "FCM: NON-DROP FRAME")
            XCTAssertTrue(edl.contains("* FROM CLIP NAME: 2026-12-02_Studio-CamA.mov"))

            let events = parseEDLEvents(edl)
            XCTAssertEqual(events.count, 2, "Expected 2 EDL events for default 1.2s threshold at \(tb)")
            var expectedRecFrame = 0
            for (idx, event) in events.enumerated() {
                XCTAssertEqual(event.number, String(format: "%03d", idx + 1))
                XCTAssertEqual(event.reel, "AX")
                XCTAssertEqual(event.track, "AA/V")
                XCTAssertEqual(event.editType, "C")
                let srcIn = try XCTUnwrap(Self.parseSMPTE(event.srcIn, timebase: tb))
                let srcOut = try XCTUnwrap(Self.parseSMPTE(event.srcOut, timebase: tb))
                let recIn = try XCTUnwrap(Self.parseSMPTE(event.recIn, timebase: tb))
                let recOut = try XCTUnwrap(Self.parseSMPTE(event.recOut, timebase: tb))
                XCTAssertEqual(recIn, expectedRecFrame, "Non-contiguous EDL record-in at \(tb)")
                XCTAssertEqual(srcOut - srcIn, recOut - recIn, "EDL source/record duration mismatch at \(tb)")
                expectedRecFrame = recOut
            }
        }
    }

    func testRoughCutEDL24HourRolloverMaintainsExactSourceRecordDurationParity() throws {
        // Silence cuts shift sourceStart ahead of recordStart; near 23:59:50 start timecode,
        // quantize() must cap frames using `maxFramesBelow24Hours - startFrames` so srcOut - srcIn == recOut - recIn.
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Midnight Rough Cut",
            createdAt: Date(timeIntervalSince1970: 1_760_002_000),
            durationSeconds: 20.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "First", startSeconds: 2.0, endSeconds: 4.0, passIndex: 0),
                // 3.0s silence cut
                WordTimingSample(wordIndex: 1, text: "Second", startSeconds: 7.0, endSeconds: 12.0, passIndex: 0),
                // 3.0s silence cut -> clip 3 crosses 24h boundary when startTC is 23:59:50:00
                WordTimingSample(wordIndex: 2, text: "Third", startSeconds: 15.0, endSeconds: 19.0, passIndex: 0),
            ],
            markers: []
        )

        for (tb, startSMPTE) in [(VideoTimebase.fps30, "23:59:50:00"), (VideoTimebase.fps29_97DF, "23:59:50;00")] {
            let startConfig = try XCTUnwrap(ExportTimecodeConfig.parse(smpte: startSMPTE, timebase: tb))
            let edl = RoughCutBuilder.exportEDL(
                from: record,
                options: .default,
                timebase: tb,
                startTimecodeSeconds: startConfig.startTimecodeSeconds
            )
            let events = parseEDLEvents(edl)
            XCTAssertFalse(events.isEmpty, "Expected clips before 24h boundary at \(tb)")
            var expectedRecFrame = Int(startConfig.startFrameOffset)
            for event in events {
                let srcIn = try XCTUnwrap(Self.parseSMPTE(event.srcIn, timebase: tb))
                let srcOut = try XCTUnwrap(Self.parseSMPTE(event.srcOut, timebase: tb))
                let recIn = try XCTUnwrap(Self.parseSMPTE(event.recIn, timebase: tb))
                let recOut = try XCTUnwrap(Self.parseSMPTE(event.recOut, timebase: tb))
                XCTAssertEqual(recIn, expectedRecFrame, "Contiguous record-in broken near 24h rollover at \(tb)")
                XCTAssertGreaterThan(srcOut, srcIn)
                XCTAssertEqual(
                    srcOut - srcIn,
                    recOut - recIn,
                    "24h rollover EDL clip violated srcOut - srcIn == recOut - recIn at \(tb): \(event)"
                )
                expectedRecFrame = recOut
            }
        }
    }

    // MARK: - Test Fixtures & Independent Non-Tautological Validators

    private func makeHybridTestRecord() -> TakeTranscriptRecord {
        TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Studio Rough Cut",
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            durationSeconds: 16.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Welcome", startSeconds: 1.8, endSeconds: 2.4, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "creators.", startSeconds: 2.4, endSeconds: 3.0, passIndex: 0),
                WordTimingSample(wordIndex: 2, text: "Stumble", startSeconds: 3.3, endSeconds: 4.4, passIndex: 0),
                WordTimingSample(wordIndex: 2, text: "Clean", startSeconds: 5.0, endSeconds: 5.6, passIndex: 1),
                WordTimingSample(wordIndex: 3, text: "line.", startSeconds: 5.6, endSeconds: 6.2, passIndex: 1),
                WordTimingSample(wordIndex: 4, text: "After", startSeconds: 9.2, endSeconds: 9.8, passIndex: 1),
                WordTimingSample(wordIndex: 5, text: "pause.", startSeconds: 9.8, endSeconds: 10.6, passIndex: 1),
            ],
            markers: [
                TakeMarker(kind: .goodTakeStart, timestampSeconds: 0.0, label: "OBS Record Start", wordIndex: 0),
                TakeMarker(kind: .chapter, timestampSeconds: 0.0, label: "Intro", wordIndex: 0),
                TakeMarker(kind: .retake, timestampSeconds: 4.6, label: "Retake from \"Clean\"", wordIndex: 2),
                TakeMarker(kind: .stageCue, timestampSeconds: 9.5, label: "B-Roll: Timeline", wordIndex: 4),
            ],
            obsOutputFilename: "2026-12-02_studio.mov"
        )
    }

    private struct ParsedEDLEvent {
        let number: String
        let reel: String
        let track: String
        let editType: String
        let srcIn: String
        let srcOut: String
        let recIn: String
        let recOut: String
    }

    private func parseEDLEvents(_ edl: String) -> [ParsedEDLEvent] {
        var events: [ParsedEDLEvent] = []
        for rawLine in edl.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if line.hasPrefix("TITLE:") || line.hasPrefix("FCM:") || line.hasPrefix("*") || line.hasPrefix(" |") {
                continue
            }
            let tokens = line.split(whereSeparator: { $0 == " " }).map(String.init)
            if tokens.count >= 8 {
                events.append(ParsedEDLEvent(
                    number: tokens[0],
                    reel: tokens[1],
                    track: tokens[2],
                    editType: tokens[3],
                    srcIn: tokens[4],
                    srcOut: tokens[5],
                    recIn: tokens[6],
                    recOut: tokens[7]
                ))
            }
        }
        return events
    }

    /// Independent inverse SMPTE ST 12-1 timecode decoder (non-tautological verification).
    private static func parseSMPTE(_ tc: String, timebase: VideoTimebase) -> Int? {
        let expectedSep: Character = timebase.isDropFrame ? ";" : ":"
        guard tc.count == 11 else { return nil }
        let chars = Array(tc)
        guard chars[2] == ":", chars[5] == ":", chars[8] == expectedSep else { return nil }
        guard let hh = Int(String(chars[0...1])),
              let mm = Int(String(chars[3...4])),
              let ss = Int(String(chars[6...7])),
              let ff = Int(String(chars[9...10])) else {
            return nil
        }
        let fps = timebase.nominalIntegerFPS
        guard (0..<24).contains(hh), (0..<60).contains(mm), (0..<60).contains(ss), (0..<fps).contains(ff) else {
            return nil
        }

        if !timebase.isDropFrame {
            return ((hh * 3600 + mm * 60 + ss) * fps) + ff
        }

        let dropFrames = (timebase == .fps59_94DF) ? 4 : 2
        // Reject illegal dropped frame labels (e.g. 00:01:00;00 or ;01 at 29.97 DF)
        if ss == 0 && (mm % 10 != 0) && ff < dropFrames {
            return nil
        }
        let totalMinutes = hh * 60 + mm
        let droppedCount = dropFrames * (totalMinutes - (totalMinutes / 10))
        return ((hh * 3600 + mm * 60 + ss) * fps) + ff - droppedCount
    }
}

// MARK: - Independent FCPXML v1.10 DOM, DTD-Order & Rational-Math Validator

private nonisolated struct RationalTime: Equatable, Hashable, Comparable {
    let num: Int64
    let den: Int64

    init(_ num: Int64, _ den: Int64) {
        let g = Self.gcd(abs(num), abs(den))
        self.num = num / g
        self.den = den / g
    }

    static func parse(_ text: String) -> RationalTime? {
        guard text.hasSuffix("s") else { return nil }
        let body = String(text.dropLast())
        if let slash = body.firstIndex(of: "/") {
            guard let n = Int64(body[..<slash]),
                  let d = Int64(body[body.index(after: slash)...]),
                  d > 0 else { return nil }
            return RationalTime(n, d)
        }
        guard let n = Int64(body) else { return nil }
        return RationalTime(n, 1)
    }

    static func + (lhs: RationalTime, rhs: RationalTime) -> RationalTime {
        RationalTime(lhs.num * rhs.den + rhs.num * lhs.den, lhs.den * rhs.den)
    }

    static func - (lhs: RationalTime, rhs: RationalTime) -> RationalTime {
        RationalTime(lhs.num * rhs.den - rhs.num * lhs.den, lhs.den * rhs.den)
    }

    static func < (lhs: RationalTime, rhs: RationalTime) -> Bool {
        lhs.num * rhs.den < rhs.num * lhs.den
    }

    private static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var x = a
        var y = b
        while y != 0 {
            let t = x % y
            x = y
            y = t
        }
        return max(1, x)
    }
}

private nonisolated final class XMLDOMNode {
    let name: String
    let attributes: [String: String]
    var children: [XMLDOMNode] = []

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }
}

private nonisolated final class FCPXMLDOMValidator: NSObject, XMLParserDelegate {
    private(set) var root: XMLDOMNode?
    private var stack: [XMLDOMNode] = []
    private var parseError: Error?

    static func parse(xml: String) throws -> FCPXMLDOMValidator {
        let delegate = FCPXMLDOMValidator()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        guard parser.parse(), delegate.parseError == nil, delegate.root != nil else {
            throw delegate.parseError ?? NSError(domain: "FCPXMLDOMValidator", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "XMLParser failed: \(parser.parserError?.localizedDescription ?? "unknown")"
            ])
        }
        return delegate
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        let node = XMLDOMNode(name: elementName, attributes: attributeDict)
        if let parent = stack.last {
            parent.children.append(node)
        } else {
            root = node
        }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        self.parseError = parseError
    }

    var primaryClips: [XMLDOMNode] {
        guard let spine = firstDescendant(named: "spine", from: root) else { return [] }
        return spine.children.filter { $0.name == "asset-clip" }
    }

    var allDisabledClips: [XMLDOMNode] {
        primaryClips.flatMap { clip in
            clip.children.filter { $0.name == "asset-clip" && $0.attributes["enabled"] == "0" }
        }
    }

    var allElementNames: Set<String> {
        var names = Set<String>()
        func walk(_ node: XMLDOMNode?) {
            guard let node else { return }
            names.insert(node.name)
            for child in node.children {
                walk(child)
            }
        }
        walk(root)
        return names
    }

    func assertValidRoughCut(expectedTimebase: VideoTimebase, expectDisabledRetakes: Bool) throws {
        let rootNode = try XCTUnwrap(root)
        XCTAssertEqual(rootNode.name, "fcpxml")
        XCTAssertEqual(rootNode.attributes["version"], "1.10")

        let resources = try XCTUnwrap(rootNode.children.first { $0.name == "resources" })
        let format = try XCTUnwrap(resources.children.first { $0.name == "format" })
        XCTAssertEqual(format.attributes["id"], "r1")
        XCTAssertEqual(format.attributes["frameDuration"], expectedTimebase.fcpxmlFrameDurationAttribute)

        let asset = try XCTUnwrap(resources.children.first { $0.name == "asset" })
        XCTAssertEqual(asset.attributes["id"], "r2")
        XCTAssertEqual(asset.attributes["format"], "r1")
        XCTAssertEqual(asset.attributes["hasVideo"], "1")
        XCTAssertEqual(asset.attributes["hasAudio"], "1")
        let assetDur = try XCTUnwrap(RationalTime.parse(asset.attributes["duration"] ?? ""))
        let mediaRep = try XCTUnwrap(asset.children.first { $0.name == "media-rep" })
        XCTAssertEqual(mediaRep.attributes["kind"], "original-media")
        XCTAssertTrue((mediaRep.attributes["src"] ?? "").hasPrefix("file:///"))

        let sequence = try XCTUnwrap(firstDescendant(named: "sequence", from: rootNode))
        XCTAssertEqual(sequence.attributes["format"], "r1")
        XCTAssertEqual(sequence.attributes["tcFormat"], expectedTimebase.isDropFrame ? "DF" : "NDF")
        let seqDur = try XCTUnwrap(RationalTime.parse(sequence.attributes["duration"] ?? ""))

        let clips = primaryClips
        XCTAssertFalse(clips.isEmpty)

        let oneFrame = RationalTime(expectedTimebase.frameDurationNumerator, expectedTimebase.frameDurationDenominator)
        var expectedOffset = RationalTime(0, 1)
        var globalLaneIntervals: [Int: [(RationalTime, RationalTime)]] = [:]

        for clip in clips {
            XCTAssertEqual(clip.attributes["ref"], "r2")
            let offset = try XCTUnwrap(RationalTime.parse(clip.attributes["offset"] ?? ""))
            let start = try XCTUnwrap(RationalTime.parse(clip.attributes["start"] ?? ""))
            let dur = try XCTUnwrap(RationalTime.parse(clip.attributes["duration"] ?? ""))
            let clipEnd = start + dur

            XCTAssertEqual(offset, expectedOffset, "Non-contiguous spine offset")
            XCTAssertGreaterThanOrEqual(dur, oneFrame, "Clip duration must be >= 1 frame")
            XCTAssertLessThanOrEqual(clipEnd, assetDur, "Clip exceeds asset duration")

            // Enforce FCPXML v1.10 DTD ordering: connected <asset-clip> MUST precede <marker>/<chapter-marker>
            var sawMarker = false
            var seenChapterStarts = Set<RationalTime>()

            for child in clip.children {
                if child.name == "asset-clip" {
                    XCTAssertFalse(sawMarker, "DTD order violation: connected <asset-clip> appeared after marker")
                    XCTAssertEqual(child.attributes["enabled"], "0")
                    let lane = try XCTUnwrap(Int(child.attributes["lane"] ?? ""))
                    XCTAssertGreaterThanOrEqual(lane, 1)
                    let childOffset = try XCTUnwrap(RationalTime.parse(child.attributes["offset"] ?? ""))
                    let childStart = try XCTUnwrap(RationalTime.parse(child.attributes["start"] ?? ""))
                    let childDur = try XCTUnwrap(RationalTime.parse(child.attributes["duration"] ?? ""))

                    // Parent-local coordinate check: [parent.start, parent.start + parent.duration)
                    XCTAssertGreaterThanOrEqual(childOffset, start, "Connected clip offset below parent start")
                    XCTAssertLessThan(childOffset, clipEnd, "Connected clip offset outside parent duration")
                    XCTAssertGreaterThanOrEqual(childDur, oneFrame)
                    XCTAssertLessThanOrEqual(childStart + childDur, assetDur, "Disabled clip exceeds asset duration")

                    // Global lane non-overlap check across entire sequence spine
                    let seqStart = offset + (childOffset - start)
                    let seqEnd = seqStart + childDur
                    for existing in globalLaneIntervals[lane, default: []] {
                        let overlaps = seqStart < existing.1 && existing.0 < seqEnd
                        XCTAssertFalse(overlaps, "Overlapping disabled clips on lane \(lane)")
                    }
                    globalLaneIntervals[lane, default: []].append((seqStart, seqEnd))
                } else if child.name == "marker" || child.name == "chapter-marker" {
                    sawMarker = true
                    let mStart = try XCTUnwrap(RationalTime.parse(child.attributes["start"] ?? ""))
                    let mDur = try XCTUnwrap(RationalTime.parse(child.attributes["duration"] ?? ""))
                    XCTAssertGreaterThanOrEqual(mStart, start, "Marker start before parent clip start")
                    XCTAssertLessThan(mStart, clipEnd, "Marker start at/beyond parent clip end")
                    XCTAssertLessThanOrEqual(mStart + mDur, clipEnd, "Marker duration exceeds parent clip end")
                    if child.name == "chapter-marker" {
                        XCTAssertEqual(child.attributes["posterOffset"], "0s")
                        XCTAssertTrue(seenChapterStarts.insert(mStart).inserted, "Duplicate chapter-marker at same frame")
                    }
                }
            }

            expectedOffset = expectedOffset + dur
        }

        XCTAssertEqual(expectedOffset, seqDur, "Sequence duration must equal exact sum of spine clip durations")
        if expectDisabledRetakes {
            XCTAssertFalse(allDisabledClips.isEmpty)
        } else {
            XCTAssertTrue(allDisabledClips.isEmpty)
        }
    }

    private func firstDescendant(named target: String, from node: XMLDOMNode?) -> XMLDOMNode? {
        guard let node else { return nil }
        if node.name == target { return node }
        for child in node.children {
            if let found = firstDescendant(named: target, from: child) {
                return found
            }
        }
        return nil
    }
}
