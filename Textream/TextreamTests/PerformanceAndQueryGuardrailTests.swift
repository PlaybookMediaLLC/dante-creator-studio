//
//  PerformanceAndQueryGuardrailTests.swift
//  TextreamTests
//
//  Deterministic query-performance, algorithmic-scaling, and hot-path speed
//  guardrails protecting ScriptLibrary search, LWW sync merge, TakeHistory
//  persistence & O(1) indexed lookups, PromptMatcher real-time tracking,
//  SmartTextFitEngine layout solving, and TakeExporters throughput.
//

import CoreGraphics
import DanteSynthesisKit
import Foundation
import Observation
import XCTest
@testable import Textream

final class PerformanceAndQueryGuardrailTests: XCTestCase {

    // MARK: - Helpers

    private func makeLibrary(count: Int, wordsPerPage: Int = 80, pagesPerScript: Int = 3) -> [DanteScript] {
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let filler = (0..<wordsPerPage).map { "studio\($0 % 17)" }.joined(separator: " ")
        return (0..<count).map { index in
            let needle = (index % 25 == 0) ? " keynote-guardrail-hit-\(index)" : ""
            let pages = (0..<pagesPerScript).map { page in
                page == pagesPerScript - 1
                    ? "Page \(page + 1) intro \(filler)\(needle)"
                    : "Page \(page + 1) body \(filler)"
            }
            return DanteScript(
                title: "Episode \(index) Studio Notes",
                pages: pages,
                presetID: .youtubeStudio,
                targetWPM: 150,
                isPinned: index % 50 == 0,
                createdAt: baseDate.addingTimeInterval(Double(index)),
                updatedAt: baseDate.addingTimeInterval(Double(index * 10))
            )
        }
    }

