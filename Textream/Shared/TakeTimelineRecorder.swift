//
//  TakeTimelineRecorder.swift
//  Dante for Creators
//
//  Records monotonic word-level timestamps and timeline markers (retakes,
//  chapters, page breaks, stage cues, manual markers) during a teleprompter take
//  for broadcast-ready caption (.srt/.vtt) and NLE marker (.fcpxml/.edl/.csv) export.
//

import Foundation

enum TakeMarkerKind: String, Codable, Equatable, Sendable {
    case goodTakeStart
    case retake
    case chapter
    case pageBreak
    case stageCue
    case manual

    nonisolated var displayLabel: String {
        switch self {
        case .goodTakeStart: return "Good Take"
        case .retake:        return "Retake"
        case .chapter:       return "Chapter"
        case .pageBreak:     return "Page Break"
        case .stageCue:      return "Stage Cue"
        case .manual:        return "Marker"
        }
    }
}

struct TakeMarker: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let kind: TakeMarkerKind
    let timestampSeconds: Double
    let label: String
    let wordIndex: Int

    nonisolated init(
        id: UUID = UUID(),
        kind: TakeMarkerKind,
        timestampSeconds: Double,
        label: String,
        wordIndex: Int = 0
    ) {
        self.id = id
        self.kind = kind
        self.timestampSeconds = max(0, timestampSeconds)
        self.label = label
        self.wordIndex = max(0, wordIndex)
    }
}

struct WordTimingSample: Codable, Equatable, Sendable {
    let wordIndex: Int
    let text: String
    let startSeconds: Double
    let endSeconds: Double
    /// Incremented whenever the speaker rewinds/retakes so clean-pass export can keep the latest take per word.
    let passIndex: Int
}

