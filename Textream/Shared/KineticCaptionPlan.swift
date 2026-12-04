//
//  KineticCaptionPlan.swift
//  Dante for Creators
//
//  Pure Foundation-only shared kinetic caption planner for multi-take scene stitching.
//  Re-times word timings from TakeTranscriptRecord (or evenly distributes clean spokenText
//  for Classic fallback) using exact stitched CMTime segment starts/durations, enforces
//  strictly monotonic non-overlapping phrase & word windows, and emits a stitched
//  TakeTranscriptRecord for SRT/VTT/FCPXML/EDL/CSV sidecar export.
//

import Foundation

nonisolated enum KineticCaptionStyle: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case boldPop
    case studioPill
    case minimalClassic

    var id: String { rawValue }

    var label: String {
        switch self {
        case .boldPop:        return "Bold Pop"
        case .studioPill:     return "Studio Pill"
        case .minimalClassic: return "Minimal Classic"
        }
    }

    var subtitle: String {
        switch self {
        case .boldPop:        return "High-contrast stroked words with active pop"
        case .studioPill:     return "Rounded backdrop with accent pill highlight"
        case .minimalClassic: return "Clean broadcast subtitle bar"
        }
    }
}

nonisolated enum KineticCaptionPosition: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case lowerThird
    case centerLower
    case upperThird

    var id: String { rawValue }

    var label: String {
        switch self {
        case .lowerThird:  return "Lower Third"
        case .centerLower: return "Center Lower"
        case .upperThird:  return "Upper Third"
        }
    }

    /// Fractional Y anchor in bottom-left CoreAnimation video coordinates (`0.0 = bottom`, `1.0 = top`).
    var normalizedBottomY: Double {
        switch self {
        case .lowerThird:  return 0.16
        case .centerLower: return 0.28
        case .upperThird:  return 0.76
        }
    }
}

nonisolated struct KineticCaptionSegmentInput: Equatable, Sendable {
    let sceneTitle: String
    let spokenText: String
    /// Exact start time in the stitched composition (`CMTimeGetSeconds(cursor)`).
    let timelineStartSeconds: Double
    /// Exact inserted duration in the stitched composition (`CMTimeGetSeconds(segmentDuration)`).
    let durationSeconds: Double
    let transcriptRecord: TakeTranscriptRecord?

    init(
        sceneTitle: String,
        spokenText: String,
        timelineStartSeconds: Double,
        durationSeconds: Double,
        transcriptRecord: TakeTranscriptRecord? = nil
    ) {
        self.sceneTitle = sceneTitle
        self.spokenText = spokenText
        self.timelineStartSeconds = timelineStartSeconds.isFinite ? max(0, timelineStartSeconds) : 0
        self.durationSeconds = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        self.transcriptRecord = transcriptRecord
    }
}

nonisolated struct KineticCaptionWord: Identifiable, Equatable, Sendable {
    let id: Int
    let text: String
    let startSeconds: Double
    let endSeconds: Double
}

nonisolated struct KineticCaptionPhrase: Identifiable, Equatable, Sendable {
    let id: Int
    let startSeconds: Double
    let endSeconds: Double
    let words: [KineticCaptionWord]
    let direction: PromptTextDirection

    var displayText: String {
        words.map(\.text).joined(separator: " ")
    }
}

nonisolated struct KineticCaptionPlan: Equatable, Sendable {
    let phrases: [KineticCaptionPhrase]
    let totalDurationSeconds: Double
    let stitchedTranscriptRecord: TakeTranscriptRecord
}