    private func referenceFiltered(_ scripts: [DanteScript], query: String) -> [DanteScript] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ScriptLibraryPersistence.sorted(scripts) }
        return ScriptLibraryPersistence.sorted(scripts).filter { script in
            script.displayTitle.localizedCaseInsensitiveContains(trimmed)
                || script.combinedText.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// Generates lexically varied prose without short modular cycles so `PromptMatcher`
    /// exercises realistic vocabulary lookups and advances cleanly across spoken partials.
    private func makeLongProse(wordCount: Int) -> String {
        let vocab = [
            "welcome", "creators", "studio", "teleprompter", "camera", "lens", "natural",
            "delivery", "pacing", "section", "narrative", "audience", "framing", "smooth",
            "clarity", "rehearsal", "chapter", "audio", "timeline", "lighting", "focus",
            "monologue", "cadence", "broadcast", "editorial", "keynote", "producer",
            "capture", "horizon"
        ] // 29 words (prime)
        let modifiers = [
            "amber", "brisk", "cobalt", "direct", "earnest", "fluent", "golden",
            "honest", "lucid", "modern", "nimble", "polished", "quiet", "radiant",
            "steady", "tactile", "upbeat", "vivid", "warm", "zenith", "crisp",
            "balanced", "dynamic"
        ] // 23 words (prime)
        var words: [String] = []
        words.reserveCapacity(wordCount)
        for i in 0..<wordCount {
            var token: String
            if i % 14 == 0 {
                // Distinct per-sentence topic anchor prevents false refrain ties across paragraphs
                let sentenceIdx = i / 14
                token = "\(modifiers[sentenceIdx % modifiers.count])\(vocab[(sentenceIdx * 5) % vocab.count])"
            } else if i % 5 == 0 {
                token = modifiers[(i * 7 + 2) % modifiers.count]
            } else {
                token = vocab[(i * 11 + 3) % vocab.count]
            }
            if i % 14 == 13 {
                token += "."
            }
            if i % 70 == 69 {
                token += "\n\n"
            }
            words.append(token)
        }
        return words.joined(separator: " ")
    }

    // MARK: - 1. Script Library Query Correctness, Speed & Linear Scaling

    func testScriptLibraryFilteredMatchesReferenceSemanticsAcrossEdgeCases() {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let scripts = [
            DanteScript(title: "Alpha Launch", pages: ["First page", "Second page"], isPinned: false, updatedAt: base.addingTimeInterval(10)),
            DanteScript(title: "Alpha Tie", pages: ["Shared tie body"], isPinned: false, createdAt: base, updatedAt: base.addingTimeInterval(10)),
            DanteScript(title: "Alpha Tie Two", pages: ["Shared tie body"], isPinned: false, createdAt: base, updatedAt: base.addingTimeInterval(10)),
            DanteScript(title: "Beta Notes", pages: ["Line one\n\nLine two", "Final cue"], isPinned: true, updatedAt: base.addingTimeInterval(5)),
            DanteScript(title: "", pages: ["Untitled hook body", "CrossBoundaryEnd", "CrossBoundaryStart"], isPinned: false, updatedAt: base.addingTimeInterval(20)),
            DanteScript(title: "Gamma", pages: ["Completely unrelated text"], isPinned: false, updatedAt: base.addingTimeInterval(30))
        ]

        let queries = [
            "",
            "   ",
            "alpha",
            "shared tie body",
            "SECOND PAGE",
            "Untitled hook",
            "CrossBoundaryEnd\n\nCrossBoundaryStart",
            "Line one\rLine two",
            "nonexistent-query-token"
        ]

        for query in queries {
            let actual = ScriptLibraryPersistence.filtered(scripts, query: query)
            let expected = referenceFiltered(scripts, query: query)
            XCTAssertEqual(actual, expected, "Mismatch for query: \(query)")
        }
    }

    func testScriptLibraryQueryPerformanceAndLinearScalingAt500Scripts() {
        let small = makeLibrary(count: 100)
        let large = makeLibrary(count: 500)

        // Warm up caches/ICU tables on both sizes
        _ = ScriptLibraryPersistence.filtered(small, query: "keynote-guardrail-hit")
        _ = ScriptLibraryPersistence.filtered(large, query: "keynote-guardrail-hit")

        // Run the EXACT same (hit + miss) query pair on both 100-script and 500-script sets
        // so expected linear work ratio is strictly 5x.
        let smallStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<5 {
            let hits = ScriptLibraryPersistence.filtered(small, query: "keynote-guardrail-hit")
            let misses = ScriptLibraryPersistence.filtered(small, query: "guaranteed-miss-xyz-999")
            XCTAssertEqual(hits.count, 4)
            XCTAssertTrue(misses.isEmpty)
        }
        let smallElapsed = (CFAbsoluteTimeGetCurrent() - smallStart) / 5.0

        let largeStart = CFAbsoluteTimeGetCurrent()
        var largeHits: [DanteScript] = []
        for _ in 0..<5 {
            largeHits = ScriptLibraryPersistence.filtered(large, query: "keynote-guardrail-hit")
            let misses = ScriptLibraryPersistence.filtered(large, query: "guaranteed-miss-xyz-999")
            XCTAssertTrue(misses.isEmpty)
        }
        let largeElapsed = (CFAbsoluteTimeGetCurrent() - largeStart) / 5.0

        XCTAssertEqual(largeHits.count, 20)
        #if DEBUG
        let maxAbsoluteSeconds = 0.60
        #else
        let maxAbsoluteSeconds = 0.25
        #endif
        XCTAssertLessThan(largeElapsed, maxAbsoluteSeconds, "500-script library query regressed: \(largeElapsed * 1000)ms")
        // 5x script growth must scale sub-quadratically (3x headroom over linear 5x + 50ms CI jitter floor).
        XCTAssertLessThan(
            largeElapsed,
            max(0.050, smallElapsed * 15.0),
            "ScriptLibraryPersistence.filtered scaling looks non-linear (100=\(smallElapsed)s, 500=\(largeElapsed)s)"
        )
    }

    // MARK: - 2. Cross-Device LWW Merge Performance (500 x 500)

    func testDanteScriptMerge500x500CompletesWithinBudget() {
        let local = makeLibrary(count: 500, wordsPerPage: 40, pagesPerScript: 2)
        let now = Date(timeIntervalSince1970: 1_760_100_000)
        var remote: [DanteScript] = local.prefix(250).map { script in
            var copy = script
            copy.title += " (iOS edit)"
            copy.updatedAt = script.updatedAt.addingTimeInterval(60)
            return copy
        }
        remote.append(contentsOf: makeLibrary(count: 250, wordsPerPage: 40, pagesPerScript: 2))

        let start = CFAbsoluteTimeGetCurrent()
        let merged = DanteScript.merge(local: local, remote: remote, now: now)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertEqual(merged.count, 750)
        #if DEBUG
        let mergeBudget = 0.50
        #else
        let mergeBudget = 0.20
        #endif
        XCTAssertLessThan(elapsed, mergeBudget, "500x500 DanteScript.merge regressed: \(elapsed * 1000)ms")
    }

    // MARK: - 3. TakeHistory Persistence & O(1) Indexed Query Throughput (500 Takes)

    @MainActor
    func testTakeHistory500TakesPersistenceAndIndexedQueryPerformance() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DantePerfTakeHistory-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = TakeHistoryPersistence(baseDirectoryURL: tempDir)
        let scriptIDs = (0..<25).map { _ in UUID() }
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        var entries: [PersistedTakeEntry] = []
        entries.reserveCapacity(TakeHistoryPersistence.maxRetainedTakes)
        for i in 0..<TakeHistoryPersistence.maxRetainedTakes {
            let sid = scriptIDs[i % scriptIDs.count]
            let summary = TakeSummary(
                durationSeconds: 45.0 + Double(i % 60),
                averageWPM: 148,
                targetWPM: 150,
                spokenWordsCompleted: 110,
                totalSpokenWords: 120,
                completionRatio: 0.92,
                retakeCount: i % 3,
                longestPauseSeconds: 1.4
            )
            entries.append(
                PersistedTakeEntry(
                    id: UUID(),
                    scriptID: sid,
                    scriptTitle: "Script \(i % scriptIDs.count)",
                    createdAt: baseDate.addingTimeInterval(Double(i * 15)),
                    summary: summary,
                    wordTimingCount: 110,
                    markerCount: 3,
                    obsAnchored: i % 2 == 0,
                    obsOutputFilename: "take-\(i).mov"
                )
            )
        }

        #if DEBUG
        let ioBudget = 1.00
        let queryBudget = 0.50
        #else
        let ioBudget = 0.35
        let queryBudget = 0.10
        #endif

        let saveStart = CFAbsoluteTimeGetCurrent()
        XCTAssertTrue(persistence.saveIndex(entries))
        let saveElapsed = CFAbsoluteTimeGetCurrent() - saveStart
        XCTAssertLessThan(saveElapsed, ioBudget, "Saving 500-take index regressed: \(saveElapsed * 1000)ms")

        let loadStart = CFAbsoluteTimeGetCurrent()
        let loadResult = persistence.loadIndexResult()
        let loadElapsed = CFAbsoluteTimeGetCurrent() - loadStart
        guard case .loaded(let loadedEntries) = loadResult else {
            return XCTFail("Expected .loaded result for 500-take index, got \(loadResult)")
        }
        XCTAssertEqual(loadedEntries.count, TakeHistoryPersistence.maxRetainedTakes)
        XCTAssertLessThan(loadElapsed, ioBudget, "Loading 500-take index regressed: \(loadElapsed * 1000)ms")

        let store = TakeHistoryStore(persistence: persistence, pruneOrphansOnLaunch: false)
        XCTAssertEqual(store.entries.count, TakeHistoryPersistence.maxRetainedTakes)

        // 10,000 indexed lookups must stay O(1) (an O(N) regression would execute 5M+ comparisons).
        let sampleTakeID = loadedEntries[250].id
        let queryStart = CFAbsoluteTimeGetCurrent()
        var totalSeen = 0
        for i in 0..<10_000 {
            let sid = scriptIDs[i % scriptIDs.count]
            totalSeen += store.takeCount(forScriptID: sid)
            _ = store.takes(forScriptID: sid)
            _ = store.takeNumber(for: sampleTakeID)
        }
        let queryElapsed = CFAbsoluteTimeGetCurrent() - queryStart
        XCTAssertEqual(totalSeen, 200_000)
        XCTAssertLessThan(queryElapsed, queryBudget, "10,000 indexed TakeHistoryStore queries regressed: \(queryElapsed * 1000)ms")
    }

    // MARK: - 4. PromptMatcher Real-Time Latency on 10,000-Word Script

    @MainActor
    func testPromptMatcherRealTimeLatencyOnTenThousandWordScript() {
        let prose = makeLongProse(wordCount: 10_000)
        let script = PromptScript(prose)
        var matcher = PromptMatcher(source: script, smartRetakeEnabled: true)

        let spokenWords = Array(script.words.filter { !$0.isAnnotation }.prefix(45))
        var transcript = ""
        var sampleTimesMs: [Double] = []
        sampleTimesMs.reserveCapacity(spokenWords.count)

        for word in spokenWords {
            transcript += transcript.isEmpty ? word.text : " \(word.text)"
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = matcher.matchWithEvent(transcript: transcript)
            sampleTimesMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        }

        let sorted = sampleTimesMs.sorted()
        let p95 = sorted[Int(Double(sorted.count - 1) * 0.95)]
        // Verify genuine forward progress across the spoken prefix (not stalled on a refrain).
        let expectedFloorOffset = spokenWords[35].characterRange.lowerBound
        XCTAssertGreaterThanOrEqual(
            matcher.recognizedCharacterCount,
            expectedFloorOffset,
            "PromptMatcher stalled before word 35 on diverse 10k-word prose"
        )

        #if DEBUG
        let p95BudgetMs = 150.0
        #else
        let p95BudgetMs = 25.0
        #endif
        XCTAssertLessThan(p95, p95BudgetMs, "PromptMatcher 10k-word p95 latency regressed: \(p95)ms")
    }

    // MARK: - 5. SmartTextFitEngine Solver Speed on Large Script

    func testSmartTextFitEngineSolverPerformanceOnFiveThousandWordScript() {
        let prose = makeLongProse(wordCount: 5_000)
        let viewport = CGSize(width: 1280, height: 720)
        var config = SmartTextFitConfiguration.defaultForMac()
        config.isEnabled = true
        config.autoFit = true

        let start = CFAbsoluteTimeGetCurrent()
        let resolved = SmartTextFitEngine.resolve(
            script: prose,
            baseFontSize: 36,
            viewport: viewport,
            configuration: config,
            bounds: .fullscreenDisplay
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertGreaterThanOrEqual(resolved.fontSize, SmartTextFitReadabilityBounds.fullscreenDisplay.minFontSize)
        #if DEBUG
        let fitBudget = 0.60
        #else
        let fitBudget = 0.25
        #endif
        XCTAssertLessThan(elapsed, fitBudget, "SmartTextFitEngine 5k-word resolve regressed: \(elapsed * 1000)ms")
    }

    // MARK: - 6. TakeExporters Throughput for 30-Minute Take (3,000 Words)

    @MainActor
    func testTakeExportersThroughputForLargeTake() {
        let wordCount = 3_000
        let timings: [WordTimingSample] = (0..<wordCount).map { i in
            let start = Double(i) * 0.4
            let suffix = (i % 12 == 11) ? "." : ""
            return WordTimingSample(
                wordIndex: i,
                text: "word\(i % 100)\(suffix)",
                startSeconds: start,
                endSeconds: start + 0.35,
                passIndex: 0
            )
        }
        let markers: [TakeMarker] = (0..<40).map { (i: Int) -> TakeMarker in
            let kind: TakeMarkerKind = i == 0 ? .goodTakeStart : (i % 4 == 0 ? .retake : .manual)
            return TakeMarker(
                kind: kind,
                timestampSeconds: Double(i) * 30.0,
                label: "Marker #\(i)",
                wordIndex: i * 50
            )
        }
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "30-Minute Deep Dive <4K>",
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            durationSeconds: 1_200.0,
            targetWPM: 150,
            wordTimings: timings,
            markers: markers
        )

        let start = CFAbsoluteTimeGetCurrent()
        let srt = CaptionExporter.exportSRT(from: record)
        let vtt = CaptionExporter.exportVTT(from: record)
        let fcpxml = NLEMarkerExporter.exportFCPXML(from: record, frameRate: 30)
        let edl = NLEMarkerExporter.exportDaVinciEDL(from: record, frameRate: 30)
        let csv = NLEMarkerExporter.exportPremiereCSV(from: record, frameRate: 30)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertFalse(srt.isEmpty)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\n\n"))
        XCTAssertTrue(fcpxml.contains("<fcpxml version=\"1.10\">"))
        XCTAssertTrue(edl.contains("FCM: NON-DROP FRAME"))
        XCTAssertTrue(csv.hasPrefix("Marker Name,Description,In,Out,Duration,Marker Type\n"))
        #if DEBUG
        let exportBudget = 1.00
        #else
        let exportBudget = 0.35
        #endif
        XCTAssertLessThan(elapsed, exportBudget, "Exporting 3,000-word take across all 5 formats regressed: \(elapsed * 1000)ms")
    }

    // MARK: - 7. Pronunciation Dictionary Hint Resolution & PromptMatcher Alias Scaling (10,000 Words)

    func testPhoneticHintsResolutionOn10kWordScriptWith250EntriesWithinBudget() {
        let prose = makeLongProse(wordCount: 10_000)
        let prompt = PromptScript(prose)
        let entries: [PronunciationEntry] = (0..<250).map { i in
            let term = i % 5 == 0 ? "teleprompter" : (i % 7 == 0 ? "studio lighting" : "customterm\(i)")
            return PronunciationEntry(
                term: term,
                displayPhoneticHint: "hint-\(i)",
                asrRecognitionAliases: ["alias\(i)"]
            )
        }
        let dictionary = PronunciationDictionary(entries: entries)

        // Warm up
        _ = dictionary.phoneticHints(for: prompt, scriptID: nil, localeIdentifier: "en-US")

        let start = CFAbsoluteTimeGetCurrent()
        let hints = dictionary.phoneticHints(for: prompt, scriptID: nil, localeIdentifier: "en-US")
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertFalse(hints.isEmpty)
        #if DEBUG
        let budget = 0.25
        #else
        let budget = 0.08
        #endif
        XCTAssertLessThan(elapsed, budget, "phoneticHints(for:) 10k x 250 regressed: \(elapsed * 1000)ms")
    }

    func testPromptMatcherAliasTrackingOn10kWordScriptWith200AliasesWithinBudget() {
        let prose = makeLongProse(wordCount: 10_000)
        let prompt = PromptScript(prose)
        var aliases: [String: [String]] = [
            "teleprompter": ["tele prompter", "telly prompter"],
            "broadcast": ["broad cast"]
        ]
        for i in 0..<198 {
            aliases["syntheticterm\(i)"] = ["spoken form \(i)"]
        }

        var matcher = PromptMatcher(source: prompt, speechAliases: aliases)
        let spokenWords = prompt.words.prefix(80).map { word -> String in
            word.text.lowercased().hasPrefix("teleprompter") ? "tele prompter" : word.text
        }
        var transcript = ""
        var durations: [Double] = []
        durations.reserveCapacity(spokenWords.count)

        for token in spokenWords {
            transcript += transcript.isEmpty ? token : " \(token)"
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = matcher.match(transcript: transcript)
            durations.append(CFAbsoluteTimeGetCurrent() - t0)
        }

        durations.sort()
        let p95 = durations[min(durations.count - 1, Int(Double(durations.count) * 0.95))]
        XCTAssertGreaterThan(matcher.recognizedCharacterCount, 0)
        #if DEBUG
        let p95Budget = 0.150
        #else
        let p95Budget = 0.025
        #endif
        XCTAssertLessThan(p95, p95Budget, "PromptMatcher alias p95 regressed: \(p95 * 1000)ms")
    }

    // MARK: - 8. RoughCutBuilder O(N log N) Throughput & Scaling Guardrail (2k vs 20k Words)

    @MainActor
    func testRoughCutBuilderThroughputAndLinearScaling() {
        func makeDenseRetakeRecord(wordCount: Int) -> TakeTranscriptRecord {
            var timings: [WordTimingSample] = []
            timings.reserveCapacity(wordCount + wordCount / 5)
            var t: Double = 0.5
            var pass = 0
            for i in 0..<wordCount {
                // Inject periodic 2.0s dead-air silence every 40 words
                if i > 0 && i % 40 == 0 {
                    t += 2.0
                }
                // Inject stumbled retake pass every 25 words
                if i > 0 && i % 25 == 0 {
                    timings.append(WordTimingSample(
                        wordIndex: i,
                        text: "stumble\(i)",
                        startSeconds: t,
                        endSeconds: t + 0.35,
                        passIndex: pass
                    ))
                    t += 0.6
                    pass += 1
                }
                timings.append(WordTimingSample(
                    wordIndex: i,
                    text: "word\(i % 100)",
                    startSeconds: t,
                    endSeconds: t + 0.32,
                    passIndex: pass
                ))
                t += 0.35
            }
            let markers: [TakeMarker] = (0..<min(80, wordCount / 50)).map { idx in
                TakeMarker(
                    kind: idx == 0 ? .chapter : .manual,
                    timestampSeconds: Double(idx) * 20.0,
                    label: "Marker \(idx)",
                    wordIndex: idx * 50
                )
            }
            return TakeTranscriptRecord(
                id: UUID(),
                scriptTitle: "Long-Form Rough Cut \(wordCount)w",
                createdAt: Date(timeIntervalSince1970: 1_760_000_000),
                durationSeconds: t + 2.0,
                targetWPM: 150,
                wordTimings: timings,
                markers: markers,
                obsOutputFilename: "longform_take.mov"
            )
        }

        let smallRecord = makeDenseRetakeRecord(wordCount: 2_000)
        let largeRecord = makeDenseRetakeRecord(wordCount: 20_000)
        let options = RoughCutOptions(keepRetakesAsDisabledClips: true)

        let smallStart = CFAbsoluteTimeGetCurrent()
        let smallPlan = RoughCutBuilder.build(from: smallRecord, options: options)
        let smallFCP = RoughCutBuilder.exportFCPXML(from: smallRecord, plan: smallPlan, timebase: .fps30)
        let smallEDL = RoughCutBuilder.exportEDL(from: smallRecord, plan: smallPlan, timebase: .fps30)
        let smallElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - smallStart)

        let largeStart = CFAbsoluteTimeGetCurrent()
        let largePlan = RoughCutBuilder.build(from: largeRecord, options: options)
        let largeFCP = RoughCutBuilder.exportFCPXML(from: largeRecord, plan: largePlan, timebase: .fps30)
        let largeEDL = RoughCutBuilder.exportEDL(from: largeRecord, plan: largePlan, timebase: .fps30)
        let largeElapsed = CFAbsoluteTimeGetCurrent() - largeStart

        XCTAssertTrue(smallPlan.isAvailable && largePlan.isAvailable)
        XCTAssertTrue(smallFCP.contains("enabled=\"0\"") && largeFCP.contains("enabled=\"0\""))
        XCTAssertTrue(smallEDL.contains("AA/V") && largeEDL.contains("AA/V"))

        #if DEBUG
        let largeBudget = 2.50
        #else
        let largeBudget = 0.80
        #endif
        XCTAssertLessThan(largeElapsed, largeBudget, "20k-word RoughCutBuilder + FCPXML/EDL regressed: \(largeElapsed * 1000)ms")
        // 10x input growth must stay well below quadratic (100x); include 50ms CI jitter floor
        XCTAssertLessThan(
            largeElapsed,
            max(0.050, smallElapsed * 30.0),
            "RoughCutBuilder scaling appears super-linear: 2k=\(smallElapsed * 1000)ms vs 20k=\(largeElapsed * 1000)ms"
        )
    }

    // MARK: - 10. Audio Table-Read Performance & Memory Guardrails (`#45`, `PERF-1`, `PERF-2`, `PERF-5`, `TEST-4`)

    @MainActor
    func testTableReadPlanner10kWordsBinarySearchSlidingWindow24MBAndObservableClockIsolation() throws {
        // 1. 10,000-word script + 100-entry PronunciationDictionary plans linearly and fast (`PERF-5`)
        let script1k = "# Chapter One\n\n" + makeLongProse(wordCount: 1_000)
        let script10k = "# Chapter One\n\n" + makeLongProse(wordCount: 10_000)
        let dictEntries = (0..<100).map { idx in
            PronunciationEntry(
                term: "BrandTerm\(idx)",
                synthesisSpokenAlias: "Brand Spoken \(idx)",
                scope: .personal
            )
        }
        let dict = PronunciationDictionary(entries: dictEntries)
        let scriptID = UUID()

        // Warm up regex/ICU caches
        _ = try SpeechSynthesisPlanner.plan(pages: [script1k], scriptID: scriptID, dictionary: dict)

        let t1k = CFAbsoluteTimeGetCurrent()
        let units1k = try SpeechSynthesisPlanner.plan(pages: [script1k], scriptID: scriptID, dictionary: dict)
        let elapsed1k = max(0.001, CFAbsoluteTimeGetCurrent() - t1k)

        let t10k = CFAbsoluteTimeGetCurrent()
        let units10k = try SpeechSynthesisPlanner.plan(pages: [script10k], scriptID: scriptID, dictionary: dict)
        let elapsed10k = CFAbsoluteTimeGetCurrent() - t10k

        XCTAssertFalse(units1k.isEmpty)
        XCTAssertGreaterThan(units10k.count, units1k.count * 5)
        #if DEBUG
        let plannerBudget = 1.25
        #else
        let plannerBudget = 0.25
        #endif
        XCTAssertLessThan(elapsed10k, plannerBudget, "10k-word SpeechSynthesisPlanner regressed: \(elapsed10k * 1000)ms")
        XCTAssertLessThan(
            elapsed10k,
            max(0.080, elapsed1k * 25.0),
            "SpeechSynthesisPlanner scaling looks super-linear: 1k=\(elapsed1k * 1000)ms vs 10k=\(elapsed10k * 1000)ms"
        )

        // 2. O(log S + log W) NarrationTimeline.activeHighlightRange across 1,000 segments / 10,000 words (`PERF-2`)
        var segments: [NarrationSegment] = []
        segments.reserveCapacity(1_000)
        var cursor: Int64 = 0
        for s in 0..<1_000 {
            var words: [AlignedWordSpan] = []
            words.reserveCapacity(10)
            let segStart = cursor
            for w in 0..<10 {
                words.append(AlignedWordSpan(
                    wordText: "w\(w)",
                    rawUTF16Location: s * 60 + w * 5,
                    rawUTF16Length: 4,
                    startSample: cursor,
                    endSample: cursor + 2_400
                ))
                cursor += 2_400
            }
            segments.append(NarrationSegment(
                id: "s-\(s)",
                pageIndex: 0,
                rawUTF16Location: s * 60,
                rawUTF16Length: 55,
                spokenText: "segment \(s)",
                explicitLeadingSilenceSamples: 0,
                explicitTrailingSilenceSamples: 0,
                leadingSilenceTrimSamples: 0,
                audioStartSample: segStart,
                audioSampleCount: 24_000,
                contentKey: "ck-\(s)",
                wordAlignments: words,
                speakerRole: nil,
                timingProvenance: .segmentEstimated
            ))
        }
        let timeline = NarrationTimeline(
            scriptID: scriptID,
            sourceRevisionHash: "perf-10k",
            sampleRateHz: 24_000,
            segments: segments,
            totalSamples: cursor,
            timingProvenance: .segmentEstimated,
            isStale: false
        )
        let lookupStart = CFAbsoluteTimeGetCurrent()
        var hits = 0
        for i in 0..<50_000 {
            let sample = Int64((i * 479) % Int(cursor))
            if timeline.activeHighlightRange(atSample: sample) != nil {
                hits += 1
            }
        }
        let lookupElapsed = CFAbsoluteTimeGetCurrent() - lookupStart
        XCTAssertEqual(hits, 50_000)
        #if DEBUG
        let lookupBudget = 0.40
        #else
        let lookupBudget = 0.08
        #endif
        XCTAssertLessThan(lookupElapsed, lookupBudget, "50k O(log N) activeHighlightRange lookups regressed: \(lookupElapsed * 1000)ms")

        // 3. Sliding-window LRU holds resident 48 kHz AVAudioPCMBuffer bytes strictly <= 24 MB across 35 MB of streamed segments (`PERF-1`)
        let player = NarrationAudioPlayer(routingCoordinator: AudioRoutingCoordinator())
        player.beginStreamingSession(sampleRateHz: 24_000, autoPlay: false)
        // Each 5s canonical 24 kHz segment (120,000 samples) resamples to 240,000 frames @ 48 kHz = ~960 KB.
        // 40 segments (~38.4 MB uncompressed) MUST evict old segments and stay <= 24 MB!
        let fiveSecondSegment = [Float](repeating: 0.05, count: 120_000)
        for idx in 0..<40 {
            try player.appendStreamedSegment(
                canonicalPCM: fiveSecondSegment,
                leadingSilenceSamples: 0,
                trailingSilenceSamples: 0,
                contentKey: "perf-seg-\(idx)"
            )
            XCTAssertLessThanOrEqual(
                player.cachedBufferBytes,
                NarrationAudioPlayer.maxCachedOutputBufferBytes,
                "Sliding-window LRU exceeded 24 MB budget at segment \(idx): \(player.cachedBufferBytes) bytes"
            )
        }
        player.finalizeStreamingSession()
        XCTAssertLessThanOrEqual(player.cachedBufferBytes, NarrationAudioPlayer.maxCachedOutputBufferBytes)
        player.releaseCachedBuffers()
        XCTAssertEqual(player.cachedBufferBytes, 0)

        // 4. 3-box @Observable clock isolation: 60 Hz clock ticks MUST NOT invalidate lifecycle observers (`PERF-2`)
        let controller = TableReadController(
            routingCoordinator: AudioRoutingCoordinator(),
            arbiter: SpeechResourceArbiter()
        )
        var lifecycleInvalidated = false
        withObservationTracking {
            _ = controller.lifecycle.isPlaying
            _ = controller.lifecycle.targetWPM
            _ = controller.lifecycle.isSessionVisible
        } onChange: {
            lifecycleInvalidated = true
        }
        for tick in 1...60 {
            controller.clock.currentSampleOffset = Int64(tick * 800)
            controller.clock.currentSeconds = Double(tick) / 30.0
        }
        XCTAssertFalse(lifecycleInvalidated, "30 Hz clock updates must NEVER invalidate TableReadLifecycleState observers")
    }

    // MARK: - 9. TranscriptJSONExporter O(N log N + W) Throughput & Shared-Prefix Trie Scaling Guardrail (#59)

    @MainActor
    func testTranscriptJSONExporterThroughputAndLinearScaling() {
        let scriptID = UUID()
        // Adversarial 2,000-entry dictionary where every multi-word entry shares the first token "Apple"
        // to prove bounded token-trie canonicalization stays O(W) instead of O(W * D).
        let adversarialEntries: [PronunciationEntry] = (0..<PronunciationEntryLimits.maxDictionaryEntries).map { idx in
            PronunciationEntry(
                term: "Apple Term\(idx)",
                localeIdentifier: "en-US",
                scope: idx % 10 == 0 ? .project(scriptID) : .personal
            )
        }
        let dictionary = PronunciationDictionary(entries: adversarialEntries)

        func makeRecord(wordCount: Int) -> TakeTranscriptRecord {
            var timings: [WordTimingSample] = []
            timings.reserveCapacity(wordCount + wordCount / 10)
            var t: Double = 0.2
            var pass = 0
            for i in 0..<wordCount {
                if i > 0 && i % 40 == 0 {
                    timings.append(WordTimingSample(
                        wordIndex: i,
                        text: "stumble",
                        startSeconds: t,
                        endSeconds: t + 0.25,
                        passIndex: pass
                    ))
                    t += 0.4
                    pass += 1
                }
                let wordText: String
                if i % 6 == 0 {
                    wordText = "apple"
                } else if i % 6 == 1 {
                    wordText = "term\((i / 6) % 200)"
                } else if i % 14 == 13 {
                    wordText = "sentence\(i % 50)."
                } else {
                    wordText = "token\(i % 97)"
                }
                timings.append(WordTimingSample(
                    wordIndex: i,
                    text: wordText,
                    startSeconds: t,
                    endSeconds: t + 0.28,
                    passIndex: pass
                ))
                t += 0.30
            }
            return TakeTranscriptRecord(
                id: UUID(),
                scriptTitle: "Transcript Scaling \(wordCount)w",
                createdAt: Date(timeIntervalSince1970: 1_760_000_000),
                durationSeconds: t + 1.0,
                targetWPM: 150,
                wordTimings: timings,
                markers: [TakeMarker(kind: .chapter, timestampSeconds: 0.0, label: "Opening", wordIndex: 0)],
                scriptID: scriptID,
                localeIdentifier: "en-US"
            )
        }

        let smallRecord = makeRecord(wordCount: 2_000)
        let largeRecord = makeRecord(wordCount: 20_000)
        let cleanOptions = TranscriptExportOptions(
            mode: .cleanPass,
            pronunciationDictionary: dictionary,
            prettyPrinted: false
        )

        // Warmup run to avoid one-time Swift/Foundation initialization noise
        _ = TranscriptJSONExporter.renderWordAlignedUTF8Data(from: smallRecord, options: cleanOptions)

        let smallStart = CFAbsoluteTimeGetCurrent()
        let smallWordData = TranscriptJSONExporter.renderWordAlignedUTF8Data(from: smallRecord, options: cleanOptions)
        let smallPremiereData = TranscriptJSONExporter.renderPremiereProUTF8Data(from: smallRecord, options: cleanOptions)
        let smallElapsed = max(0.001, CFAbsoluteTimeGetCurrent() - smallStart)

        let largeStart = CFAbsoluteTimeGetCurrent()
        let largeWordData = TranscriptJSONExporter.renderWordAlignedUTF8Data(from: largeRecord, options: cleanOptions)
        let largePremiereData = TranscriptJSONExporter.renderPremiereProUTF8Data(from: largeRecord, options: cleanOptions)
        let largeElapsed = CFAbsoluteTimeGetCurrent() - largeStart

        XCTAssertGreaterThan(smallWordData.count, 1_000)
        XCTAssertGreaterThan(smallPremiereData.count, 1_000)
        XCTAssertGreaterThan(largeWordData.count, smallWordData.count * 5)
        XCTAssertGreaterThan(largePremiereData.count, smallPremiereData.count * 5)
        let smallWordJSON = String(decoding: smallWordData, as: UTF8.self)
        let largeWordJSON = String(decoding: largeWordData, as: UTF8.self)
        XCTAssertTrue(smallWordJSON.contains("\"Apple\"") && smallWordJSON.contains("\"Term0\""))
        XCTAssertTrue(largeWordJSON.contains("\"Apple\"") && largeWordJSON.contains("\"Term0\""))

        #if DEBUG
        let largeBudget = 4.00
        #else
        let largeBudget = 1.25
        #endif
        XCTAssertLessThan(
            largeElapsed,
            largeBudget,
            "20k-word TranscriptJSONExporter + 2k shared-prefix dict regressed: \(largeElapsed * 1000)ms"
        )
        XCTAssertLessThan(
            largeElapsed,
            max(0.050, smallElapsed * 25.0),
            "TranscriptJSONExporter scaling appears super-linear: 2k=\(smallElapsed * 1000)ms vs 20k=\(largeElapsed * 1000)ms"
        )
    }

    // MARK: - 11. Title & Thumbnail Packaging 500-Script Search & Merge Guardrail (#44)

    func testPackaging500ScriptSearchAndMergePerformanceGuardrail() {
        let baseDate = Date(timeIntervalSince1970: 1_770_000_000)
        let sampleHash = String(repeating: "ab12cd34", count: 8)
        let scripts: [DanteScript] = (0..<500).map { idx in
            let hitToken = (idx % 25 == 0) ? " viral-thumb-needle-\(idx)" : ""
            return DanteScript(
                title: "Packaged Episode \(idx)",
                pages: ["Opening hook line for episode \(idx) with clear pacing."],
                presetID: .youtubeStudio,
                targetWPM: 150,
                isPinned: idx % 50 == 0,
                createdAt: baseDate.addingTimeInterval(Double(idx)),
                updatedAt: baseDate.addingTimeInterval(Double(idx * 10)),
                packaging: ScriptPackaging(
                    workingTitles: [
                        "How to Build a 4K Desk Setup \(idx)\(hitToken)",
                        "Alternate Title Angle \(idx)",
                        "Short Punchy Title \(idx)",
                    ],
                    selectedWorkingTitleIndex: 0,
                    viewerPromise: "Pay off the click curiosity in 15 seconds\(hitToken)",
                    thumbnailAssetID: sampleHash
                )
            )
        }

        let searchStart = CFAbsoluteTimeGetCurrent()
        let hits = ScriptLibraryPersistence.filtered(scripts, query: "viral-thumb-needle")
        let misses = ScriptLibraryPersistence.filtered(scripts, query: "nonexistent-packaging-token-999")
        let searchElapsed = CFAbsoluteTimeGetCurrent() - searchStart

        XCTAssertEqual(hits.count, 20)
        XCTAssertTrue(misses.isEmpty)

        let remote = scripts.map { script -> DanteScript in
            var copy = script
            copy.updatedAt = script.updatedAt.addingTimeInterval(5)
            return copy
        }
        let mergeStart = CFAbsoluteTimeGetCurrent()
        let merged = DanteScript.merge(local: scripts, remote: remote)
        let mergeElapsed = CFAbsoluteTimeGetCurrent() - mergeStart

        XCTAssertEqual(merged.count, 500)
        #if DEBUG
        XCTAssertLessThan(searchElapsed, 0.80, "500-script populated packaging search regressed: \(searchElapsed * 1000)ms")
        XCTAssertLessThan(mergeElapsed, 0.80, "500x500 populated packaging merge regressed: \(mergeElapsed * 1000)ms")
        #else
        XCTAssertLessThan(searchElapsed, 0.30, "500-script populated packaging search regressed: \(searchElapsed * 1000)ms")
        XCTAssertLessThan(mergeElapsed, 0.30, "500x500 populated packaging merge regressed: \(mergeElapsed * 1000)ms")
        #endif
    }
}
