//
//  RehearsalMetricsAnalyzer.swift
//  Dante for Creators
//
//  Objective, non-normative rehearsal coaching metrics (`#98`, `#54`, `#67`):
//  - Reports `Recognized Script Match (X%)` (never graded "Coverage %").
//  - Flags OOV / custom-lexicon terms as potential ASR misses regardless of recognizer confidence,
//    supporting a one-tap "Mark spoken & add ASR alias (`#39`)" workflow.
//  - Optional opt-in `#54` telemetry (`Dynamic Range (dB)` and `Steady-Cadence Span`) defaults OFF
//    and never uses normative "energy score" or "monotone" labels.
//  - Amended `#67` pace audit labels slower segments as `Pace Shift / Slower Segment` with
//    mandatory non-causality copy.
//  - Frames the synthetic reference voice strictly as an illustrative timing/phrasing reference
//    with zero accent or vocal-quality scoring.
//

import Foundation

nonisolated struct UnmatchedScriptWord: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let wordIndex: Int
    let text: String
    let rawUTF16Location: Int
    let rawUTF16Length: Int
    /// True when the word is an OOV/custom-lexicon/acronym term that ASR often misrecognizes.
    let likelyASRMiss: Bool
    var markedSpokenByUser: Bool

    var rawUTF16Range: NSRange {
        NSRange(location: rawUTF16Location, length: rawUTF16Length)
    }
}

/// Amended `#67` non-causal pace shift marker (never claims viewer drop-off causality).
nonisolated struct PaceShiftSegment: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let startWordIndex: Int
    let endWordIndex: Int
    let observedWPM: Int
    let targetWPM: Int
    let label: String
    let nonCausalityDisclaimer: String

    static let standardDisclaimer =
        "Pacing change only — does not prove viewer drop-off; topic, visuals, and audience mix all drive retention."
}

/// Optional opt-in `#54` acoustic delivery telemetry (default OFF, strictly neutral labels).
nonisolated struct OptInAcousticTelemetry: Equatable, Codable, Sendable {
    /// Peak-to-median RMS dynamic range in dB across active speech frames.
    let dynamicRangeDB: Double
    /// Longest continuous span (seconds) with low inter-word cadence variance.
    let steadyCadenceSpanSeconds: Double

    var dynamicRangeLabel: String {
        String(format: "Dynamic Range: %.1f dB", dynamicRangeDB)
    }

    var steadyCadenceLabel: String {
        String(format: "Steady-Cadence Span: %.1fs", steadyCadenceSpanSeconds)
    }
}

nonisolated struct RehearsalTurnMetrics: Equatable, Codable, Sendable {
    let totalSpokenWords: Int
    let recognizedWordsCount: Int
    let userConfirmedWordsCount: Int
    let observedWPM: Int
    let targetWPM: Int
    let durationSeconds: Double
    let retakeCount: Int
    let longestPauseSeconds: Double
    let unmatchedWords: [UnmatchedScriptWord]
    let paceShifts: [PaceShiftSegment]
    let optInTelemetry: OptInAcousticTelemetry?

    var effectiveMatchedWordsCount: Int {
        min(totalSpokenWords, recognizedWordsCount + userConfirmedWordsCount)
    }

    var recognizedMatchPercent: Int {
        guard totalSpokenWords > 0 else { return 100 }
        return Int((Double(effectiveMatchedWordsCount) / Double(totalSpokenWords) * 100.0).rounded())
    }

    /// Strictly neutral label ("Recognized Script Match (X%)") — never normative grading.
    var recognizedMatchLabel: String {
        "Recognized Script Match (\(recognizedMatchPercent)%)"
    }

    static let referenceFramingNotice =
        "Synthetic playback is an illustrative timing and phrasing reference only — Dante never scores your accent or vocal quality."
}