struct TakeTranscriptRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let scriptTitle: String
    let createdAt: Date
    let durationSeconds: Double
    let targetWPM: Int
    let wordTimings: [WordTimingSample]
    let markers: [TakeMarker]

    /// Returns word timings ordered chronologically, keeping only the latest (clean) pass
    /// for each word index when `cleanPassOnly` is true.
    nonisolated func resolvedWordTimings(cleanPassOnly: Bool = true) -> [WordTimingSample] {
        guard cleanPassOnly else {
            return wordTimings.sorted {
                if $0.startSeconds != $1.startSeconds { return $0.startSeconds < $1.startSeconds }
                return $0.wordIndex < $1.wordIndex
            }
        }
        var latestByWord: [Int: WordTimingSample] = [:]
        for sample in wordTimings {
            if let existing = latestByWord[sample.wordIndex] {
                if sample.passIndex > existing.passIndex
                    || (sample.passIndex == existing.passIndex && sample.startSeconds >= existing.startSeconds) {
                    latestByWord[sample.wordIndex] = sample
                }
            } else {
                latestByWord[sample.wordIndex] = sample
            }
        }
        return latestByWord.values.sorted {
            if $0.startSeconds != $1.startSeconds {
                return $0.startSeconds < $1.startSeconds
            }
            return $0.wordIndex < $1.wordIndex
        }
    }

    /// Synthesizes an estimated-timestamp chapter record directly from a `DanteScript`
    /// (covering both split `pageTitles` and inline `# Heading` lines) using `script.targetWPM`.
    nonisolated static func estimatedRecord(from script: DanteScript) -> TakeTranscriptRecord {
        let safeWPM = Double(ScriptMetrics.clampedWPM(script.targetWPM))
        let secondsPerWord = 60.0 / safeWPM
        var cumulativeWords = 0
        var lastTimestamp: Double = -1.0
        var markers: [TakeMarker] = []
        var timings: [WordTimingSample] = []

        func nextMonotonicTimestamp(forWordCount words: Int) -> Double {
            let raw = Double(words) * secondsPerWord
            let ts = lastTimestamp < 0 ? raw : max(raw, lastTimestamp + (1.0 / 30.0))
            lastTimestamp = ts
            return ts
        }

        for (pageIndex, pageText) in script.pages.enumerated() {
            let prompt = PromptScript(pageText)
            let pageTitle = script.titleForPage(at: pageIndex)

            if let pageTitle {
                let ts = nextMonotonicTimestamp(forWordCount: cumulativeWords)
                markers.append(TakeMarker(
                    kind: .chapter,
                    timestampSeconds: ts,
                    label: pageTitle,
                    wordIndex: cumulativeWords
                ))
            } else if script.pages.count > 1 {
                let ts = nextMonotonicTimestamp(forWordCount: cumulativeWords)
                markers.append(TakeMarker(
                    kind: .pageBreak,
                    timestampSeconds: ts,
                    label: "Page \(pageIndex + 1)",
                    wordIndex: cumulativeWords
                ))
            }

            let spokenWords = prompt.words.filter { !$0.isAnnotation }
            var emittedHeadingStarts = Set<Int>()
            var spokenCursor = 0

            for heading in prompt.chapterHeadings {
                while spokenCursor < spokenWords.count
                    && spokenWords[spokenCursor].characterRange.upperBound <= heading.characterRange.lowerBound {
                    spokenCursor += 1
                }
                if emittedHeadingStarts.insert(heading.characterRange.lowerBound).inserted {
                    let ts = nextMonotonicTimestamp(forWordCount: cumulativeWords + spokenCursor)
                    markers.append(TakeMarker(
                        kind: .chapter,
                        timestampSeconds: ts,
                        label: heading.title,
                        wordIndex: cumulativeWords + spokenCursor
                    ))
                }
            }

            for (idx, word) in spokenWords.enumerated() {
                let wStart = Double(cumulativeWords + idx) * secondsPerWord
                let wEnd = wStart + max(0.08, secondsPerWord)
                timings.append(WordTimingSample(
                    wordIndex: cumulativeWords + idx,
                    text: word.text,
                    startSeconds: wStart,
                    endSeconds: wEnd,
                    passIndex: 0
                ))
            }

            cumulativeWords += spokenWords.count
        }

        if markers.isEmpty {
            markers.append(TakeMarker(
                kind: .goodTakeStart,
                timestampSeconds: 0,
                label: script.displayTitle,
                wordIndex: 0
            ))
        }

        let estimatedDuration = max(
            Double(cumulativeWords) * secondsPerWord,
            (markers.map(\.timestampSeconds).max() ?? 0) + 1.0
        )
        return TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: script.displayTitle,
            createdAt: Date(),
            durationSeconds: estimatedDuration,
            targetWPM: script.targetWPM,
            wordTimings: timings,
            markers: markers
        )
    }
}

struct TakeTimelineRecorder: Sendable {
    private var script: PromptScript
    private var spokenWords: [PromptWord]
    private var startedAt: TimeInterval?
    private var lastEventAt: TimeInterval?
    private var lastSpokenWordCursor: Int = 0
    private var currentPassIndex: Int = 0
    private var currentPageIndex: Int = 0
    private var pageWordBase: [Int: Int] = [:]
    private var nextWordBase: Int = 0
    private var visitedPages: Set<Int> = []
    private var emittedInlineChapterOffsets: Set<Int> = []
    private var recordedTimings: [WordTimingSample] = []
    private var recordedMarkers: [TakeMarker] = []

    nonisolated init(script: PromptScript, initialPageIndex: Int = 0) {
        self.script = script
        let spoken = script.words.filter { !$0.isAnnotation }
        let safePage = max(0, initialPageIndex)
        self.spokenWords = spoken
        self.currentPageIndex = safePage
        self.pageWordBase = [safePage: 0]
        self.nextWordBase = spoken.count
        self.visitedPages = [safePage]
    }

    nonisolated var hasRecordedContent: Bool {
        !recordedTimings.isEmpty || !recordedMarkers.isEmpty
    }

    private nonisolated var currentWordBase: Int {
        pageWordBase[currentPageIndex] ?? 0
    }

    nonisolated mutating func reset(script: PromptScript? = nil, initialPageIndex: Int = 0) {
        if let script {
            self.script = script
            self.spokenWords = script.words.filter { !$0.isAnnotation }
        }
        let safePage = max(0, initialPageIndex)
        startedAt = nil
        lastEventAt = nil
        lastSpokenWordCursor = 0
        currentPassIndex = 0
        currentPageIndex = safePage
        pageWordBase = [safePage: 0]
        nextWordBase = spokenWords.count
        visitedPages = [safePage]
        emittedInlineChapterOffsets.removeAll(keepingCapacity: true)
        recordedTimings.removeAll(keepingCapacity: true)
        recordedMarkers.removeAll(keepingCapacity: true)
    }

