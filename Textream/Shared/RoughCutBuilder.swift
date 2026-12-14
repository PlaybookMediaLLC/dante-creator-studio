//
//  RoughCutBuilder.swift
//  Dante for Creators
//
//  Deterministic clean-pass rough-cut segment solver and NLE timeline exporters
//  (.FCPXML v1.10 with optional non-destructive disabled retake clips + CMX 3600 .EDL).
//

import Foundation

// MARK: - Rough Cut Configuration & Models

nonisolated struct RoughCutOptions: Equatable, Hashable, Codable, Sendable {
    static let defaultMinSilenceSeconds: Double = 1.2
    static let defaultPrePadSeconds: Double = 0.12
    static let defaultPostPadSeconds: Double = 0.18
    static let minSilenceRange: ClosedRange<Double> = 0.1...30.0
    static let padRange: ClosedRange<Double> = 0.0...2.0
    static let uiSilenceSliderRange: ClosedRange<Double> = 0.4...5.0
    static let uiSilenceSliderStep: Double = 0.1
    static let uiPadSliderRange: ClosedRange<Double> = 0.0...0.60
    static let uiPadSliderStep: Double = 0.02

    static let `default` = RoughCutOptions()

    let minSilenceToCutSeconds: Double
    let prePadSeconds: Double
    let postPadSeconds: Double
    let keepRetakesAsDisabledClips: Bool

    var hasDefaultTiming: Bool {
        abs(minSilenceToCutSeconds - Self.defaultMinSilenceSeconds) < 1e-6
            && abs(prePadSeconds - Self.defaultPrePadSeconds) < 1e-6
            && abs(postPadSeconds - Self.defaultPostPadSeconds) < 1e-6
    }

    init(
        minSilenceToCutSeconds: Double = Self.defaultMinSilenceSeconds,
        prePadSeconds: Double = Self.defaultPrePadSeconds,
        postPadSeconds: Double = Self.defaultPostPadSeconds,
        keepRetakesAsDisabledClips: Bool = false
    ) {
        self.minSilenceToCutSeconds = Self.clampedMinSilence(minSilenceToCutSeconds)
        self.prePadSeconds = Self.clampedPad(prePadSeconds, fallback: Self.defaultPrePadSeconds)
        self.postPadSeconds = Self.clampedPad(postPadSeconds, fallback: Self.defaultPostPadSeconds)
        self.keepRetakesAsDisabledClips = keepRetakesAsDisabledClips
    }

    static func clampedMinSilence(_ value: Double) -> Double {
        guard value.isFinite else { return defaultMinSilenceSeconds }
        return min(max(value, minSilenceRange.lowerBound), minSilenceRange.upperBound)
    }

    static func clampedPad(_ value: Double, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, padRange.lowerBound), padRange.upperBound)
    }
}

nonisolated struct RoughCutClip: Identifiable, Equatable, Hashable, Sendable {
    let index: Int
    let sourceStartSeconds: Double
    let sourceEndSeconds: Double
    let recordStartSeconds: Double
    let recordEndSeconds: Double
    let firstWordIndex: Int
    let lastWordIndex: Int
    let wordCount: Int
    let passIndex: Int

    var id: Int { index }

    var durationSeconds: Double {
        max(0, sourceEndSeconds - sourceStartSeconds)
    }
}

nonisolated struct RoughCutDiscardedClip: Identifiable, Equatable, Hashable, Sendable {
    let index: Int
    let sourceStartSeconds: Double
    let sourceEndSeconds: Double
    let anchorClipIndex: Int
    let passIndex: Int
    let previewText: String

    var id: Int { index }

    var durationSeconds: Double {
        max(0, sourceEndSeconds - sourceStartSeconds)
    }
}