nonisolated enum KineticCaptionPlanner {
    static let minimumSegmentDuration: Double = 0.08
    static let minimumWordDuration: Double = 0.06
    static let minimumPhraseDuration: Double = 0.06

    static func buildPlan(
        segments: [KineticCaptionSegmentInput],
        scriptTitle: String,
        targetWPM: Int = ScriptMetrics.defaultWPM,
        isPortrait: Bool = true,
        scriptID: UUID? = nil,
        createdAt: Date = Date()
    ) -> KineticCaptionPlan {
        let maxCharsPerPhrase = isPortrait ? 22 : 36
        let maxWordsPerPhrase = isPortrait ? 4 : 6
        let silenceBreakThreshold: Double = 0.65

        var stitchedSamples: [WordTimingSample] = []
        var stitchedMarkers: [TakeMarker] = [
            TakeMarker(kind: .goodTakeStart, timestampSeconds: 0, label: "Stitched Take Start", wordIndex: 0)
        ]
        var nextGlobalWordIndex = 0
        var totalDuration: Double = 0

        var stitchedLocaleIdentifier: String? = nil

        for (segIdx, segment) in segments.enumerated() {
            let segStart = segment.timelineStartSeconds
            let segDuration = segment.durationSeconds
            guard segDuration >= minimumSegmentDuration else { continue }
            totalDuration = max(totalDuration, segStart + segDuration)

            if segIdx > 0 {
                let cleanTitle = segment.sceneTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                stitchedMarkers.append(
                    TakeMarker(
                        kind: .pageBreak,
                        timestampSeconds: segStart,
                        label: cleanTitle.isEmpty ? "Scene \(segIdx + 1)" : cleanTitle,
                        wordIndex: nextGlobalWordIndex
                    )
                )
            }

            let segmentWordOffset = nextGlobalWordIndex
            let resolvedWords: [(text: String, start: Double, end: Double, speaker: String?, confidence: Double?)]

            if let record = segment.transcriptRecord {
                if stitchedLocaleIdentifier == nil, let loc = record.localeIdentifier {
                    stitchedLocaleIdentifier = loc
                }
                let cleanTimings = record.resolvedWordTimings(cleanPassOnly: true)
                if !cleanTimings.isEmpty {
                    resolvedWords = cleanTimings.compactMap { sample in
                        let cleanText = sample.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleanText.isEmpty else { return nil }
                        let localStart = sample.startSeconds.isFinite
                            ? max(0, min(sample.startSeconds, max(0, segDuration - minimumWordDuration)))
                            : 0
                        let rawLocalEnd = sample.endSeconds.isFinite ? sample.endSeconds : localStart + minimumWordDuration
                        let localEnd = min(segDuration, max(localStart + minimumWordDuration, rawLocalEnd))
                        guard localEnd > localStart else { return nil }
                        return (cleanText, segStart + localStart, segStart + localEnd, sample.speaker, sample.confidence)
                    }
                } else {
                    resolvedWords = distributeFallbackWords(
                        spokenText: segment.spokenText,
                        segStart: segStart,
                        segDuration: segDuration
                    ).map { ($0.text, $0.start, $0.end, nil, nil) }
                }

                // Shift non-start markers from the recorded take into stitched timeline space.
                for marker in record.markers where marker.kind != .goodTakeStart {
                    let localT = max(0, min(marker.timestampSeconds, segDuration))
                    stitchedMarkers.append(
                        TakeMarker(
                            kind: marker.kind,
                            timestampSeconds: segStart + localT,
                            label: marker.label,
                            wordIndex: segmentWordOffset + marker.wordIndex
                        )
                    )
                }
            } else {
                resolvedWords = distributeFallbackWords(
                    spokenText: segment.spokenText,
                    segStart: segStart,
                    segDuration: segDuration
                ).map { ($0.text, $0.start, $0.end, nil, nil) }
            }

            for item in resolvedWords {
                stitchedSamples.append(
                    WordTimingSample(
                        wordIndex: nextGlobalWordIndex,
                        text: item.text,
                        startSeconds: item.start,
                        endSeconds: item.end,
                        passIndex: 0,
                        speaker: item.speaker,
                        confidence: item.confidence
                    )
                )
                nextGlobalWordIndex += 1
            }
        }

        // Chunk stitched samples into punchy kinetic phrases.
        var rawPhrases: [(words: [WordTimingSample], start: Double, end: Double)] = []
        var bucket: [WordTimingSample] = []
        var bucketChars = 0

        func flushBucket() {
            guard let first = bucket.first, let last = bucket.last else { return }
            rawPhrases.append((bucket, first.startSeconds, max(first.startSeconds + minimumPhraseDuration, last.endSeconds)))
            bucket.removeAll(keepingCapacity: true)
            bucketChars = 0
        }

        for sample in stitchedSamples {
            if let prev = bucket.last {
                let gap = sample.startSeconds - prev.endSeconds
                let projectedChars = bucketChars + (bucket.isEmpty ? 0 : 1) + sample.text.count
                let prevEndedSentence = endsSentence(prev.text)
                if gap > silenceBreakThreshold
                    || bucket.count >= maxWordsPerPhrase
                    || projectedChars > maxCharsPerPhrase
                    || (prevEndedSentence && bucket.count >= 2) {
                    flushBucket()
                }
            }
            bucketChars += (bucket.isEmpty ? 0 : 1) + sample.text.count
            bucket.append(sample)
        }
        flushBucket()

        // Enforce strictly non-overlapping monotonic boundaries for both phrases and intra-phrase words.
        var normalizedPhrases: [KineticCaptionPhrase] = []
        normalizedPhrases.reserveCapacity(rawPhrases.count)
        var previousPhraseEnd: Double = 0
        var globalWordID = 0

        for idx in 0..<rawPhrases.count {
            let raw = rawPhrases[idx]
            let start = max(previousPhraseEnd, raw.start)
            var end = max(start + minimumPhraseDuration, raw.end)
            if idx + 1 < rawPhrases.count {
                let nextStart = max(start, rawPhrases[idx + 1].start)
                if end > nextStart {
                    end = max(start + minimumPhraseDuration, nextStart)
                }
            }
            if totalDuration > 0 {
                end = min(end, totalDuration)
            }
            guard end - start >= minimumPhraseDuration else { continue }

            // Clamp and make every word inside this phrase strictly monotonic and non-overlapping.
            var phraseWords: [KineticCaptionWord] = []
            phraseWords.reserveCapacity(raw.words.count)
            let count = raw.words.count
            let fallbackSlice = (end - start) / Double(max(1, count))
            var wordCursor = start

            for (wPos, sample) in raw.words.enumerated() {
                let remainingWords = count - wPos
                let maxAllowedStart = max(wordCursor, end - Double(remainingWords) * 0.02)
                let wStart = min(maxAllowedStart, max(wordCursor, sample.startSeconds))
                var wEnd: Double
                if wPos + 1 < count {
                    let nextRawStart = raw.words[wPos + 1].startSeconds
                    let upperBound = min(end, max(wStart + 0.02, nextRawStart))
                    wEnd = min(upperBound, max(wStart + 0.02, sample.endSeconds))
                } else {
                    wEnd = end
                }
                if wEnd <= wStart {
                    wEnd = min(end, wStart + max(0.02, fallbackSlice))
                }
                guard wEnd > wStart else { continue }

                phraseWords.append(
                    KineticCaptionWord(
                        id: globalWordID,
                        text: sample.text,
                        startSeconds: wStart,
                        endSeconds: wEnd
                    )
                )
                globalWordID += 1
                wordCursor = wEnd
            }

            guard !phraseWords.isEmpty else { continue }
            let phraseText = phraseWords.map(\.text).joined(separator: " ")
            let direction = PromptTextDirection.inferred(from: phraseText)

            normalizedPhrases.append(
                KineticCaptionPhrase(
                    id: normalizedPhrases.count,
                    startSeconds: start,
                    endSeconds: end,
                    words: phraseWords,
                    direction: direction
                )
            )
            previousPhraseEnd = end
        }

        let stitchedRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: scriptTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Stitched Take" : scriptTitle,
            createdAt: createdAt,
            durationSeconds: totalDuration,
            targetWPM: ScriptMetrics.clampedWPM(targetWPM),
            wordTimings: stitchedSamples,
            markers: stitchedMarkers,
            scriptID: scriptID,
            localeIdentifier: stitchedLocaleIdentifier
        )

        return KineticCaptionPlan(
            phrases: normalizedPhrases,
            totalDurationSeconds: totalDuration,
            stitchedTranscriptRecord: stitchedRecord
        )
    }

    // MARK: - Helpers

    private static func distributeFallbackWords(
        spokenText: String,
        segStart: Double,
        segDuration: Double
    ) -> [(text: String, start: Double, end: Double)] {
        let prompt = PromptScript(TalkingPointsParser.sanitizeForSpeech(spokenText))
        let readable = prompt.words.filter { !$0.isAnnotation && !$0.text.isEmpty }
        guard !readable.isEmpty, segDuration >= minimumSegmentDuration else { return [] }

        let lead = min(0.15, segDuration * 0.1)
        let spanEnd = min(segDuration, max(lead + 0.05, segDuration - lead))
        let span = max(0.05, spanEnd - lead)

        // Weight each word lightly by character length so longer words linger slightly longer.
        let weights = readable.map { Double(max(2, $0.text.count)) }
        let totalWeight = max(1.0, weights.reduce(0, +))

        var cursor = lead
        var output: [(text: String, start: Double, end: Double)] = []
        output.reserveCapacity(readable.count)

        for (idx, word) in readable.enumerated() {
            let portion = span * (weights[idx] / totalWeight)
            let localStart = cursor
            let localEnd = (idx == readable.count - 1) ? spanEnd : min(spanEnd, cursor + max(0.03, portion))
            if localEnd > localStart {
                output.append((word.text, segStart + localStart, segStart + localEnd))
            }
            cursor = localEnd
        }

        return output
    }

    private static func endsSentence(_ text: String) -> Bool {
        let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "»"]
        var trimmed = text
        while let last = trimmed.last, closers.contains(last) {
            trimmed.removeLast()
        }
        guard let last = trimmed.last else { return false }
        return last == "." || last == "!" || last == "?" || last == "。" || last == "！" || last == "？"
    }
}