    /// Anchors take start (for example, right when camera recording or reading begins).
    nonisolated mutating func markStart(
        at timestamp: TimeInterval,
        label: String = "Take Start",
        chapterTitle: String? = nil
    ) {
        if startedAt == nil {
            startedAt = timestamp
            lastEventAt = timestamp
            recordedMarkers.append(
                TakeMarker(kind: .goodTakeStart, timestampSeconds: 0, label: label, wordIndex: 0)
            )
            if let cleanTitle = chapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cleanTitle.isEmpty {
                recordedMarkers.append(
                    TakeMarker(kind: .chapter, timestampSeconds: 0, label: cleanTitle, wordIndex: 0)
                )
            }
        }
    }

    /// Transitions to another page in a multi-page script **without** erasing prior pages'
    /// timings or chapter markers. Backward revisits reuse the page's word-index base and
    /// increment `currentPassIndex` so clean-pass export deduplicates without duplicating pages.
    nonisolated mutating func switchPage(
        to script: PromptScript,
        pageIndex: Int,
        chapterTitle: String?,
        at timestamp: TimeInterval
    ) {
        if startedAt == nil {
            startedAt = timestamp
        }
        let elapsed = max(0, timestamp - (startedAt ?? timestamp))

        let spoken = script.words.filter { !$0.isAnnotation }
        self.script = script
        self.spokenWords = spoken
        self.currentPageIndex = pageIndex
        self.lastSpokenWordCursor = 0
        self.emittedInlineChapterOffsets.removeAll(keepingCapacity: true)
        // Always update lastEventAt so the first word on the new page doesn't back-project across idle time
        self.lastEventAt = timestamp

        if visitedPages.contains(pageIndex) {
            currentPassIndex += 1
        } else {
            visitedPages.insert(pageIndex)
            if pageWordBase[pageIndex] == nil {
                pageWordBase[pageIndex] = nextWordBase
                nextWordBase += spoken.count
            }
        }

        let base = currentWordBase
        let cleanTitle = chapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanTitle, !cleanTitle.isEmpty {
            recordedMarkers.append(
                TakeMarker(
                    kind: .chapter,
                    timestampSeconds: elapsed,
                    label: cleanTitle,
                    wordIndex: base
                )
            )
        } else {
            recordedMarkers.append(
                TakeMarker(
                    kind: .pageBreak,
                    timestampSeconds: elapsed,
                    label: "Page \(pageIndex + 1)",
                    wordIndex: base
                )
            )
        }
    }