nonisolated struct RoughCutSummary: Equatable, Hashable, Sendable {
    let originalDurationSeconds: Double
    let roughCutDurationSeconds: Double
    let retakeSecondsRemoved: Double
    let silenceSecondsRemoved: Double
    let keptClipCount: Int
    let discardedRetakeClipCount: Int

    init(
        originalDurationSeconds: Double,
        roughCutDurationSeconds: Double,
        retakeSecondsRemoved: Double,
        silenceSecondsRemoved: Double,
        keptClipCount: Int,
        discardedRetakeClipCount: Int
    ) {
        let safeOrig = Self.sanitizedNonNegative(originalDurationSeconds)
        let safeRough = min(safeOrig, Self.sanitizedNonNegative(roughCutDurationSeconds))
        let safeRetake = Self.sanitizedNonNegative(retakeSecondsRemoved)
        let safeSilence = Self.sanitizedNonNegative(silenceSecondsRemoved)
        self.originalDurationSeconds = safeOrig
        self.roughCutDurationSeconds = safeRough
        self.retakeSecondsRemoved = safeRetake
        self.silenceSecondsRemoved = safeSilence
        self.keptClipCount = max(0, keptClipCount)
        self.discardedRetakeClipCount = max(0, discardedRetakeClipCount)
    }

    var totalSavedSeconds: Double {
        retakeSecondsRemoved + silenceSecondsRemoved
    }

    var savedPercentage: Double {
        guard keptClipCount > 0, originalDurationSeconds > 0 else { return 0 }
        let raw = (totalSavedSeconds / originalDurationSeconds) * 100.0
        guard raw.isFinite else { return 0 }
        return min(100.0, max(0.0, raw))
    }

    var isAvailable: Bool {
        keptClipCount > 0
    }

    var hasCuts: Bool {
        keptClipCount > 0 && totalSavedSeconds >= 0.05
    }

    var formattedSavedDuration: String {
        Self.formatCompactDuration(totalSavedSeconds)
    }

    var spokenSavedDuration: String {
        Self.formatSpokenDuration(totalSavedSeconds)
    }

    var savingsReasonLabel: String {
        let hasRetakes = retakeSecondsRemoved >= 0.01
        let hasSilence = silenceSecondsRemoved >= 0.01
        if hasRetakes && hasSilence { return "retakes & silence" }
        if hasRetakes { return "retakes" }
        return "silence"
    }

    var spokenReasonLabel: String {
        let hasRetakes = retakeSecondsRemoved >= 0.01
        let hasSilence = silenceSecondsRemoved >= 0.01
        if hasRetakes && hasSilence { return "retakes and silence" }
        if hasRetakes { return "retakes" }
        return "silence"
    }

    /// Full preview badge string for post-take summary surfaces:
    /// e.g. `"Rough Cut ready · Cuts 4m 18s of retakes & silence (34% faster)"`.
    var badgeText: String {
        guard isAvailable else { return "" }
        guard hasCuts else { return "Rough Cut ready · Clean take (no cuts needed)" }
        let roundedPct = Int(savedPercentage.rounded())
        let pctLabel = roundedPct >= 1 ? "\(roundedPct)% faster" : "<1% faster"
        return "Rough Cut ready · Cuts \(formattedSavedDuration) of \(savingsReasonLabel) (\(pctLabel))"
    }

    /// Concise single-line badge for narrow rows and compact overlays.
    var compactBadgeText: String {
        guard isAvailable else { return "" }
        guard hasCuts else { return "Rough Cut · Clean take" }
        let roundedPct = Int(savedPercentage.rounded())
        let pctLabel = roundedPct >= 1 ? "\(roundedPct)%" : "<1%"
        return "Rough Cut · -\(formattedSavedDuration) (\(pctLabel))"
    }

    /// Micro pill for narrow iOS gallery tiles (only shown when cuts exist).
    var tilePillText: String? {
        guard hasCuts else { return nil }
        return "-\(formattedSavedDuration)"
    }

    /// Spoken VoiceOver summary using full time units so `"4m 18s"` is never read as `"4 meters 18 seconds"`.
    var accessibilityDescription: String {
        guard isAvailable else { return "" }
        guard hasCuts else { return "Rough cut ready. Clean take, no cuts needed." }
        let roundedPct = Int(savedPercentage.rounded())
        let pctSpoken = roundedPct >= 1 ? "\(roundedPct) percent faster" : "less than 1 percent faster"
        return "Rough cut ready. Cuts \(spokenSavedDuration) of \(spokenReasonLabel), \(pctSpoken)."
    }

    private static func sanitizedNonNegative(_ value: Double) -> Double {
        value.isFinite ? max(0, value) : 0
    }

    static func formatCompactDuration(_ seconds: Double) -> String {
        let safe = sanitizedNonNegative(seconds)
        if safe >= 0.05 && safe < 0.5 {
            return "<1s"
        }
        let total = max(0, Int(safe.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%dh %02dm %02ds", hours, minutes, secs)
        }
        if minutes > 0 {
            return "\(minutes)m \(secs)s"
        }
        return "\(secs)s"
    }

    static func formatSpokenDuration(_ seconds: Double) -> String {
        let safe = sanitizedNonNegative(seconds)
        if safe >= 0.05 && safe < 0.5 {
            return "less than 1 second"
        }
        let total = max(0, Int(safe.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        var parts: [String] = []
        if hours > 0 {
            parts.append(hours == 1 ? "1 hour" : "\(hours) hours")
        }
        if minutes > 0 {
            parts.append(minutes == 1 ? "1 minute" : "\(minutes) minutes")
        }
        if secs > 0 || parts.isEmpty {
            parts.append(secs == 1 ? "1 second" : "\(secs) seconds")
        }
        return parts.joined(separator: " ")
    }
}

nonisolated struct RoughCutPlan: Equatable, Hashable, Sendable {
    let options: RoughCutOptions
    let clips: [RoughCutClip]
    let discardedRetakes: [RoughCutDiscardedClip]
    let summary: RoughCutSummary

    var isAvailable: Bool {
        !clips.isEmpty
    }
}

// MARK: - Clean-Pass Segment Solver

nonisolated enum RoughCutBuilder {
    private static let cmx3600MaxEvents = 999
    private static let maxXMLAttributeLength = 256
    private static let maxXMLNoteLength = 512

    private struct SanitizedWord: Sendable {
        let wordIndex: Int
        let text: String
        let startSeconds: Double
        let endSeconds: Double
        let passIndex: Int
    }

    private struct CleanRun: Sendable {
        var rawStart: Double
        var rawEnd: Double
        var paddedStart: Double
        var paddedEnd: Double
        var firstWordIndex: Int
        var lastWordIndex: Int
        var wordCount: Int
        var passIndex: Int
        var separatedFromPreviousByRetake: Bool
        var previousGapEarliestDiscardedStart: Double?
        var previousGapLatestDiscardedEnd: Double?
    }

    private struct RawDiscardedSpan: Sendable {
        var startSeconds: Double
        var endSeconds: Double
        var passIndex: Int
        var previewWords: [String]
    }

    /// Deterministically solves the clean-pass cut list, discarded retake spans, and exact
    /// additive time-saved summary in O(N log N + C + R) time.
    static func build(
        from record: TakeTranscriptRecord,
        options: RoughCutOptions = .default
    ) -> RoughCutPlan {
        let sanitizedRecordDuration: Double = {
            guard record.durationSeconds.isFinite else { return 0 }
            return min(max(0, record.durationSeconds), VideoTimebase.maxExportSeconds)
        }()

        // 1. Sanitize all word timings BEFORE any sorting to guarantee strict weak ordering (no NaN).
        var sanitized: [SanitizedWord] = []
        sanitized.reserveCapacity(record.wordTimings.count)
        var maxWordEnd: Double = 0
        for sample in record.wordTimings {
            guard sample.startSeconds.isFinite, sample.endSeconds.isFinite else { continue }
            let start = min(max(0, sample.startSeconds), VideoTimebase.maxExportSeconds)
            let rawEnd = min(max(0, sample.endSeconds), VideoTimebase.maxExportSeconds)
            let end = min(max(start + 0.05, rawEnd), VideoTimebase.maxExportSeconds)
            if end > maxWordEnd { maxWordEnd = end }
            sanitized.append(SanitizedWord(
                wordIndex: max(0, sample.wordIndex),
                text: sample.text,
                startSeconds: start,
                endSeconds: end,
                passIndex: max(0, sample.passIndex)
            ))
        }

        let effectiveOriginalDuration = max(sanitizedRecordDuration, maxWordEnd)

        guard !sanitized.isEmpty else {
            return RoughCutPlan(
                options: options,
                clips: [],
                discardedRetakes: [],
                summary: RoughCutSummary(
                    originalDurationSeconds: effectiveOriginalDuration,
                    roughCutDurationSeconds: effectiveOriginalDuration,
                    retakeSecondsRemoved: 0,
                    silenceSecondsRemoved: 0,
                    keptClipCount: 0,
                    discardedRetakeClipCount: 0
                )
            )
        }

        // 2. Single-pass index-based clean/discarded partition (matching TakeTranscriptRecord.resolvedWordTimings).
        var winningIdxByWord: [Int: Int] = [:]
        winningIdxByWord.reserveCapacity(sanitized.count)
        for (idx, word) in sanitized.enumerated() {
            if let existingIdx = winningIdxByWord[word.wordIndex] {
                let existing = sanitized[existingIdx]
                if word.passIndex > existing.passIndex
                    || (word.passIndex == existing.passIndex && word.startSeconds >= existing.startSeconds) {
                    winningIdxByWord[word.wordIndex] = idx
                }
            } else {
                winningIdxByWord[word.wordIndex] = idx
            }
        }

        var cleanWords: [SanitizedWord] = []
        cleanWords.reserveCapacity(winningIdxByWord.count)
        var discardedWords: [SanitizedWord] = []
        discardedWords.reserveCapacity(max(0, sanitized.count - winningIdxByWord.count))

        for (idx, word) in sanitized.enumerated() {
            if winningIdxByWord[word.wordIndex] == idx {
                cleanWords.append(word)
            } else {
                discardedWords.append(word)
            }
        }

        cleanWords.sort { lhs, rhs in
            if lhs.startSeconds != rhs.startSeconds {
                return lhs.startSeconds < rhs.startSeconds
            }
            return lhs.wordIndex < rhs.wordIndex
        }

        discardedWords.sort { lhs, rhs in
            if lhs.startSeconds != rhs.startSeconds {
                return lhs.startSeconds < rhs.startSeconds
            }
            if lhs.endSeconds != rhs.endSeconds {
                return lhs.endSeconds < rhs.endSeconds
            }
            return lhs.passIndex < rhs.passIndex
        }

        // 3. Build sorted disjoint merged discarded intervals (for O(1) amortized barrier queries)
        //    and pass-grouped discarded spans (for disabled B-lane retake clips).
        var mergedDiscardedRanges: [(start: Double, end: Double)] = []
        var rawDiscardedSpans: [RawDiscardedSpan] = []
        for word in discardedWords {
            if let last = mergedDiscardedRanges.last, word.startSeconds <= last.end {
                mergedDiscardedRanges[mergedDiscardedRanges.count - 1].end = max(last.end, word.endSeconds)
            } else {
                mergedDiscardedRanges.append((word.startSeconds, word.endSeconds))
            }

            if let lastSpan = rawDiscardedSpans.last,
               lastSpan.passIndex == word.passIndex,
               (word.startSeconds - lastSpan.endSeconds) < options.minSilenceToCutSeconds {
                let idx = rawDiscardedSpans.count - 1
                rawDiscardedSpans[idx].endSeconds = max(lastSpan.endSeconds, word.endSeconds)
                if rawDiscardedSpans[idx].previewWords.count < 6 {
                    rawDiscardedSpans[idx].previewWords.append(word.text)
                }
            } else {
                rawDiscardedSpans.append(RawDiscardedSpan(
                    startSeconds: word.startSeconds,
                    endSeconds: word.endSeconds,
                    passIndex: word.passIndex,
                    previewWords: [word.text]
                ))
            }
        }

        // 4. Group clean words into contiguous runs in O(N + R) using a monotonic pointer into discarded ranges.
        var runs: [CleanRun] = []
        runs.reserveCapacity(min(cleanWords.count, 64))

        let firstWord = cleanWords[0]
        runs.append(CleanRun(
            rawStart: firstWord.startSeconds,
            rawEnd: firstWord.endSeconds,
            paddedStart: firstWord.startSeconds,
            paddedEnd: firstWord.endSeconds,
            firstWordIndex: firstWord.wordIndex,
            lastWordIndex: firstWord.wordIndex,
            wordCount: 1,
            passIndex: firstWord.passIndex,
            separatedFromPreviousByRetake: false,
            previousGapEarliestDiscardedStart: nil,
            previousGapLatestDiscardedEnd: nil
        ))

        var dScan = 0
        for i in 1..<cleanWords.count {
            let prev = cleanWords[i - 1]
            let curr = cleanWords[i]

            while dScan < mergedDiscardedRanges.count && mergedDiscardedRanges[dScan].end <= prev.startSeconds {
                dScan += 1
            }

            var hasInterveningRetake = false
            var earliestDiscStart: Double? = nil
            var latestDiscEnd: Double? = nil

            var probe = dScan
            while probe < mergedDiscardedRanges.count {
                let range = mergedDiscardedRanges[probe]
                if range.start >= curr.endSeconds { break }

                let overlapsGap = range.end > prev.endSeconds && range.start < curr.startSeconds
                let backfillBetweenPasses = curr.passIndex != prev.passIndex
                    && range.start >= prev.startSeconds
                    && range.start < curr.startSeconds

                if overlapsGap || backfillBetweenPasses {
                    hasInterveningRetake = true
                    if let currentEarliest = earliestDiscStart {
                        earliestDiscStart = min(currentEarliest, range.start)
                    } else {
                        earliestDiscStart = range.start
                    }
                    if let currentLatest = latestDiscEnd {
                        latestDiscEnd = max(currentLatest, range.end)
                    } else {
                        latestDiscEnd = range.end
                    }
                }
                probe += 1
            }

            let gap = curr.startSeconds - prev.endSeconds
            if hasInterveningRetake || gap >= options.minSilenceToCutSeconds {
                runs.append(CleanRun(
                    rawStart: curr.startSeconds,
                    rawEnd: curr.endSeconds,
                    paddedStart: curr.startSeconds,
                    paddedEnd: curr.endSeconds,
                    firstWordIndex: curr.wordIndex,
                    lastWordIndex: curr.wordIndex,
                    wordCount: 1,
                    passIndex: curr.passIndex,
                    separatedFromPreviousByRetake: hasInterveningRetake,
                    previousGapEarliestDiscardedStart: earliestDiscStart,
                    previousGapLatestDiscardedEnd: latestDiscEnd
                ))
            } else {
                let idx = runs.count - 1
                runs[idx].rawEnd = max(runs[idx].rawEnd, curr.endSeconds)
                runs[idx].paddedEnd = runs[idx].rawEnd
                runs[idx].firstWordIndex = min(runs[idx].firstWordIndex, curr.wordIndex)
                runs[idx].lastWordIndex = max(runs[idx].lastWordIndex, curr.wordIndex)
                runs[idx].wordCount += 1
                runs[idx].passIndex = curr.passIndex
            }
        }

        // 5. Apply breath padding (prePadSeconds / postPadSeconds) with barrier clamping and silence-only merges.
        var mergedRuns: [CleanRun] = []
        mergedRuns.reserveCapacity(runs.count)

        for var run in runs {
            if mergedRuns.isEmpty {
                // Leading edge of first run.
                let leadingDiscardedEnd = mergedDiscardedRanges.last(where: { $0.start < run.rawStart })?.end
                if leadingDiscardedEnd == nil && run.rawStart < options.minSilenceToCutSeconds {
                    run.paddedStart = 0.0
                } else {
                    let desiredStart = max(0.0, run.rawStart - options.prePadSeconds)
                    let barrier = leadingDiscardedEnd ?? 0.0
                    run.paddedStart = min(run.rawStart, max(desiredStart, barrier))
                }
                mergedRuns.append(run)
                continue
            }

            let prevIdx = mergedRuns.count - 1
            let prev = mergedRuns[prevIdx]

            if !run.separatedFromPreviousByRetake {
                // Silence-only boundary: merge if breath padding bridges the gap.
                let desiredPrevEnd = min(effectiveOriginalDuration, prev.rawEnd + options.postPadSeconds)
                let desiredCurrStart = max(0.0, run.rawStart - options.prePadSeconds)
                if desiredPrevEnd >= desiredCurrStart {
                    mergedRuns[prevIdx].rawEnd = max(prev.rawEnd, run.rawEnd)
                    mergedRuns[prevIdx].paddedEnd = mergedRuns[prevIdx].rawEnd
                    mergedRuns[prevIdx].firstWordIndex = min(prev.firstWordIndex, run.firstWordIndex)
                    mergedRuns[prevIdx].lastWordIndex = max(prev.lastWordIndex, run.lastWordIndex)
                    mergedRuns[prevIdx].wordCount += run.wordCount
                    mergedRuns[prevIdx].passIndex = run.passIndex
                } else {
                    mergedRuns[prevIdx].paddedEnd = desiredPrevEnd
                    run.paddedStart = desiredCurrStart
                    mergedRuns.append(run)
                }
            } else {
                // Retake boundary: NEVER merge across discarded retake speech.
                let rightBarrier = run.previousGapEarliestDiscardedStart ?? run.rawStart
                let leftBarrier = run.previousGapLatestDiscardedEnd ?? prev.rawEnd

                var prevEnd = max(prev.rawEnd, min(prev.rawEnd + options.postPadSeconds, rightBarrier))
                var currStart = min(run.rawStart, max(run.rawStart - options.prePadSeconds, leftBarrier))

                prevEnd = min(effectiveOriginalDuration, max(prev.paddedStart + 0.01, prevEnd))
                currStart = max(0.0, min(run.rawEnd, currStart))

                if prevEnd > currStart {
                    let midpoint = (prev.rawEnd + run.rawStart) * 0.5
                    let clampedMid = max(prev.paddedStart + 0.01, min(run.rawEnd, midpoint))
                    prevEnd = min(prevEnd, clampedMid)
                    currStart = max(currStart, prevEnd)
                }

                mergedRuns[prevIdx].paddedEnd = prevEnd
                run.paddedStart = currStart
                mergedRuns.append(run)
            }
        }

        // Trailing edge of final run.
        if !mergedRuns.isEmpty {
            let lastIdx = mergedRuns.count - 1
            let lastRun = mergedRuns[lastIdx]
            let trailingDiscardedStart = mergedDiscardedRanges.first(where: { $0.end > lastRun.rawEnd })?.start
            if trailingDiscardedStart == nil && (effectiveOriginalDuration - lastRun.rawEnd) < options.minSilenceToCutSeconds {
                mergedRuns[lastIdx].paddedEnd = effectiveOriginalDuration
            } else {
                let desiredEnd = min(effectiveOriginalDuration, lastRun.rawEnd + options.postPadSeconds)
                let barrier = trailingDiscardedStart ?? effectiveOriginalDuration
                mergedRuns[lastIdx].paddedEnd = max(lastRun.rawEnd, min(desiredEnd, barrier))
            }
        }

        // 6. Final monotonic clamping & sequential RoughCutClip construction.
        var clips: [RoughCutClip] = []
        clips.reserveCapacity(mergedRuns.count)
        var recordCursor: Double = 0
        var prevEndLimit: Double = 0

        for run in mergedRuns {
            let clampedStart = min(effectiveOriginalDuration, max(prevEndLimit, run.paddedStart))
            let clampedEnd = min(effectiveOriginalDuration, max(clampedStart, run.paddedEnd))
            guard clampedEnd - clampedStart > 0.0001 else { continue }
            let dur = clampedEnd - clampedStart
            clips.append(RoughCutClip(
                index: clips.count,
                sourceStartSeconds: clampedStart,
                sourceEndSeconds: clampedEnd,
                recordStartSeconds: recordCursor,
                recordEndSeconds: recordCursor + dur,
                firstWordIndex: run.firstWordIndex,
                lastWordIndex: run.lastWordIndex,
                wordCount: run.wordCount,
                passIndex: run.passIndex
            ))
            recordCursor += dur
            prevEndLimit = clampedEnd
        }

        guard !clips.isEmpty else {
            return RoughCutPlan(
                options: options,
                clips: [],
                discardedRetakes: [],
                summary: RoughCutSummary(
                    originalDurationSeconds: effectiveOriginalDuration,
                    roughCutDurationSeconds: effectiveOriginalDuration,
                    retakeSecondsRemoved: 0,
                    silenceSecondsRemoved: 0,
                    keptClipCount: 0,
                    discardedRetakeClipCount: 0
                )
            )
        }

        // 7. Build discarded retake clips clipped strictly outside kept clips (O(R + C) two-pointer).
        var discardedClips: [RoughCutDiscardedClip] = []
        discardedClips.reserveCapacity(rawDiscardedSpans.count)
        var clipPtr = 0

        for span in rawDiscardedSpans {
            while clipPtr < clips.count && clips[clipPtr].sourceEndSeconds <= span.startSeconds {
                clipPtr += 1
            }

            var cursor = max(0, span.startSeconds)
            let spanEnd = min(effectiveOriginalDuration, span.endSeconds)
            var probe = clipPtr

            while cursor < spanEnd && probe < clips.count {
                let kept = clips[probe]
                if kept.sourceStartSeconds >= spanEnd {
                    break
                }
                if kept.sourceStartSeconds > cursor {
                    let segEnd = min(spanEnd, kept.sourceStartSeconds)
                    if segEnd - cursor >= 0.005 {
                        discardedClips.append(RoughCutDiscardedClip(
                            index: discardedClips.count,
                            sourceStartSeconds: cursor,
                            sourceEndSeconds: segEnd,
                            anchorClipIndex: probe,
                            passIndex: span.passIndex,
                            previewText: span.previewWords.joined(separator: " ")
                        ))
                    }
                }
                cursor = max(cursor, kept.sourceEndSeconds)
                probe += 1
            }

            if cursor < spanEnd && (spanEnd - cursor) >= 0.005 {
                let anchorIdx = probe < clips.count ? probe : max(0, clips.count - 1)
                discardedClips.append(RoughCutDiscardedClip(
                    index: discardedClips.count,
                    sourceStartSeconds: cursor,
                    sourceEndSeconds: spanEnd,
                    anchorClipIndex: anchorIdx,
                    passIndex: span.passIndex,
                    previewText: span.previewWords.joined(separator: " ")
                ))
            }
        }

        // 8. Exact additive complement accounting: retakeSecondsRemoved + silenceSecondsRemoved == totalSavedSeconds.
        var retakeSecondsRemoved: Double = 0
        var silenceSecondsRemoved: Double = 0
        var discPtr = 0

        func accountCutGap(start gStart: Double, end gEnd: Double) {
            let gapDur = gEnd - gStart
            guard gapDur > 1e-9 else { return }

            while discPtr < mergedDiscardedRanges.count && mergedDiscardedRanges[discPtr].end <= gStart {
                discPtr += 1
            }

            var probe = discPtr
            var hasOverlap = false
            var silenceSubTotal: Double = 0
            var cursor = gStart

            while probe < mergedDiscardedRanges.count {
                let dRange = mergedDiscardedRanges[probe]
                if dRange.start >= gEnd { break }
                let ovStart = max(gStart, dRange.start)
                let ovEnd = min(gEnd, dRange.end)
                if ovEnd > ovStart {
                    hasOverlap = true
                    let subGap = ovStart - cursor
                    if subGap >= options.minSilenceToCutSeconds {
                        silenceSubTotal += subGap
                    }
                    cursor = max(cursor, ovEnd)
                }
                probe += 1
            }

            if !hasOverlap {
                silenceSecondsRemoved += gapDur
            } else {
                let tailSubGap = gEnd - cursor
                if tailSubGap >= options.minSilenceToCutSeconds {
                    silenceSubTotal += tailSubGap
                }
                let clampedSilence = min(gapDur, max(0, silenceSubTotal))
                silenceSecondsRemoved += clampedSilence
                retakeSecondsRemoved += max(0, gapDur - clampedSilence)
            }
        }

        if let firstClip = clips.first, firstClip.sourceStartSeconds > 0 {
            accountCutGap(start: 0, end: firstClip.sourceStartSeconds)
        }
        for i in 0..<(clips.count - 1) {
            accountCutGap(start: clips[i].sourceEndSeconds, end: clips[i + 1].sourceStartSeconds)
        }
        if let lastClip = clips.last, lastClip.sourceEndSeconds < effectiveOriginalDuration {
            accountCutGap(start: lastClip.sourceEndSeconds, end: effectiveOriginalDuration)
        }

        let summary = RoughCutSummary(
            originalDurationSeconds: effectiveOriginalDuration,
            roughCutDurationSeconds: recordCursor,
            retakeSecondsRemoved: retakeSecondsRemoved,
            silenceSecondsRemoved: silenceSecondsRemoved,
            keptClipCount: clips.count,
            discardedRetakeClipCount: discardedClips.count
        )

        return RoughCutPlan(
            options: options,
            clips: clips,
            discardedRetakes: discardedClips,
            summary: summary
        )
    }

    // MARK: - Shared Frame-Quantized Timeline

    private struct QuantizedPrimaryClip: Sendable {
        let clip: RoughCutClip
        let sourceStartFrame: Int64
        let sourceEndFrame: Int64
        let recordStartFrame: Int64
        let recordEndFrame: Int64

        var durationFrames: Int64 {
            sourceEndFrame - sourceStartFrame
        }
    }

    private struct QuantizedDisabledClip: Sendable {
        let discarded: RoughCutDiscardedClip
        let sourceStartFrame: Int64
        let durationFrames: Int64
        let anchorPrimaryIndex: Int
        let parentLocalOffsetFrame: Int64
        let lane: Int
    }

    private struct RemappedClipMarker: Sendable {
        let marker: TakeMarker
        let sourceFrame: Int64
        let isWinningChapter: Bool
    }

    private struct QuantizedTimeline: Sendable {
        let primaryClips: [QuantizedPrimaryClip]
        let disabledClipsByPrimaryIndex: [Int: [QuantizedDisabledClip]]
        let markersByPrimaryIndex: [Int: [RemappedClipMarker]]
        let totalSequenceFrames: Int64
        let assetDurationFrames: Int64
    }

    private static func maxFramesBelow24Hours(for timebase: VideoTimebase) -> Int64 {
        let fps = Int64(timebase.nominalIntegerFPS)
        if !timebase.isDropFrame {
            return (24 * 3_600 * fps) - 1
        }
        let dropFrames: Int64 = (timebase == .fps59_94DF) ? 4 : 2
        let framesPer10Min = (fps * 60 * 10) - (dropFrames * 9)
        return (24 * 6 * framesPer10Min) - 1
    }

    private static func quantize(
        record: TakeTranscriptRecord,
        plan: RoughCutPlan,
        timebase: VideoTimebase,
        includeDisabledRetakes: Bool,
        clampTo24Hours: Bool,
        startFrameOffset: Int64 = 0
    ) -> QuantizedTimeline {
        let frameCap: Int64 = clampTo24Hours
            ? max(0, maxFramesBelow24Hours(for: timebase) - max(0, startFrameOffset))
            : Int64.max / 4

        var primaryClips: [QuantizedPrimaryClip] = []
        primaryClips.reserveCapacity(plan.clips.count)
        var oldToNewPrimaryIndex: [Int: Int] = [:]
        oldToNewPrimaryIndex.reserveCapacity(plan.clips.count)

        var prevSourceEndFrame: Int64 = 0
        var recordCursorFrame: Int64 = 0
        var maxSourceEndFrame: Int64 = 0

        for (oldIdx, clip) in plan.clips.enumerated() {
            let rawStart = min(frameCap, timebase.snappedFrameCount(seconds: clip.sourceStartSeconds))
            let rawEnd = min(frameCap, timebase.snappedFrameCount(seconds: clip.sourceEndSeconds))

            let startFrame = max(rawStart, prevSourceEndFrame)
            if clampTo24Hours && (startFrame >= frameCap || recordCursorFrame >= frameCap) {
                break
            }

            var endFrame = rawEnd
            if endFrame <= startFrame {
                if rawEnd <= prevSourceEndFrame && !primaryClips.isEmpty {
                    // Collapsed to 0 frames after quantization; skip without duplicating source frames.
                    continue
                }
                endFrame = min(frameCap, startFrame + 1)
            }

            var durFrames = endFrame - startFrame
            if clampTo24Hours && recordCursorFrame + durFrames > frameCap {
                durFrames = frameCap - recordCursorFrame
                endFrame = startFrame + durFrames
            }
            guard durFrames >= 1 else { continue }

            let newIdx = primaryClips.count
            oldToNewPrimaryIndex[oldIdx] = newIdx
            primaryClips.append(QuantizedPrimaryClip(
                clip: clip,
                sourceStartFrame: startFrame,
                sourceEndFrame: endFrame,
                recordStartFrame: recordCursorFrame,
                recordEndFrame: recordCursorFrame + durFrames
            ))
            prevSourceEndFrame = endFrame
            recordCursorFrame += durFrames
            if endFrame > maxSourceEndFrame { maxSourceEndFrame = endFrame }
        }

        // Assign disabled retake clips to surviving primary clips with global non-overlapping lanes.
        var disabledByPrimary: [Int: [QuantizedDisabledClip]] = [:]
        if includeDisabledRetakes && !primaryClips.isEmpty && !plan.discardedRetakes.isEmpty {
            var laneOccupiedUntilSeqFrame: [Int: Int64] = [:]

            for discarded in plan.discardedRetakes {
                let rawStart = timebase.snappedFrameCount(seconds: discarded.sourceStartSeconds)
                let rawEnd = timebase.snappedFrameCount(seconds: discarded.sourceEndSeconds)
                let durFrames = max(1, rawEnd - rawStart)
                let discEnd = rawStart + durFrames
                if discEnd > maxSourceEndFrame { maxSourceEndFrame = discEnd }

                // Find surviving anchor primary clip index.
                var anchorIdx = oldToNewPrimaryIndex[discarded.anchorClipIndex]
                if anchorIdx == nil {
                    anchorIdx = primaryClips.firstIndex(where: { $0.clip.index >= discarded.anchorClipIndex })
                        ?? (primaryClips.count - 1)
                }
                let resolvedAnchor = min(max(0, anchorIdx ?? 0), primaryClips.count - 1)
                let parent = primaryClips[resolvedAnchor]

                // Connected clip offset MUST be in parent clip's local media coordinate system:
                // [parent.sourceStartFrame, parent.sourceEndFrame - 1].
                let localOffsetFrame = parent.sourceStartFrame
                let anchorSeqFrame = parent.recordStartFrame

                // Pick lowest positive lane >= 1 that is unoccupied across the entire spine at anchorSeqFrame.
                var chosenLane = 1
                while let occupiedUntil = laneOccupiedUntilSeqFrame[chosenLane], occupiedUntil > anchorSeqFrame {
                    chosenLane += 1
                }
                laneOccupiedUntilSeqFrame[chosenLane] = anchorSeqFrame + durFrames

                disabledByPrimary[resolvedAnchor, default: []].append(QuantizedDisabledClip(
                    discarded: discarded,
                    sourceStartFrame: rawStart,
                    durationFrames: durFrames,
                    anchorPrimaryIndex: resolvedAnchor,
                    parentLocalOffsetFrame: localOffsetFrame,
                    lane: chosenLane
                ))
            }
        }

        // Kind-aware marker remapping onto owning primary clips in O(M log M + M log C).
        var rawMarkersByPrimary: [Int: [(marker: TakeMarker, frame: Int64)]] = [:]
        if !primaryClips.isEmpty && !record.markers.isEmpty {
            let eligibleMarkers = record.markers
                .filter { $0.kind != .retake && $0.timestampSeconds.isFinite }
                .sorted { lhs, rhs in
                    if lhs.timestampSeconds != rhs.timestampSeconds {
                        return lhs.timestampSeconds < rhs.timestampSeconds
                    }
                    return NLEMarkerExporter.chapterPriority(for: lhs.kind) > NLEMarkerExporter.chapterPriority(for: rhs.kind)
                }

            for marker in eligibleMarkers {
                let ts = min(max(0, marker.timestampSeconds), VideoTimebase.maxExportSeconds)
                let isStructuralChapter = (marker.kind == .chapter || marker.kind == .pageBreak || marker.kind == .goodTakeStart)

                let targetIdx: Int
                let targetFrame: Int64

                if let containingIdx = findContainingClipIndex(at: ts, in: primaryClips) {
                    let clip = primaryClips[containingIdx]
                    let snapped = timebase.snappedFrameCount(seconds: ts)
                    targetIdx = containingIdx
                    targetFrame = min(max(clip.sourceStartFrame, snapped), clip.sourceEndFrame - 1)
                } else if isStructuralChapter {
                    // Snap structural chapter/page markers forward to the owning clip by wordIndex or timestamp.
                    if let wordMatchIdx = primaryClips.firstIndex(where: {
                        marker.wordIndex >= $0.clip.firstWordIndex && marker.wordIndex <= $0.clip.lastWordIndex
                    }), primaryClips[wordMatchIdx].clip.sourceEndSeconds >= ts {
                        targetIdx = wordMatchIdx
                        targetFrame = primaryClips[wordMatchIdx].sourceStartFrame
                    } else if let nextIdx = firstClipStartingAtOrAfter(ts, in: primaryClips) {
                        targetIdx = nextIdx
                        targetFrame = primaryClips[nextIdx].sourceStartFrame
                    } else {
                        targetIdx = primaryClips.count - 1
                        targetFrame = primaryClips[targetIdx].sourceEndFrame - 1
                    }
                } else {
                    // .manual / .stageCue in cut silence: snap to nearest kept clip boundary.
                    if let nextIdx = firstClipStartingAtOrAfter(ts, in: primaryClips) {
                        if nextIdx > 0 {
                            let prevDist = abs(ts - primaryClips[nextIdx - 1].clip.sourceEndSeconds)
                            let nextDist = abs(primaryClips[nextIdx].clip.sourceStartSeconds - ts)
                            if prevDist < nextDist {
                                targetIdx = nextIdx - 1
                                targetFrame = primaryClips[targetIdx].sourceEndFrame - 1
                            } else {
                                targetIdx = nextIdx
                                targetFrame = primaryClips[nextIdx].sourceStartFrame
                            }
                        } else {
                            targetIdx = nextIdx
                            targetFrame = primaryClips[nextIdx].sourceStartFrame
                        }
                    } else {
                        targetIdx = primaryClips.count - 1
                        targetFrame = primaryClips[targetIdx].sourceEndFrame - 1
                    }
                }

                rawMarkersByPrimary[targetIdx, default: []].append((marker, targetFrame))
            }
        }

        // Deduplicate winning chapter-marker per frame per clip AFTER clamping.
        // sortedEntries is already ordered by (frame ASC, chapterPriority DESC, timestampSeconds ASC),
        // so the first chapter-eligible marker at each frame is uniquely the winner even if marker UUIDs collide.
        var markersByPrimary: [Int: [RemappedClipMarker]] = [:]
        for (clipIdx, entries) in rawMarkersByPrimary {
            let sortedEntries = entries.sorted { lhs, rhs in
                if lhs.frame != rhs.frame { return lhs.frame < rhs.frame }
                let lp = NLEMarkerExporter.chapterPriority(for: lhs.marker.kind)
                let rp = NLEMarkerExporter.chapterPriority(for: rhs.marker.kind)
                if lp != rp { return lp > rp }
                return lhs.marker.timestampSeconds < rhs.marker.timestampSeconds
            }
            var claimedChapterFrames = Set<Int64>()
            markersByPrimary[clipIdx] = sortedEntries.map { entry in
                let isChapterEligible = NLEMarkerExporter.chapterPriority(for: entry.marker.kind) > 0
                let isWinner = isChapterEligible && claimedChapterFrames.insert(entry.frame).inserted
                return RemappedClipMarker(
                    marker: entry.marker,
                    sourceFrame: entry.frame,
                    isWinningChapter: isWinner
                )
            }
        }

        let snappedOrig = timebase.snappedFrameCount(seconds: plan.summary.originalDurationSeconds)
        let assetDurationFrames = max(1, max(snappedOrig, maxSourceEndFrame))

        return QuantizedTimeline(
            primaryClips: primaryClips,
            disabledClipsByPrimaryIndex: disabledByPrimary,
            markersByPrimaryIndex: markersByPrimary,
            totalSequenceFrames: recordCursorFrame,
            assetDurationFrames: assetDurationFrames
        )
    }

    /// Binary search for the primary clip containing `timestamp` (`sourceStart <= timestamp <= sourceEnd`).
    private static func findContainingClipIndex(
        at timestamp: Double,
        in clips: [QuantizedPrimaryClip]
    ) -> Int? {
        var low = 0
        var high = clips.count - 1
        while low <= high {
            let mid = low + (high - low) / 2
            let c = clips[mid].clip
            if timestamp < c.sourceStartSeconds {
                high = mid - 1
            } else if timestamp > c.sourceEndSeconds {
                low = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }

    /// Binary search for the first primary clip with `sourceStartSeconds >= timestamp`.
    private static func firstClipStartingAtOrAfter(
        _ timestamp: Double,
        in clips: [QuantizedPrimaryClip]
    ) -> Int? {
        var low = 0
        var high = clips.count
        while low < high {
            let mid = low + (high - low) / 2
            if clips[mid].clip.sourceStartSeconds < timestamp {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low < clips.count ? low : nil
    }

    // MARK: - FCPXML v1.10 Rough-Cut Exporter

    /// Exports a DTD-valid `.FCPXML` v1.10 rough-cut timeline at an integer frame rate.
    static func exportFCPXML(
        from record: TakeTranscriptRecord,
        options: RoughCutOptions = .default,
        frameRate: Int = 30,
        mediaFilename: String? = nil
    ) -> String {
        let tb = VideoTimebase.forIntegerFPS(TakeExportFormat.normalizedFrameRate(frameRate))
        return exportFCPXML(from: record, options: options, timebase: tb, mediaFilename: mediaFilename)
    }

    /// Exports a DTD-valid `.FCPXML` v1.10 rough-cut timeline using exact rational `VideoTimebase`
    /// and optional camera start timecode offset (for example `01:00:00:00`).
    static func exportFCPXML(
        from record: TakeTranscriptRecord,
        options: RoughCutOptions = .default,
        timebase: VideoTimebase,
        mediaFilename: String? = nil,
        startTimecodeSeconds: Double = 0
    ) -> String {
        let plan = build(from: record, options: options)
        return exportFCPXML(
            from: record,
            plan: plan,
            timebase: timebase,
            mediaFilename: mediaFilename,
            startTimecodeSeconds: startTimecodeSeconds
        )
    }

    /// Exports a DTD-valid `.FCPXML` v1.10 rough-cut timeline from a precomputed `RoughCutPlan`.
    static func exportFCPXML(
        from record: TakeTranscriptRecord,
        plan: RoughCutPlan,
        timebase: VideoTimebase,
        mediaFilename: String? = nil,
        startTimecodeSeconds: Double = 0
    ) -> String {
        let quantized = quantize(
            record: record,
            plan: plan,
            timebase: timebase,
            includeDisabledRetakes: plan.options.keepRetakesAsDisabledClips,
            clampTo24Hours: false
        )

        // Graceful fallback for 0-word takes: emit a valid single-gap FCPXML v1.10 document.
        guard !quantized.primaryClips.isEmpty else {
            return NLEMarkerExporter.exportFCPXML(
                from: record,
                timebase: timebase,
                startTimecodeSeconds: startTimecodeSeconds
            )
        }

        let startFrames = ExportTimecodeConfig(
            timebase: timebase,
            startTimecodeSeconds: startTimecodeSeconds
        ).startFrameOffset
        let tcStartStr = timebase.fcpxmlTime(forFrameCount: startFrames)
        let tcFormat = timebase.isDropFrame ? "DF" : "NDF"
        let oneFrameStr = timebase.fcpxmlTime(forFrameCount: 1)
        let seqDurationStr = timebase.fcpxmlTime(forFrameCount: quantized.totalSequenceFrames)
        let assetDurationStr = timebase.fcpxmlTime(forFrameCount: quantized.assetDurationFrames)

        let sanitizedTitle = NLEMarkerExporter.xmlEscape(record.scriptTitle)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTitleBase = sanitizedTitle.isEmpty ? "Untitled Take" : record.scriptTitle
        let escapedProjectName = xmlAttributeEscape(rawTitleBase, maxLength: maxXMLAttributeLength)
        let safeMediaName = resolveSafeMediaFilename(record: record, mediaFilename: mediaFilename)
        let escapedAssetName = xmlAttributeEscape(safeMediaName, maxLength: maxXMLAttributeLength)
        let escapedSrcURI = NLEMarkerExporter.xmlEscape("file:///\(strictPercentEncodePathSegment(safeMediaName))")

        var spineLines: [String] = []
        spineLines.reserveCapacity(quantized.primaryClips.count * 3)

        for (primaryIdx, primary) in quantized.primaryClips.enumerated() {
            let offsetStr = timebase.fcpxmlTime(forFrameCount: startFrames + primary.recordStartFrame)
            let startStr = timebase.fcpxmlTime(forFrameCount: startFrames + primary.sourceStartFrame)
            let durStr = timebase.fcpxmlTime(forFrameCount: primary.durationFrames)
            let clipName = xmlAttributeEscape("\(rawTitleBase) — Clip \(primaryIdx + 1)", maxLength: maxXMLAttributeLength)

            let disabledClips = quantized.disabledClipsByPrimaryIndex[primaryIdx] ?? []
            let markers = quantized.markersByPrimaryIndex[primaryIdx] ?? []

            if disabledClips.isEmpty && markers.isEmpty {
                spineLines.append(
                    "                        <asset-clip ref=\"r2\" offset=\"\(offsetStr)\" name=\"\(clipName)\" duration=\"\(durStr)\" start=\"\(startStr)\" format=\"r1\" tcFormat=\"\(tcFormat)\"/>"
                )
            } else {
                spineLines.append(
                    "                        <asset-clip ref=\"r2\" offset=\"\(offsetStr)\" name=\"\(clipName)\" duration=\"\(durStr)\" start=\"\(startStr)\" format=\"r1\" tcFormat=\"\(tcFormat)\">"
                )

                // DTD order: connected <asset-clip> elements MUST precede <marker>/<chapter-marker>.
                for disabled in disabledClips {
                    let dOffsetStr = timebase.fcpxmlTime(forFrameCount: startFrames + disabled.parentLocalOffsetFrame)
                    let dStartStr = timebase.fcpxmlTime(forFrameCount: startFrames + disabled.sourceStartFrame)
                    let dDurStr = timebase.fcpxmlTime(forFrameCount: disabled.durationFrames)
                    let preview = disabled.discarded.previewText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let rawRetakeName = preview.isEmpty
                        ? "Retake Pass \(disabled.discarded.passIndex + 1)"
                        : "Retake Pass \(disabled.discarded.passIndex + 1): \(preview)"
                    let escapedRetakeName = xmlAttributeEscape(rawRetakeName, maxLength: maxXMLAttributeLength)
                    spineLines.append(
                        "                            <asset-clip ref=\"r2\" lane=\"\(disabled.lane)\" offset=\"\(dOffsetStr)\" name=\"\(escapedRetakeName)\" duration=\"\(dDurStr)\" start=\"\(dStartStr)\" format=\"r1\" tcFormat=\"\(tcFormat)\" enabled=\"0\"/>"
                    )
                }

                for remapped in markers {
                    let mStartStr = timebase.fcpxmlTime(forFrameCount: startFrames + remapped.sourceFrame)
                    let valueEscaped = xmlAttributeEscape(remapped.marker.label, maxLength: maxXMLAttributeLength)
                    let noteEscaped = xmlAttributeEscape(remapped.marker.kind.displayLabel, maxLength: maxXMLNoteLength)
                    if remapped.isWinningChapter {
                        spineLines.append(
                            "                            <chapter-marker start=\"\(mStartStr)\" duration=\"\(oneFrameStr)\" value=\"\(valueEscaped)\" posterOffset=\"0s\" note=\"\(noteEscaped)\"/>"
                        )
                    } else if remapped.marker.kind == .stageCue {
                        spineLines.append(
                            "                            <marker start=\"\(mStartStr)\" duration=\"\(oneFrameStr)\" value=\"\(valueEscaped)\" completed=\"0\" note=\"\(noteEscaped)\"/>"
                        )
                    } else {
                        spineLines.append(
                            "                            <marker start=\"\(mStartStr)\" duration=\"\(oneFrameStr)\" value=\"\(valueEscaped)\" note=\"\(noteEscaped)\"/>"
                        )
                    }
                }

                spineLines.append("                        </asset-clip>")
            }
        }

        let spineBody = spineLines.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.10">
            <resources>
                <format id="r1" name="\(timebase.fcpxmlFormatName)" frameDuration="\(timebase.fcpxmlFrameDurationAttribute)" width="1920" height="1080"/>
                <asset id="r2" name="\(escapedAssetName)" start="\(tcStartStr)" duration="\(assetDurationStr)" format="r1" hasVideo="1" hasAudio="1" audioSources="1" audioChannels="2" audioRate="48000">
                    <media-rep kind="original-media" src="\(escapedSrcURI)"/>
                </asset>
            </resources>
            <library>
                <event name="Dante for Creators">
                    <project name="\(escapedProjectName) — Rough Cut">
                        <sequence format="r1" duration="\(seqDurationStr)" tcStart="\(tcStartStr)" tcFormat="\(tcFormat)">
                            <spine>
        \(spineBody)
                            </spine>
                        </sequence>
                    </project>
                </event>
            </library>
        </fcpxml>
        """
    }

    // MARK: - CMX 3600 EDL Rough-Cut Exporter

    /// Exports a CMX 3600 `.EDL` rough-cut timeline at an integer frame rate.
    static func exportEDL(
        from record: TakeTranscriptRecord,
        options: RoughCutOptions = .default,
        frameRate: Int = 30,
        mediaFilename: String? = nil
    ) -> String {
        let tb = VideoTimebase.forIntegerFPS(TakeExportFormat.normalizedFrameRate(frameRate))
        return exportEDL(from: record, options: options, timebase: tb, mediaFilename: mediaFilename)
    }

    /// Exports a CMX 3600 `.EDL` rough-cut timeline using exact SMPTE ST 12-1 timecodes (`VideoTimebase`)
    /// and optional camera start timecode offset.
    static func exportEDL(
        from record: TakeTranscriptRecord,
        options: RoughCutOptions = .default,
        timebase: VideoTimebase,
        mediaFilename: String? = nil,
        startTimecodeSeconds: Double = 0
    ) -> String {
        let plan = build(from: record, options: options)
        return exportEDL(
            from: record,
            plan: plan,
            timebase: timebase,
            mediaFilename: mediaFilename,
            startTimecodeSeconds: startTimecodeSeconds
        )
    }

    /// Exports a CMX 3600 `.EDL` rough-cut timeline from a precomputed `RoughCutPlan`.
    static func exportEDL(
        from record: TakeTranscriptRecord,
        plan: RoughCutPlan,
        timebase: VideoTimebase,
        mediaFilename: String? = nil,
        startTimecodeSeconds: Double = 0
    ) -> String {
        let startFrames = ExportTimecodeConfig(
            timebase: timebase,
            startTimecodeSeconds: startTimecodeSeconds
        ).startFrameOffset
        let safeTitle = NLEMarkerExporter.sanitizeEDLField(record.scriptTitle, maxLength: 120).uppercased()
        let fcm = timebase.isDropFrame ? "DROP FRAME" : "NON-DROP FRAME"
        let resolvedTitle = safeTitle.isEmpty ? "UNTITLED TAKE" : safeTitle

        let quantized = quantize(
            record: record,
            plan: plan,
            timebase: timebase,
            includeDisabledRetakes: false,
            clampTo24Hours: true,
            startFrameOffset: startFrames
        )

        let safeMediaName = resolveSafeMediaFilename(record: record, mediaFilename: mediaFilename)
        let sanitizedEDLName = NLEMarkerExporter.sanitizeEDLField(safeMediaName, maxLength: 255)
        let fallbackEDLName = "\(TakeExportFormat.sanitizedFilenameStem(from: record.scriptTitle))-Source.mov"
        let edlClipName = truncatePreservingExtension(
            sanitizedEDLName.isEmpty ? fallbackEDLName : sanitizedEDLName,
            maxLength: 120
        )

        let eventCount = min(quantized.primaryClips.count, cmx3600MaxEvents)
        var lines: [String] = []
        lines.reserveCapacity(3 + eventCount * 4)
        lines.append("TITLE: \(resolvedTitle)")
        lines.append("FCM: \(fcm)")
        lines.append("")

        let maxFrame24h = ExportTimecodeConfig.maxFrameCount24Hours(for: timebase) - 1
        for idx in 0..<eventCount {
            let primary = quantized.primaryClips[idx]
            let eventNum = String(format: "%03d", idx + 1)
            let srcInFrame = min(startFrames + primary.sourceStartFrame, max(0, maxFrame24h - 1))
            let srcOutFrame = min(max(srcInFrame + 1, startFrames + primary.sourceEndFrame), maxFrame24h)
            let recInFrame = min(startFrames + primary.recordStartFrame, max(0, maxFrame24h - 1))
            let recOutFrame = min(max(recInFrame + 1, startFrames + primary.recordEndFrame), maxFrame24h)
            let srcIn = NLEMarkerExporter.formatSMPTE(frameNumber: Int(clamping: srcInFrame), timebase: timebase)
            let srcOut = NLEMarkerExporter.formatSMPTE(frameNumber: Int(clamping: srcOutFrame), timebase: timebase)
            let recIn = NLEMarkerExporter.formatSMPTE(frameNumber: Int(clamping: recInFrame), timebase: timebase)
            let recOut = NLEMarkerExporter.formatSMPTE(frameNumber: Int(clamping: recOutFrame), timebase: timebase)

            // Standard CMX 3600 fixed columns: 3-digit event, 8-char reel ("AX      "), 4-char track ("AA/V"), cut ("C").
            lines.append("\(eventNum)  AX       AA/V  C        \(srcIn) \(srcOut) \(recIn) \(recOut)")
            lines.append("* FROM CLIP NAME: \(edlClipName)")

            if let clipMarkers = quantized.markersByPrimaryIndex[idx], !clipMarkers.isEmpty {
                for remapped in clipMarkers {
                    let safeLabel = NLEMarkerExporter.sanitizeEDLField(remapped.marker.label, maxLength: 100)
                    guard !safeLabel.isEmpty else { continue }
                    let kindTag = NLEMarkerExporter.sanitizeEDLField(remapped.marker.kind.displayLabel, maxLength: 24)
                    lines.append("* COMMENT: [\(kindTag)] \(safeLabel)")
                }
            }

            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Media Filename & URI Sanitization

    /// Resolves a safe display-only basename for NLE 1-click relink without exposing local paths or usernames.
    static func resolveSafeMediaFilename(
        record: TakeTranscriptRecord,
        mediaFilename: String? = nil
    ) -> String {
        if let explicit = OBSWebSocketProtocol.sanitizeOutputFilename(mediaFilename) {
            return explicit
        }
        if let obsName = OBSWebSocketProtocol.sanitizeOutputFilename(record.obsOutputFilename) {
            return obsName
        }
        let stem = TakeExportFormat.sanitizedFilenameStem(from: record.scriptTitle)
        return "\(stem)-Source.mov"
    }

    /// Strict RFC 3986 single-segment percent-encoding (allows only unreserved `A-Za-z0-9-._~`)
    /// so `/`, `%`, `&`, `'`, `"`, `<`, `>`, `?`, `#`, and spaces are always encoded.
    static func strictPercentEncodePathSegment(_ filename: String) -> String {
        let hexDigits: [Character] = Array("0123456789ABCDEF")
        var out = ""
        out.reserveCapacity(filename.utf8.count)
        for byte in filename.utf8 {
            let isUnreserved = (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A)             // a-z
                || (byte >= 0x30 && byte <= 0x39)             // 0-9
                || byte == 0x2D                               // -
                || byte == 0x2E                               // .
                || byte == 0x5F                               // _
                || byte == 0x7E                               // ~
            if isUnreserved {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append("%")
                out.append(hexDigits[Int(byte >> 4)])
                out.append(hexDigits[Int(byte & 0x0F)])
            }
        }
        return out
    }

    private static func xmlAttributeEscape(_ text: String, maxLength: Int) -> String {
        // Strip control/bidi scalars BEFORE capping length so control-padded titles never truncate prematurely.
        let stripped = text.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v == 0x09 || v == 0x0A || v == 0x0D { return true }
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) { return false }
            if v == 0xFFFE || v == 0xFFFF || v == 0x061C || v == 0x200E || v == 0x200F { return false }
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return false }
            return true
        }
        let clean = String(String.UnicodeScalarView(stripped))
        let trimmed = clean.count > maxLength ? String(clean.prefix(maxLength)) : clean
        return NLEMarkerExporter.xmlEscape(trimmed)
    }

    private static func truncatePreservingExtension(_ filename: String, maxLength: Int) -> String {
        guard filename.count > maxLength, maxLength > 4 else { return filename }
        if let dotIdx = filename.lastIndex(of: "."), dotIdx > filename.startIndex {
            let ext = String(filename[dotIdx...])
            if ext.count >= 2 && ext.count <= 12 && maxLength > ext.count + 1 {
                let stemBudget = maxLength - ext.count
                return String(filename.prefix(stemBudget)) + ext
            }
        }
        return String(filename.prefix(maxLength))
    }
}
