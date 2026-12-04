//
//  TableReadAlignmentBuilder.swift
//  Dante for Creators
//
//  3-tier word-level alignment cascade for Table-Read highlighting (`#45`):
//  - Tier 1: Exact Kokoro `predictedDurations` (`KokoroAlignmentBuilder`).
//  - Tier 2: Apple `AVSpeechSynthesizer` `toMarkerCallback` canonical markers
//    with duplicate coalescing, composed-character UTF-16 validation, CJK sub-word
//    projection, and LCS monotonic anchor alignment across lexicon rewrites.
//  - Tier 3: Compact deterministic adaptive-RMS proportional word allocation
//    for interactive Table-Read highlighting whenever Tier 1/2 markers are absent
//    or degenerate (strictly UI-only; never elevates `DanteTimingProvenance`).
//

import DanteSynthesisKit
import Foundation

nonisolated enum TableReadAlignmentBuilder {
    struct AlignmentOutcome: Sendable {
        let wordAlignments: [AlignedWordSpan]?
        let isExactProviderAlignment: Bool
    }

    /// Runs the 3-tier alignment cascade for a synthesized narration segment.
    /// `isExactProviderAlignment` is `true` ONLY for Tier 1 Kokoro token durations so
    /// Apple segments strictly preserve `.segmentEstimated` timing provenance (`SEC-7`, `API-3`).
    static func alignSegment(
        tokenIDs: [Int32]?,
        predictedDurations: [Int32]?,
        wordMarkers: [SpeechWordMarker],
        normalizedText: String?,
        pcmSamples: [Float],
        chunkStartSample: Int64,
        wordMappings: [PlannedWordMapping],
        vocabularyMap: [Character: Int32],
        isMandarin: Bool = false,
        droppedLeadingSilenceSamples: Int = 0
    ) -> AlignmentOutcome {
        // Tier 1: Exact Kokoro predictedDurations
        if let kokoro = KokoroAlignmentBuilder.alignChunk(
            tokenIDs: tokenIDs,
            predictedDurations: predictedDurations,
            normalizedText: normalizedText,
            pcmSampleCount: pcmSamples.count,
            chunkStartSample: chunkStartSample,
            wordMappings: wordMappings,
            vocabularyMap: vocabularyMap,
            isMandarin: isMandarin,
            droppedLeadingSilenceSamples: droppedLeadingSilenceSamples
        ) {
            return AlignmentOutcome(wordAlignments: kokoro, isExactProviderAlignment: true)
        }

        // Tier 2: Apple AVSpeechSynthesizer toMarkerCallback canonical markers
        if let apple = alignAppleMarkers(
            wordMarkers: wordMarkers,
            normalizedText: normalizedText,
            pcmSampleCount: pcmSamples.count,
            chunkStartSample: chunkStartSample,
            wordMappings: wordMappings
        ) {
            return AlignmentOutcome(wordAlignments: apple, isExactProviderAlignment: false)
        }

        // Tier 3: Adaptive-RMS proportional fallback (strictly UI-only)
        let proportional = alignProportional(
            pcmSamples: pcmSamples,
            chunkStartSample: chunkStartSample,
            wordMappings: wordMappings
        )
        return AlignmentOutcome(wordAlignments: proportional, isExactProviderAlignment: false)
    }

    // MARK: - Tier 2: Apple Marker Anchor Alignment

    static func alignAppleMarkers(
        wordMarkers: [SpeechWordMarker],
        normalizedText: String?,
        pcmSampleCount: Int,
        chunkStartSample: Int64,
        wordMappings: [PlannedWordMapping]
    ) -> [AlignedWordSpan]? {
        guard !wordMarkers.isEmpty,
              pcmSampleCount > 0,
              !wordMappings.isEmpty,
              let normalizedText, !normalizedText.isEmpty
        else { return nil }

        let nsNorm = normalizedText as NSString
        let normLen = nsNorm.length
        guard normLen > 0 else { return nil }

        struct CoalescedMarker {
            let startSample: Int
            let utf16Location: Int
            let utf16Length: Int
            let normalizedToken: String
        }

        // Validate UTF-16 bounds, snap to composed character sequences, sort in text order,
        // and coalesce duplicate ranges keeping the earliest sample offset (`COR-1`).
        var validSorted: [SpeechWordMarker] = []
        validSorted.reserveCapacity(wordMarkers.count)
        for marker in wordMarkers {
            guard marker.utf16Location >= 0,
                  marker.utf16Length > 0,
                  marker.utf16Location < normLen
            else { continue }
            let clampedLen = min(marker.utf16Length, normLen - marker.utf16Location)
            guard clampedLen > 0 else { continue }
            let composed = nsNorm.rangeOfComposedCharacterSequences(
                for: NSRange(location: marker.utf16Location, length: clampedLen)
            )
            guard composed.length > 0 else { continue }
            validSorted.append(
                SpeechWordMarker(
                    canonicalSampleOffset: min(pcmSampleCount, max(0, marker.canonicalSampleOffset)),
                    utf16Location: composed.location,
                    utf16Length: composed.length
                )
            )
        }
        guard !validSorted.isEmpty else { return nil }

        validSorted.sort { lhs, rhs in
            if lhs.utf16Location != rhs.utf16Location { return lhs.utf16Location < rhs.utf16Location }
            if lhs.utf16Length != rhs.utf16Length { return lhs.utf16Length < rhs.utf16Length }
            return lhs.canonicalSampleOffset < rhs.canonicalSampleOffset
        }

        var coalesced: [CoalescedMarker] = []
        coalesced.reserveCapacity(validSorted.count)
        for marker in validSorted {
            if let last = coalesced.last,
               last.utf16Location == marker.utf16Location,
               last.utf16Length == marker.utf16Length
            {
                continue
            }
            let sub = nsNorm.substring(with: NSRange(location: marker.utf16Location, length: marker.utf16Length))
            coalesced.append(
                CoalescedMarker(
                    startSample: marker.canonicalSampleOffset,
                    utf16Location: marker.utf16Location,
                    utf16Length: marker.utf16Length,
                    normalizedToken: normalizeToken(sub)
                )
            )
        }
        guard !coalesced.isEmpty else { return nil }

        // Reject degenerate marker streams (e.g. macOS voices emitting 0 for every word) on multi-word or multi-marker CJK units (`COR-1`, `m-2`).
        if wordMappings.count >= 2 || coalesced.count >= 2 {
            var advancingOffsets = 1
            var highestSeen = coalesced[0].startSample
            for idx in 1..<coalesced.count {
                if coalesced[idx].startSample > highestSeen {
                    advancingOffsets += 1
                    highestSeen = coalesced[idx].startSample
                }
            }
            if advancingOffsets < 2 {
                return nil
            }
        }

        // Compute monotonic non-overlapping [startSample, endSample) intervals per coalesced marker
        var markerRanges: [(start: Int64, end: Int64)] = []
        markerRanges.reserveCapacity(coalesced.count)
        var runningStart: Int64 = 0
        for idx in 0..<coalesced.count {
            let rawStart = Int64(coalesced[idx].startSample)
            let s0 = max(runningStart, min(Int64(pcmSampleCount - 1), rawStart))
            let rawNext = idx + 1 < coalesced.count ? Int64(coalesced[idx + 1].startSample) : Int64(pcmSampleCount)
            let s1 = max(s0 + 1, min(Int64(pcmSampleCount), rawNext))
            markerRanges.append((chunkStartSample + s0, chunkStartSample + s1))
            runningStart = min(Int64(pcmSampleCount - 1), s1)
        }

        // CJK single-span sub-word projection (`COR-6`)
        if wordMappings.count == 1, coalesced.count >= 2, containsCJK(wordMappings[0].originalText) {
            let base = wordMappings[0]
            let rawSpanLen = max(1, base.rawUTF16Length)
            return coalesced.enumerated().map { idx, mk in
                let startFrac = Double(mk.utf16Location) / Double(normLen)
                let endFrac = Double(mk.utf16Location + mk.utf16Length) / Double(normLen)
                let relStart = max(0, min(rawSpanLen - 1, Int((startFrac * Double(rawSpanLen)).rounded(.down))))
                let relEnd = max(relStart + 1, min(rawSpanLen, Int((endFrac * Double(rawSpanLen)).rounded(.up))))
                let subText = nsNorm.substring(with: NSRange(location: mk.utf16Location, length: mk.utf16Length))
                return AlignedWordSpan(
                    wordText: subText,
                    rawUTF16Location: base.rawUTF16Location + relStart,
                    rawUTF16Length: max(1, relEnd - relStart),
                    startSample: markerRanges[idx].start,
                    endSample: markerRanges[idx].end
                )
            }
        }

        let mCount = wordMappings.count
        let nCount = coalesced.count
        if mCount == nCount {
            return (0..<mCount).map { i in
                let m = wordMappings[i]
                let r = markerRanges[i]
                return AlignedWordSpan(
                    wordText: m.originalText,
                    rawUTF16Location: m.rawUTF16Location,
                    rawUTF16Length: m.rawUTF16Length,
                    startSample: r.start,
                    endSample: r.end
                )
            }
        }

        let markerTokens = coalesced.map(\.normalizedToken)
        let anchors = computeMonotonicAnchors(wordMappings: wordMappings, targetTokens: markerTokens)
        let projected = projectAnchors(mCount: mCount, targetCount: nCount, anchors: anchors)

        var spans: [AlignedWordSpan] = []
        spans.reserveCapacity(mCount)
        for i in 0..<mCount {
            let m = wordMappings[i]
            let range = projected[i]
            let s0 = markerRanges[range.lowerBound].start
            let s1 = max(s0 + 1, markerRanges[range.upperBound].end)
            spans.append(
                AlignedWordSpan(
                    wordText: m.originalText,
                    rawUTF16Location: m.rawUTF16Location,
                    rawUTF16Length: m.rawUTF16Length,
                    startSample: s0,
                    endSample: s1
                )
            )
        }
        return spans
    }

    // MARK: - Tier 3: Adaptive-RMS Proportional Fallback (UI-Only)

    static func alignProportional(
        pcmSamples: [Float],
        chunkStartSample: Int64,
        wordMappings: [PlannedWordMapping]
    ) -> [AlignedWordSpan]? {
        guard !pcmSamples.isEmpty, !wordMappings.isEmpty else { return nil }

        let (activeStart, activeEnd) = activeSpeechSampleBounds(in: pcmSamples)
        let activeLength = max(1, activeEnd - activeStart)

        struct WeightedToken {
            let text: String
            let rawUTF16Location: Int
            let rawUTF16Length: Int
            let weight: Double
        }

        var tokens: [WeightedToken] = []
        tokens.reserveCapacity(wordMappings.count)
        for mapping in wordMappings {
            if containsCJK(mapping.originalText) && mapping.originalText.count >= 4 {
                tokens.append(contentsOf: expandCJKMapping(mapping).map { sub in
                    WeightedToken(
                        text: sub.text,
                        rawUTF16Location: sub.rawUTF16Location,
                        rawUTF16Length: sub.rawUTF16Length,
                        weight: tokenDurationWeight(sub.text)
                    )
                })
            } else {
                tokens.append(
                    WeightedToken(
                        text: mapping.originalText,
                        rawUTF16Location: mapping.rawUTF16Location,
                        rawUTF16Length: mapping.rawUTF16Length,
                        weight: tokenDurationWeight(mapping.rewrittenText.isEmpty ? mapping.originalText : mapping.rewrittenText)
                    )
                )
            }
        }
        guard !tokens.isEmpty else { return nil }

        let totalWeight = max(1e-6, tokens.reduce(0.0) { $0 + $1.weight })
        var spans: [AlignedWordSpan] = []
        spans.reserveCapacity(tokens.count)

        var accumWeight = 0.0
        var prevSample = Int64(activeStart)
        for (idx, token) in tokens.enumerated() {
            accumWeight += token.weight
            let nextSample: Int64
            if idx == tokens.count - 1 {
                nextSample = Int64(activeEnd)
            } else {
                let frac = accumWeight / totalWeight
                nextSample = min(Int64(activeEnd), max(prevSample + 1, Int64(activeStart) + Int64((frac * Double(activeLength)).rounded())))
            }
            spans.append(
                AlignedWordSpan(
                    wordText: token.text,
                    rawUTF16Location: token.rawUTF16Location,
                    rawUTF16Length: token.rawUTF16Length,
                    startSample: chunkStartSample + prevSample,
                    endSample: chunkStartSample + max(prevSample + 1, nextSample)
                )
            )
            prevSample = nextSample
        }
        return spans
    }

    // MARK: - Helpers

    /// Strided adaptive RMS edge trim (`max(1e-4, peakRMS * 0.06)`) with `[0, count)` fallback
    /// for uniform/quiet buffers (`COR-7`).
    static func activeSpeechSampleBounds(in pcmSamples: [Float]) -> (start: Int, end: Int) {
        let count = pcmSamples.count
        guard count >= 480 else { return (0, count) }

        let windowSize = 240 // 10 ms at 24 kHz
        let windowCount = count / windowSize
        guard windowCount >= 2 else { return (0, count) }

        var rmsValues = [Float](repeating: 0, count: windowCount)
        var peakRMS: Float = 0
        for w in 0..<windowCount {
            let base = w * windowSize
            var sumSq: Float = 0
            var n = 0
            var i = base
            let limit = base + windowSize
            while i < limit {
                let s = pcmSamples[i]
                if s.isFinite {
                    sumSq += s * s
                    n += 1
                }
                i += 4
            }
            let rms = n > 0 ? sqrt(sumSq / Float(n)) : 0
            rmsValues[w] = rms
            if rms > peakRMS { peakRMS = rms }
        }

        guard peakRMS >= 1e-4 else { return (0, count) }
        let threshold = max(Float(1e-4), peakRMS * 0.06)

        var firstWindow = 0
        while firstWindow < windowCount && rmsValues[firstWindow] < threshold {
            firstWindow += 1
        }
        var lastWindow = windowCount - 1
        while lastWindow > firstWindow && rmsValues[lastWindow] < threshold {
            lastWindow -= 1
        }

        guard firstWindow <= lastWindow else { return (0, count) }
        let start = firstWindow * windowSize
        let end = min(count, (lastWindow + 1) * windowSize)
        guard end - start >= windowSize else { return (0, count) }
        return (start, end)
    }

    private static func tokenDurationWeight(_ token: String) -> Double {
        var weight = 0.0
        for scalar in token.unicodeScalars {
            if isCJKScalar(scalar) {
                weight += 1.6
            } else if CharacterSet.alphanumerics.contains(scalar) {
                weight += 1.0
            } else if scalar == "," || scalar == ";" || scalar == ":" || scalar == "、" || scalar == "，" {
                weight += 2.5
            } else if scalar == "." || scalar == "!" || scalar == "?" || scalar == "。" || scalar == "！" || scalar == "？" {
                weight += 4.0
            }
        }
        return max(1.0, weight)
    }

    private static func expandCJKMapping(_ mapping: PlannedWordMapping) -> [(text: String, rawUTF16Location: Int, rawUTF16Length: Int)] {
        let chars = Array(mapping.originalText)
        guard chars.count >= 4 else {
            return [(mapping.originalText, mapping.rawUTF16Location, mapping.rawUTF16Length)]
        }
        var result: [(String, Int, Int)] = []
        var cursorUTF16 = mapping.rawUTF16Location
        let maxEnd = mapping.rawUTF16Location + mapping.rawUTF16Length
        var idx = 0
        while idx < chars.count {
            let chunkEnd = min(chars.count, idx + 2)
            var slice = ""
            var sliceUTF16 = 0
            for j in idx..<chunkEnd {
                slice.append(chars[j])
                sliceUTF16 += chars[j].utf16.count
                // Break cleanly after CJK punctuation
                if chars[j] == "，" || chars[j] == "。" || chars[j] == "、" || chars[j] == "！" || chars[j] == "？" {
                    idx = j + 1
                    let clampedLen = max(1, min(sliceUTF16, maxEnd - cursorUTF16))
                    result.append((slice, cursorUTF16, clampedLen))
                    cursorUTF16 = min(maxEnd, cursorUTF16 + clampedLen)
                    slice = ""
                    sliceUTF16 = 0
                    break
                }
            }
            if !slice.isEmpty {
                let clampedLen = max(1, min(sliceUTF16, maxEnd - cursorUTF16))
                result.append((slice, cursorUTF16, clampedLen))
                cursorUTF16 = min(maxEnd, cursorUTF16 + clampedLen)
                idx = chunkEnd
            }
        }
        return result
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isCJKScalar)
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x3040...0x30FF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x4E00...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFF66...0xFF9F).contains(v)
    }

    private static func normalizeToken(_ token: String) -> String {
        token.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func computeMonotonicAnchors(
        wordMappings: [PlannedWordMapping],
        targetTokens: [String]
    ) -> [(wordIdx: Int, targetIdx: Int)] {
        let m = wordMappings.count
        let n = targetTokens.count
        guard m > 0, n > 0 else { return [] }
        // Guard against pathological O(m*n) memory on abnormally long unpunctuated units
        if m * n > 250_000 { return [] }
        let mTokens = wordMappings.map { normalizeToken($0.rewrittenText) }

        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 1...m {
            for j in 1...n {
                if !mTokens[i - 1].isEmpty && mTokens[i - 1] == targetTokens[j - 1] {
                    dp[i][j] = dp[i - 1][j - 1] + 1
                } else {
                    dp[i][j] = max(dp[i - 1][j], dp[i][j - 1])
                }
            }
        }

        var anchors: [(Int, Int)] = []
        var i = m
        var j = n
        while i > 0 && j > 0 {
            if !mTokens[i - 1].isEmpty && mTokens[i - 1] == targetTokens[j - 1] {
                anchors.append((i - 1, j - 1))
                i -= 1
                j -= 1
            } else if dp[i - 1][j] >= dp[i][j - 1] {
                i -= 1
            } else {
                j -= 1
            }
        }
        return anchors.reversed()
    }

    private static func projectAnchors(
        mCount: Int,
        targetCount: Int,
        anchors: [(wordIdx: Int, targetIdx: Int)]
    ) -> [ClosedRange<Int>] {
        var ranges = Array(repeating: 0...max(0, targetCount - 1), count: mCount)
        var bounded: [(wordIdx: Int, targetIdx: Int)] = [(-1, -1)]
        bounded.append(contentsOf: anchors)
        bounded.append((mCount, targetCount))

        for seg in 0..<(bounded.count - 1) {
            let left = bounded[seg]
            let right = bounded[seg + 1]

            if left.wordIdx >= 0 && left.wordIdx < mCount {
                let idx = max(0, min(targetCount - 1, left.targetIdx))
                ranges[left.wordIdx] = idx...idx
            }

            let uStart = left.wordIdx + 1
            let uEnd = right.wordIdx
            let uCount = uEnd - uStart
            guard uCount > 0 else { continue }

            let tStart = min(targetCount - 1, left.targetIdx + 1)
            let tEndExcl = max(tStart + 1, right.targetIdx)
            let tSpan = max(1, tEndExcl - tStart)

            for offset in 0..<uCount {
                let wIdx = uStart + offset
                let lo = min(targetCount - 1, tStart + (offset * tSpan) / uCount)
                let hi = min(targetCount - 1, max(lo, tStart + (((offset + 1) * tSpan) / uCount) - 1))
                ranges[wIdx] = lo...hi
            }
        }
        return ranges
    }
}