    nonisolated mutating func recordProgress(
        characterOffset: Int,
        at timestamp: TimeInterval,
        isRetake: Bool = false
    ) {
        let clampedOffset = max(0, characterOffset)
        let newCursor = spokenWordCount(upTo: clampedOffset)
        let base = currentWordBase

        if startedAt == nil {
            guard newCursor > 0 else { return }
            startedAt = timestamp
            lastEventAt = timestamp
            recordedMarkers.append(
                TakeMarker(kind: .goodTakeStart, timestampSeconds: 0, label: "Take Start", wordIndex: 0)
            )
        }

        let startOrigin = startedAt ?? timestamp
        let elapsed = max(0, timestamp - startOrigin)
        let prevElapsed = max(0, (lastEventAt ?? timestamp) - startOrigin)

        // Emit inline `# Heading` chapter markers the first time reading crosses each heading
        if !script.chapterHeadings.isEmpty {
            for heading in script.chapterHeadings {
                if clampedOffset >= heading.characterRange.lowerBound
                    && emittedInlineChapterOffsets.insert(heading.characterRange.lowerBound).inserted {
                    recordedMarkers.append(
                        TakeMarker(
                            kind: .chapter,
                            timestampSeconds: elapsed,
                            label: heading.title,
                            wordIndex: base + newCursor
                        )
                    )
                }
            }
        }

        if isRetake || newCursor < lastSpokenWordCursor {
            currentPassIndex += 1
            let previewWord = newCursor < spokenWords.count ? spokenWords[newCursor].text : ""
            let label = previewWord.isEmpty ? "Retake" : "Retake from \"\(previewWord)\""
            recordedMarkers.append(
                TakeMarker(
                    kind: .retake,
                    timestampSeconds: elapsed,
                    label: label,
                    wordIndex: base + newCursor
                )
            )
            lastSpokenWordCursor = newCursor
            lastEventAt = timestamp
            return
        }

        guard newCursor > lastSpokenWordCursor else { return }
        let addedCount = newCursor - lastSpokenWordCursor
        let spanStart = max(0, min(prevElapsed, elapsed))
        let rawSpan = max(0.18 * Double(addedCount), elapsed - spanStart)
        // Cap long silence gaps before a burst so the caption cue starts right when speaking resumed.
        let effectiveSpan = min(rawSpan, max(0.35 * Double(addedCount), 4.0))
        let burstStart = max(0, elapsed - effectiveSpan)
        let stepDuration = effectiveSpan / Double(addedCount)

        for offsetIndex in 0..<addedCount {
            let wordIdx = lastSpokenWordCursor + offsetIndex
            guard wordIdx < spokenWords.count else { break }
            let word = spokenWords[wordIdx]
            let wStart = burstStart + Double(offsetIndex) * stepDuration
            let wEnd = max(wStart + 0.08, wStart + stepDuration)
            recordedTimings.append(
                WordTimingSample(
                    wordIndex: base + wordIdx,
                    text: word.text,
                    startSeconds: wStart,
                    endSeconds: wEnd,
                    passIndex: currentPassIndex
                )
            )
        }

        lastSpokenWordCursor = newCursor
        lastEventAt = timestamp
    }

    nonisolated mutating func recordPageBreak(
        pageNumber: Int,
        at timestamp: TimeInterval,
        chapterTitle: String? = nil
    ) {
        let elapsed = startedAt.map { max(0, timestamp - $0) } ?? 0
        let cleanTitle = chapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        recordedMarkers.append(
            TakeMarker(
                kind: (cleanTitle?.isEmpty == false) ? .chapter : .pageBreak,
                timestampSeconds: elapsed,
                label: (cleanTitle?.isEmpty == false) ? cleanTitle! : "Page \(pageNumber)",
                wordIndex: currentWordBase + lastSpokenWordCursor
            )
        )
    }

    nonisolated mutating func addManualMarker(label: String = "Studio Marker", at timestamp: TimeInterval) {
        let elapsed = startedAt.map { max(0, timestamp - $0) } ?? 0
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        recordedMarkers.append(
            TakeMarker(
                kind: .manual,
                timestampSeconds: elapsed,
                label: cleanLabel.isEmpty ? "Studio Marker" : cleanLabel,
                wordIndex: currentWordBase + lastSpokenWordCursor
            )
        )
    }

    nonisolated func makeRecord(
        at timestamp: TimeInterval,
        scriptTitle: String,
        targetWPM: Int
    ) -> TakeTranscriptRecord {
        let elapsed = startedAt.map { max(0, timestamp - $0) } ?? 0
        let maxEnd = recordedTimings.map(\.endSeconds).max() ?? 0
        let maxMarker = recordedMarkers.map(\.timestampSeconds).max() ?? 0
        let duration = max(elapsed, maxEnd, maxMarker)
        return TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: scriptTitle.isEmpty ? "Untitled Take" : scriptTitle,
            createdAt: Date(),
            durationSeconds: duration,
            targetWPM: ScriptMetrics.clampedWPM(targetWPM),
            wordTimings: recordedTimings,
            markers: recordedMarkers
        )
    }

    private nonisolated func spokenWordCount(upTo characterOffset: Int) -> Int {
        guard !spokenWords.isEmpty, characterOffset > 0 else { return 0 }
        var low = 0
        var high = spokenWords.count
        while low < high {
            let mid = (low + high) / 2
            if spokenWords[mid].characterRange.upperBound <= characterOffset {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }
}