enum RehearsalMetricsAnalyzer {
    /// Normalizes a token into lowercase alphanumeric sub-tokens so contractions (`don't`)
    /// and hyphenated words (`real-time`) match identically on both transcript and script sides.
    private static func normalizedSubTokens(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Analyzes a human rehearsal turn against the target passage using `PromptScript` +
    /// optional `PronunciationDictionary` OOV awareness + opt-in `#54` telemetry.
    static func analyze(
        rawPassageText: String,
        recognizedTranscript: String,
        durationSeconds: Double,
        targetWPM: Int,
        retakeCount: Int = 0,
        longestPauseSeconds: Double = 0,
        dictionary: PronunciationDictionary = PronunciationDictionary(),
        scriptID: UUID? = nil,
        localeIdentifier: String = "en-US",
        wordTimings: [WordTimingSample] = [],
        audioRMSFrames: [Float] = [],
        telemetryOptInEnabled: Bool = false
    ) -> RehearsalTurnMetrics {
        let prompt = PromptScript(rawPassageText)
        let spokenWords = prompt.words.filter { !$0.isAnnotation }
        let asrAliases = dictionary.asrAliasMap(for: scriptID, localeIdentifier: localeIdentifier)
        let customTerms = Set(
            dictionary.resolvedEntries(for: scriptID, localeIdentifier: localeIdentifier).map(\.normalizedTermKey)
        )
        let speakability = SpeakabilityAnalyzer.analyze(
            rawText: rawPassageText,
            dictionary: dictionary,
            scriptID: scriptID,
            localeIdentifier: localeIdentifier
        )
        let oovTerms = Set(speakability.unconfiguredPronunciationTerms.map { $0.lowercased() })

        // Tokenize transcript into lowercase alphanumeric sub-tokens
        let spokenTokens = normalizedSubTokens(recognizedTranscript)

        // Build multiset + normalized alias lookup for matching recognized words without penalizing pronunciation differences
        var remainingTokenCounts: [String: Int] = [:]
        for tok in spokenTokens {
            remainingTokenCounts[tok, default: 0] += 1
        }

        // Pre-normalize alias map keyed by both normalized joined key and lowercased trimmed key
        var normalizedAliasLookup: [String: [[String]]] = [:]
        for (term, aliases) in asrAliases {
            let termKey = normalizedSubTokens(term).joined(separator: " ")
            let parsedAliases = aliases.map(normalizedSubTokens).filter { !$0.isEmpty }
            if !termKey.isEmpty && !parsedAliases.isEmpty {
                normalizedAliasLookup[termKey, default: []].append(contentsOf: parsedAliases)
            }
        }

        func consumeSubTokens(_ subTokens: [String]) -> Bool {
            guard !subTokens.isEmpty else { return false }
            var needed: [String: Int] = [:]
            for t in subTokens {
                needed[t, default: 0] += 1
            }
            for (t, req) in needed {
                if (remainingTokenCounts[t] ?? 0) < req {
                    return false
                }
            }
            for (t, req) in needed {
                remainingTokenCounts[t, default: 0] -= req
            }
            return true
        }

        var matchedCount = 0
        var unmatched: [UnmatchedScriptWord] = []

        for (idx, word) in spokenWords.enumerated() {
            let subTokens = normalizedSubTokens(word.text)
            guard !subTokens.isEmpty else {
                matchedCount += 1
                continue
            }

            if consumeSubTokens(subTokens) {
                matchedCount += 1
                continue
            }

            // Check single-word and multi-word custom ASR recognition aliases (`#39`)
            let termKey = subTokens.joined(separator: " ")
            let aliasTokenLists = normalizedAliasLookup[termKey] ?? []
            var matchedViaAlias = false
            for aliasTokens in aliasTokenLists {
                if consumeSubTokens(aliasTokens) {
                    matchedCount += 1
                    matchedViaAlias = true
                    break
                }
            }
            if matchedViaAlias { continue }

            let cleanedSingle = word.text
                .lowercased()
                .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            let isLikelyOOV = oovTerms.contains(cleanedSingle)
                || customTerms.contains(cleanedSingle)
                || customTerms.contains(termKey)
                || (word.text.count >= 2 && word.text.allSatisfy { !$0.isLetter || $0.isUppercase } && word.text.contains(where: \.isLetter))
            unmatched.append(UnmatchedScriptWord(
                id: "u-\(idx)-\(word.rawUTF16Location)",
                wordIndex: idx,
                text: word.text,
                rawUTF16Location: word.rawUTF16Location,
                rawUTF16Length: word.rawUTF16Length,
                likelyASRMiss: isLikelyOOV,
                markedSpokenByUser: false
            ))
        }

        let safeTarget = ScriptMetrics.clampedWPM(targetWPM)
        let observedWPM: Int
        if durationSeconds > 0.5 && matchedCount > 0 {
            observedWPM = max(40, min(320, Int((Double(matchedCount) / (durationSeconds / 60.0)).rounded())))
        } else {
            observedWPM = 0
        }

        let paceShifts = computePaceShifts(wordTimings: wordTimings, targetWPM: safeTarget)
        let telemetry: OptInAcousticTelemetry? = telemetryOptInEnabled
            ? computeOptInTelemetry(rmsFrames: audioRMSFrames, wordTimings: wordTimings)
            : nil

        return RehearsalTurnMetrics(
            totalSpokenWords: spokenWords.count,
            recognizedWordsCount: matchedCount,
            userConfirmedWordsCount: 0,
            observedWPM: observedWPM,
            targetWPM: safeTarget,
            durationSeconds: max(0, durationSeconds),
            retakeCount: max(0, retakeCount),
            longestPauseSeconds: max(0, longestPauseSeconds),
            unmatchedWords: unmatched,
            paceShifts: paceShifts,
            optInTelemetry: telemetry
        )
    }

    /// Marks an unmatched word as spoken by the creator and returns an updated `PronunciationEntry`
    /// candidate ONLY when a non-empty ASR recognition alias is available (preventing empty
    /// overwriting entries in `PronunciationDictionary`, `#39`, `#98`).
    static func markWordSpoken(
        wordID: String,
        in metrics: RehearsalTurnMetrics,
        spokenAlias: String?,
        scriptID: UUID?,
        localeIdentifier: String = "en-US"
    ) -> (updatedMetrics: RehearsalTurnMetrics, suggestedEntry: PronunciationEntry?) {
        var words = metrics.unmatchedWords
        var addedConfirmed = 0
        var suggestion: PronunciationEntry?

        if let idx = words.firstIndex(where: { $0.id == wordID && !$0.markedSpokenByUser }) {
            words[idx].markedSpokenByUser = true
            addedConfirmed = 1
            let term = words[idx].text.trimmingCharacters(in: .punctuationCharacters)
            let cleanedAlias = spokenAlias?.trimmingCharacters(in: .whitespacesAndNewlines)
            if !term.isEmpty, let alias = cleanedAlias, !alias.isEmpty {
                suggestion = PronunciationEntry(
                    term: term,
                    asrRecognitionAliases: [alias],
                    synthesisSpokenAlias: nil,
                    localeIdentifier: localeIdentifier,
                    scope: scriptID.map { .project($0) } ?? .personal
                )
            }
        }

        let updated = RehearsalTurnMetrics(
            totalSpokenWords: metrics.totalSpokenWords,
            recognizedWordsCount: metrics.recognizedWordsCount,
            userConfirmedWordsCount: metrics.userConfirmedWordsCount + addedConfirmed,
            observedWPM: metrics.observedWPM,
            targetWPM: metrics.targetWPM,
            durationSeconds: metrics.durationSeconds,
            retakeCount: metrics.retakeCount,
            longestPauseSeconds: metrics.longestPauseSeconds,
            unmatchedWords: words,
            paceShifts: metrics.paceShifts,
            optInTelemetry: metrics.optInTelemetry
        )
        return (updated, suggestion)
    }

    private static func computePaceShifts(
        wordTimings: [WordTimingSample],
        targetWPM: Int
    ) -> [PaceShiftSegment] {
        guard wordTimings.count >= 8 else { return [] }
        let windowSize = 8
        var shifts: [PaceShiftSegment] = []
        var i = 0
        while i + windowSize <= wordTimings.count {
            let slice = wordTimings[i..<(i + windowSize)]
            if let first = slice.first, let last = slice.last {
                let span = max(0.5, last.endSeconds - first.startSeconds)
                let segWPM = Int((Double(windowSize) / (span / 60.0)).rounded())
                if Double(segWPM) < Double(targetWPM) * 0.78 {
                    shifts.append(PaceShiftSegment(
                        id: "pace-\(first.wordIndex)-\(last.wordIndex)",
                        startWordIndex: first.wordIndex,
                        endWordIndex: last.wordIndex,
                        observedWPM: segWPM,
                        targetWPM: targetWPM,
                        label: "Pace Shift / Slower Segment (\(segWPM) WPM)",
                        nonCausalityDisclaimer: PaceShiftSegment.standardDisclaimer
                    ))
                }
            }
            i += windowSize
        }
        return shifts
    }

    private static func computeOptInTelemetry(
        rmsFrames: [Float],
        wordTimings: [WordTimingSample]
    ) -> OptInAcousticTelemetry {
        let activeDB: [Double] = rmsFrames
            .filter { $0 > 0.002 }
            .map { 20.0 * log10(Double(max($0, 1e-6))) }
            .sorted()

        let dynamicRangeDB: Double
        if activeDB.count >= 4 {
            let p10 = activeDB[activeDB.count / 10]
            let p90 = activeDB[(activeDB.count * 9) / 10]
            dynamicRangeDB = max(0, p90 - p10)
        } else {
            dynamicRangeDB = 0
        }

        // Longest span with steady inter-word cadence (within +/- 20% of local median)
        var maxSteadySpan = 0.0
        if wordTimings.count >= 4 {
            let durs = wordTimings.map { max(0.05, $0.endSeconds - $0.startSeconds) }
            let sortedDurs = durs.sorted()
            let medianDur = sortedDurs[sortedDurs.count / 2]
            var runStart: Double?
            var runEnd: Double = 0
            for (idx, sample) in wordTimings.enumerated() {
                let d = durs[idx]
                if abs(d - medianDur) <= medianDur * 0.25 {
                    if runStart == nil { runStart = sample.startSeconds }
                    runEnd = sample.endSeconds
                    maxSteadySpan = max(maxSteadySpan, runEnd - (runStart ?? sample.startSeconds))
                } else {
                    runStart = nil
                }
            }
        }

        return OptInAcousticTelemetry(
            dynamicRangeDB: dynamicRangeDB,
            steadyCadenceSpanSeconds: maxSteadySpan
        )
    }
}
