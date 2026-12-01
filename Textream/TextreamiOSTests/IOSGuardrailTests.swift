//
//  IOSGuardrailTests.swift
//  TextreamiOSTests
//
//  Cross-platform query performance, speed budgets, and end-to-end shared-core
//  integration guardrails for iOS / iPadOS.
//

import CoreGraphics
import Foundation
import Testing
@testable import TextreamiOS

struct IOSGuardrailTests {

    @Test
    func scriptLibraryFilteredPerformanceAndSemanticParityOnIOS() {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let body = Array(repeating: "creator teleprompter lens delivery", count: 20).joined(separator: " ")
        var scripts: [DanteScript] = (0..<300).map { i in
            let tag = i % 30 == 0 ? " ios-hit-\(i)" : ""
            return DanteScript(
                title: "iOS Script \(i)",
                pages: ["Page one \(body)", "Page two \(body)\(tag)"],
                presetID: .shortsReels,
                targetWPM: 165,
                isPinned: i % 60 == 0,
                createdAt: baseDate.addingTimeInterval(Double(i)),
                updatedAt: baseDate.addingTimeInterval(Double(i * 5))
            )
        }
        let crossPageScript = DanteScript(
            title: "",
            pages: ["Untitled opener", "BoundaryAlpha", "BoundaryBeta"],
            presetID: .shortsReels,
            targetWPM: 165,
            isPinned: true,
            createdAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(9_999)
        )
        scripts.append(crossPageScript)

        // Warm up ICU/Foundation tables before measuring
        _ = ScriptLibraryPersistence.filtered(scripts, query: "ios-hit-")

        let start = CFAbsoluteTimeGetCurrent()
        let hits = ScriptLibraryPersistence.filtered(scripts, query: "IOS-HIT-")
        let misses = ScriptLibraryPersistence.filtered(scripts, query: "no-match-anywhere-999")
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        #expect(hits.count == 10)
        #expect(hits.first?.isPinned == true)
        #expect(misses.isEmpty)

        // Verify multiline cross-page query and untitled displayTitle fallback parity on iOS
        let multilineHits = ScriptLibraryPersistence.filtered(scripts, query: "BoundaryAlpha\n\nBoundaryBeta")
        #expect(multilineHits.map(\.id) == [crossPageScript.id])
        let untitledHits = ScriptLibraryPersistence.filtered(scripts, query: "Untitled opener")
        #expect(untitledHits.map(\.id) == [crossPageScript.id])

        #if DEBUG
        let queryBudget = 0.55
        #else
        let queryBudget = 0.20
        #endif
        #expect(elapsed < queryBudget)
    }

    @Test
    func promptMatcherAndSmartTextFitMeetMobileLatencyBudgets() {
        let vocab = [
            "welcome", "creators", "studio", "teleprompter", "camera", "lens", "natural",
            "delivery", "pacing", "section", "narrative", "audience", "framing", "smooth",
            "clarity", "rehearsal", "chapter", "audio", "timeline", "lighting", "focus",
            "monologue", "cadence", "broadcast", "editorial", "keynote", "producer",
            "capture", "horizon"
        ]
        let prose = (0..<3_000).map { i -> String in
            let w = i % 15 == 0 ? "scene\(i / 15)\(vocab[(i * 5) % vocab.count])" : vocab[(i * 11 + 3) % vocab.count]
            return i % 15 == 14 ? "\(w)." : w
        }.joined(separator: " ")

        let script = PromptScript(prose)
        var matcher = PromptMatcher(source: script, smartRetakeEnabled: true)

        let spoken = Array(script.words.filter { !$0.isAnnotation }.prefix(25))
        var transcript = ""
        let matchStart = CFAbsoluteTimeGetCurrent()
        for w in spoken {
            transcript += transcript.isEmpty ? w.text : " \(w.text)"
            _ = matcher.match(transcript: transcript)
        }
        let matchElapsed = CFAbsoluteTimeGetCurrent() - matchStart

        #expect(matcher.recognizedCharacterCount >= spoken[18].characterRange.lowerBound)
        #if DEBUG
        let matchBudget = 1.50
        let fitBudget = 0.60
        #else
        let matchBudget = 0.50
        let fitBudget = 0.25
        #endif
        #expect(matchElapsed < matchBudget)

        var fitConfig = SmartTextFitConfiguration.defaultForIOS(isTablet: false)
        fitConfig.isEnabled = true
        fitConfig.autoFit = true
        let fitStart = CFAbsoluteTimeGetCurrent()
        let result = SmartTextFitEngine.resolve(
            script: prose,
            baseFontSize: 22,
            viewport: CGSize(width: 390, height: 844),
            configuration: fitConfig,
            bounds: SmartTextFitReadabilityBounds.ios(isTablet: false)
        )
        let fitElapsed = CFAbsoluteTimeGetCurrent() - fitStart

        #expect(result.fontSize >= SmartTextFitReadabilityBounds.ios(isTablet: false).minFontSize)
        #expect(fitElapsed < fitBudget)
    }

    @Test
    func endToEndScriptMergeTimelineAndCaptionExportOnIOS() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let local = [
            DanteScript(title: "Shorts Hook", pages: ["Welcome back creators! Look right into the lens."], updatedAt: now)
        ]
        let remote = [
            DanteScript(title: "Mac Bonus", pages: ["Synced from desktop studio."], updatedAt: now.addingTimeInterval(30))
        ]
        let merged = DanteScript.merge(local: local, remote: remote, now: now.addingTimeInterval(60))
        #expect(merged.count == 2)

        let prompt = PromptScript(local[0].combinedText)
        var recorder = TakeTimelineRecorder(script: prompt)
        recorder.markStart(at: 10.0)
        for (idx, word) in prompt.words.filter({ !$0.isAnnotation }).enumerated() {
            recorder.recordProgress(characterOffset: word.characterRange.upperBound, at: 10.4 + Double(idx) * 0.35)
        }
        let record = recorder.makeRecord(at: 14.0, scriptTitle: local[0].displayTitle, targetWPM: 165)
        let srt = CaptionExporter.exportSRT(from: record)
        let vtt = CaptionExporter.exportVTT(from: record)

        #expect(srt.contains("Welcome"))
        #expect(vtt.hasPrefix("WEBVTT\n\n"))
    }
}
