//
//  TakeTimelineRecorder.swift
//  Dante for Creators
//
//  Records monotonic word-level timestamps and timeline markers (retakes,
//  chapters, page breaks, stage cues, manual markers) during a teleprompter take
//  for broadcast-ready caption (.srt/.vtt) and NLE marker (.fcpxml/.edl/.csv) export.
//

import Foundation

nonisolated enum TakeMarkerKind: String, Codable, Equatable, Hashable, Sendable {
    case goodTakeStart
    case retake
    case chapter
    case pageBreak
    case stageCue
    case sponsorRead
    case manual
    case hookVariant
    case mainBodyStart

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self = TakeMarkerKind(rawValue: raw) ?? .manual
    }

    var displayLabel: String {
        switch self {
        case .goodTakeStart: return "Good Take"
        case .retake:        return "Retake"
        case .chapter:       return "Chapter"
        case .pageBreak:     return "Page Break"
        case .stageCue:      return "Stage Cue"
        case .sponsorRead:   return "Sponsor Read"
        case .manual:        return "Marker"
        case .hookVariant:   return "Hook Variant"
        case .mainBodyStart: return "Main Body"
        }
    }
}

nonisolated struct TakeMarker: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    let kind: TakeMarkerKind
    let timestampSeconds: Double
    let label: String
    let wordIndex: Int

    init(
        id: UUID = UUID(),
        kind: TakeMarkerKind,
        timestampSeconds: Double,
        label: String,
        wordIndex: Int = 0
    ) {
        self.id = id
        self.kind = kind
        self.timestampSeconds = timestampSeconds.isFinite ? max(0, timestampSeconds) : 0
        self.label = label
        self.wordIndex = max(0, wordIndex)
    }
}

nonisolated struct WordTimingSample: Codable, Equatable, Hashable, Sendable {
    let wordIndex: Int
    let text: String
    let startSeconds: Double
    let endSeconds: Double
    /// Incremented whenever the speaker rewinds/retakes so clean-pass export can keep the latest take per word.
    let passIndex: Int
    /// Optional speaker role/name attributed to this word (omitted on legacy/single-speaker sidecars when `nil`).
    let speaker: String?
    /// Optional alignment/recognition confidence in `[0.0, 1.0]` (`nil` when unmeasured).
    let confidence: Double?

    init(
        wordIndex: Int,
        text: String,
        startSeconds: Double,
        endSeconds: Double,
        passIndex: Int,
        speaker: String? = nil,
        confidence: Double? = nil
    ) {
        self.wordIndex = wordIndex
        self.text = text
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.passIndex = passIndex
        let trimmedSpeaker = speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.speaker = (trimmedSpeaker?.isEmpty == false) ? trimmedSpeaker : nil
        if let confidence, confidence.isFinite {
            self.confidence = min(1.0, max(0.0, confidence))
        } else {
            self.confidence = nil
        }
    }
}

nonisolated struct TakeTranscriptRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    let scriptID: UUID?
    let scriptTitle: String
    let createdAt: Date
    let durationSeconds: Double
    let targetWPM: Int
    let wordTimings: [WordTimingSample]
    let markers: [TakeMarker]
    let obsAnchored: Bool?
    let obsOutputFilename: String?
    /// Optional BCP-47 speech/script locale recorded with this take (e.g. `"en-US"`, `"ja-JP"`).
    let localeIdentifier: String?

    init(
        id: UUID,
        scriptTitle: String,
        createdAt: Date,
        durationSeconds: Double,
        targetWPM: Int,
        wordTimings: [WordTimingSample],
        markers: [TakeMarker],
        scriptID: UUID? = nil,
        obsAnchored: Bool? = nil,
        obsOutputFilename: String? = nil,
        localeIdentifier: String? = nil
    ) {
        self.id = id
        self.scriptID = scriptID
        self.scriptTitle = scriptTitle
        self.createdAt = createdAt
        self.durationSeconds = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        self.targetWPM = ScriptMetrics.clampedWPM(targetWPM)
        self.wordTimings = wordTimings
        self.markers = markers
        self.obsAnchored = obsAnchored
        self.obsOutputFilename = obsOutputFilename
        self.localeIdentifier = ScriptLanguageVariants.normalizeLocaleIdentifier(localeIdentifier)
    }

    func withOBSOutputFilename(_ filename: String) -> TakeTranscriptRecord {
        TakeTranscriptRecord(
            id: id,
            scriptTitle: scriptTitle,
            createdAt: createdAt,
            durationSeconds: durationSeconds,
            targetWPM: targetWPM,
            wordTimings: wordTimings,
            markers: markers,
            scriptID: scriptID,
            obsAnchored: obsAnchored,
            obsOutputFilename: filename,
            localeIdentifier: localeIdentifier
        )
    }

    func withScriptTitle(_ title: String) -> TakeTranscriptRecord {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != scriptTitle else { return self }
        return TakeTranscriptRecord(
            id: id,
            scriptTitle: trimmed,
            createdAt: createdAt,
            durationSeconds: durationSeconds,
            targetWPM: targetWPM,
            wordTimings: wordTimings,
            markers: markers,
            scriptID: scriptID,
            obsAnchored: obsAnchored,
            obsOutputFilename: obsOutputFilename,
            localeIdentifier: localeIdentifier
        )
    }

    /// Returns word timings ordered chronologically, keeping only the latest (clean) pass
    /// for each word index when `cleanPassOnly` is true.
    func resolvedWordTimings(cleanPassOnly: Bool = true) -> [WordTimingSample] {
        guard cleanPassOnly else {
            return wordTimings.sorted {
                if $0.startSeconds != $1.startSeconds {
                    return $0.startSeconds < $1.startSeconds
                }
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
        // Always sort chronologically by startSeconds so non-linear page revisits (e.g. P1 -> P2 -> P1)
        // produce strictly monotonic SRT/VTT captions aligned to the continuous recording timeline.
        return latestByWord.values.sorted {
            if $0.startSeconds != $1.startSeconds {
                return $0.startSeconds < $1.startSeconds
            }
            return $0.wordIndex < $1.wordIndex
        }
    }

    /// Synthesizes an estimated-timestamp chapter and sponsor-read record directly from a `DanteScript`
    /// (covering split `pageTitles`, inline `# Heading` lines, and `[LOCKED: ...]` blocks) using `script.targetWPM`.
    static func estimatedRecord(from script: DanteScript) -> TakeTranscriptRecord {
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

        enum InlineEventKind {
            case chapter(title: String)
            case sponsorRead
        }
        struct InlineEvent {
            let lowerBound: Int
            let sortRank: Int // 0 = chapter, 1 = sponsorRead
            let kind: InlineEventKind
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
            var events: [InlineEvent] = []
            events.reserveCapacity(prompt.chapterHeadings.count + prompt.lockedBlocks.count)

            for heading in prompt.chapterHeadings {
                if emittedHeadingStarts.insert(heading.characterRange.lowerBound).inserted {
                    events.append(InlineEvent(
                        lowerBound: heading.characterRange.lowerBound,
                        sortRank: 0,
                        kind: .chapter(title: heading.title)
                    ))
                }
            }
            for block in prompt.lockedBlocks where !block.characterRange.isEmpty {
                events.append(InlineEvent(
                    lowerBound: block.characterRange.lowerBound,
                    sortRank: 1,
                    kind: .sponsorRead
                ))
            }
            events.sort { lhs, rhs in
                if lhs.lowerBound != rhs.lowerBound {
                    return lhs.lowerBound < rhs.lowerBound
                }
                return lhs.sortRank < rhs.sortRank
            }

            var spokenCursor = 0
            for event in events {
                while spokenCursor < spokenWords.count
                    && spokenWords[spokenCursor].characterRange.upperBound <= event.lowerBound {
                    spokenCursor += 1
                }
                let ts = nextMonotonicTimestamp(forWordCount: cumulativeWords + spokenCursor)
                switch event.kind {
                case .chapter(let title):
                    markers.append(TakeMarker(
                        kind: .chapter,
                        timestampSeconds: ts,
                        label: title,
                        wordIndex: cumulativeWords + spokenCursor
                    ))
                case .sponsorRead:
                    markers.append(TakeMarker(
                        kind: .sponsorRead,
                        timestampSeconds: ts,
                        label: TakeMarkerKind.sponsorRead.displayLabel,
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
            markers: markers,
            scriptID: script.id,
            localeIdentifier: script.localeIdentifier
        )
    }
}

nonisolated struct TakeTimelineRecorder: Sendable {
    private var sessionID: UUID = UUID()
    private var script: PromptScript
    private var spokenWords: [PromptWord]
    private var currentPageIndex: Int
    private var baseOffsetByPage: [Int: Int]
    private var nextPageWordOffset: Int
    private var startedAt: TimeInterval?
    private var lastEventAt: TimeInterval?
    private var lastSpokenWordCursor: Int = 0
    private var currentPassIndex: Int = 0
    private var emittedInlineChapterOffsets: Set<Int> = []
    private var inlineChapterOffsetByMarkerID: [UUID: Int] = [:]
    private var emitLockedBlockMarkers: Bool
    private var emittedLockedBlockIndices: Set<Int> = []
    private var lockedBlockIndexByMarkerID: [UUID: Int] = [:]
    private var pendingInitialChapterTitle: String? = nil
    private var pendingInitialMarkerKind: TakeMarkerKind = .chapter
    private var initialChapterMarkerID: UUID? = nil
    private var recordedTimings: [WordTimingSample] = []
    private var recordedMarkers: [TakeMarker] = []
    private(set) var isOBSAnchored: Bool = false

    private static func normalizedChapterTitle(_ title: String?) -> String? {
        guard let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    init(
        script: PromptScript,
        initialPageIndex: Int = 0,
        initialChapterTitle: String? = nil,
        initialMarkerKind: TakeMarkerKind = .chapter,
        emitLockedBlockMarkers: Bool = true
    ) {
        let spoken = script.words.filter { !$0.isAnnotation }
        let safePage = max(0, initialPageIndex)
        self.script = script
        self.spokenWords = spoken
        self.currentPageIndex = safePage
        self.baseOffsetByPage = [safePage: 0]
        self.nextPageWordOffset = spoken.count
        self.emitLockedBlockMarkers = emitLockedBlockMarkers
        self.pendingInitialChapterTitle = Self.normalizedChapterTitle(initialChapterTitle)
        self.pendingInitialMarkerKind = initialMarkerKind
    }

    var currentSessionID: UUID {
        sessionID
    }

    var anchorTimestamp: TimeInterval? {
        startedAt
    }

    private var currentPageWordOffset: Int {
        baseOffsetByPage[currentPageIndex] ?? 0
    }

    /// Preserved for iOS callers (`PromptSessionController.hasRecordedTimeline`).
    var hasRecordedContent: Bool {
        !recordedTimings.isEmpty || !recordedMarkers.isEmpty
    }

    /// True only when at least one word timing or meaningful marker (manual/retake/pageBreak/stageCue/
    /// sponsorRead/non-initial chapter/hook/mainBody) was recorded, preventing empty 0-word aborted launches from cluttering Takes History.
    var hasMeaningfulContent: Bool {
        !recordedTimings.isEmpty || recordedMarkers.contains(where: { marker in
            if marker.kind == .goodTakeStart { return false }
            if let initialID = initialChapterMarkerID, marker.id == initialID {
                return false
            }
            return true
        })
    }

    mutating func reset(
        script: PromptScript? = nil,
        initialPageIndex: Int? = nil,
        initialChapterTitle: String? = nil,
        initialMarkerKind: TakeMarkerKind = .chapter
    ) {
        if let script {
            self.script = script
            self.spokenWords = script.words.filter { !$0.isAnnotation }
        }
        let safePage = max(0, initialPageIndex ?? currentPageIndex)
        sessionID = UUID()
        currentPageIndex = safePage
        baseOffsetByPage = [safePage: 0]
        nextPageWordOffset = spokenWords.count
        startedAt = nil
        lastEventAt = nil
        lastSpokenWordCursor = 0
        currentPassIndex = 0
        emittedInlineChapterOffsets.removeAll(keepingCapacity: true)
        inlineChapterOffsetByMarkerID.removeAll(keepingCapacity: true)
        emittedLockedBlockIndices.removeAll(keepingCapacity: true)
        lockedBlockIndexByMarkerID.removeAll(keepingCapacity: true)
        pendingInitialChapterTitle = Self.normalizedChapterTitle(initialChapterTitle)
        pendingInitialMarkerKind = initialMarkerKind
        initialChapterMarkerID = nil
        isOBSAnchored = false
        recordedTimings.removeAll(keepingCapacity: true)
        recordedMarkers.removeAll(keepingCapacity: true)
    }

    private mutating func emitInitialChapterIfNeeded(
        overrideTitle: String? = nil,
        overrideKind: TakeMarkerKind? = nil
    ) {
        guard initialChapterMarkerID == nil else { return }
        guard let title = Self.normalizedChapterTitle(overrideTitle) ?? pendingInitialChapterTitle else { return }
        let kind = overrideKind ?? pendingInitialMarkerKind
        let marker = TakeMarker(kind: kind, timestampSeconds: 0, label: title, wordIndex: 0)
        initialChapterMarkerID = marker.id
        pendingInitialChapterTitle = nil
        recordedMarkers.append(marker)
    }

    /// Anchors take start (for example, right when camera recording or reading begins).
    mutating func markStart(
        at timestamp: TimeInterval,
        label: String = "Take Start",
        isOBSAnchored: Bool = false,
        chapterTitle: String? = nil,
        markerKind: TakeMarkerKind? = nil
    ) {
        if startedAt == nil {
            startedAt = timestamp
            lastEventAt = timestamp
            self.isOBSAnchored = isOBSAnchored
            recordedMarkers.removeAll { $0.kind == .goodTakeStart }
            recordedMarkers.insert(
                TakeMarker(kind: .goodTakeStart, timestampSeconds: 0, label: label, wordIndex: 0),
                at: 0
            )
            emitInitialChapterIfNeeded(overrideTitle: chapterTitle, overrideKind: markerKind)
        }
    }

    /// Anchors or rebases take start time (for example, to a confirmed OBS_WEBSOCKET_OUTPUT_STARTED
    /// event), shifting any already-recorded timings/markers cleanly onto 00:00:00:00.
    mutating func anchorStart(
        at timestamp: TimeInterval,
        label: String = "OBS Record Start",
        isOBSAnchored: Bool = true,
        chapterTitle: String? = nil,
        markerKind: TakeMarkerKind? = nil
    ) {
        guard let oldStart = startedAt else {
            markStart(
                at: timestamp,
                label: label,
                isOBSAnchored: isOBSAnchored,
                chapterTitle: chapterTitle,
                markerKind: markerKind
            )
            return
        }

        let shift = oldStart - timestamp
        let pinnedInitialID = initialChapterMarkerID
        if shift >= 0 {
            recordedTimings = recordedTimings.map { sample in
                let shiftedStart = max(0, sample.startSeconds + shift)
                let shiftedEnd = max(shiftedStart + 0.08, sample.endSeconds + shift)
                return WordTimingSample(
                    wordIndex: sample.wordIndex,
                    text: sample.text,
                    startSeconds: shiftedStart,
                    endSeconds: shiftedEnd,
                    passIndex: sample.passIndex,
                    speaker: sample.speaker,
                    confidence: sample.confidence
                )
            }
            recordedMarkers = recordedMarkers.compactMap { marker in
                guard marker.kind != .goodTakeStart else { return nil }
                if let pinnedInitialID, marker.id == pinnedInitialID {
                    return TakeMarker(
                        id: marker.id,
                        kind: marker.kind,
                        timestampSeconds: 0,
                        label: marker.label,
                        wordIndex: 0
                    )
                }
                return TakeMarker(
                    id: marker.id,
                    kind: marker.kind,
                    timestampSeconds: max(0, marker.timestampSeconds + shift),
                    label: marker.label,
                    wordIndex: marker.wordIndex
                )
            }
        } else {
            // Rebase forward: drop words and markers that occurred strictly before frame 00:00:00:00,
            // while keeping the session's initial page/hook marker pinned at 00:00:00:00.
            recordedTimings = recordedTimings.compactMap { sample in
                let shiftedEnd = sample.endSeconds + shift
                guard shiftedEnd > 0 else { return nil }
                let shiftedStart = max(0, sample.startSeconds + shift)
                return WordTimingSample(
                    wordIndex: sample.wordIndex,
                    text: sample.text,
                    startSeconds: shiftedStart,
                    endSeconds: max(shiftedStart + 0.08, shiftedEnd),
                    passIndex: sample.passIndex,
                    speaker: sample.speaker,
                    confidence: sample.confidence
                )
            }
            var droppedMarkerIDs: [UUID] = []
            recordedMarkers = recordedMarkers.compactMap { marker in
                guard marker.kind != .goodTakeStart else { return nil }
                if let pinnedInitialID, marker.id == pinnedInitialID {
                    return TakeMarker(
                        id: marker.id,
                        kind: marker.kind,
                        timestampSeconds: 0,
                        label: marker.label,
                        wordIndex: 0
                    )
                }
                let shifted = marker.timestampSeconds + shift
                guard shifted >= 0 else {
                    droppedMarkerIDs.append(marker.id)
                    return nil
                }
                return TakeMarker(
                    id: marker.id,
                    kind: marker.kind,
                    timestampSeconds: shifted,
                    label: marker.label,
                    wordIndex: marker.wordIndex
                )
            }
            for droppedID in droppedMarkerIDs {
                if let offset = inlineChapterOffsetByMarkerID.removeValue(forKey: droppedID) {
                    emittedInlineChapterOffsets.remove(offset)
                }
                if let blockIdx = lockedBlockIndexByMarkerID.removeValue(forKey: droppedID) {
                    emittedLockedBlockIndices.remove(blockIdx)
                }
            }
        }

        startedAt = timestamp
        lastEventAt = max(lastEventAt ?? timestamp, timestamp)
        self.isOBSAnchored = isOBSAnchored
        recordedMarkers.insert(
            TakeMarker(kind: .goodTakeStart, timestampSeconds: 0, label: label, wordIndex: 0),
            at: 0
        )
        emitInitialChapterIfNeeded(overrideTitle: chapterTitle, overrideKind: markerKind)
    }

    /// Switches to another page or hook stage within the same continuous take, preserving startedAt (and any
    /// OBS 00:00:00:00 anchor), prior stages' timings, unique per-stage word indices, and typed marker labels.
    mutating func switchToPage(
        index: Int,
        script: PromptScript,
        chapterTitle: String? = nil,
        markerKind: TakeMarkerKind? = nil,
        at timestamp: TimeInterval
    ) {
        let safePage = max(0, index)
        let spoken = script.words.filter { !$0.isAnnotation }

        self.script = script
        self.spokenWords = spoken
        self.emittedInlineChapterOffsets.removeAll(keepingCapacity: true)
        self.inlineChapterOffsetByMarkerID.removeAll(keepingCapacity: true)
        self.emittedLockedBlockIndices.removeAll(keepingCapacity: true)
        self.lockedBlockIndexByMarkerID.removeAll(keepingCapacity: true)

        let cleanTitle = Self.normalizedChapterTitle(chapterTitle)
        if startedAt == nil {
            // Before any speech/anchor occurs, treat the destination stage as the take's starting stage
            // so pre-speech navigation never persists empty 0-word takes or shadows frame 0 in EDL/FCPXML.
            currentPageIndex = safePage
            baseOffsetByPage = [safePage: 0]
            nextPageWordOffset = spoken.count
            lastSpokenWordCursor = 0
            pendingInitialChapterTitle = cleanTitle
            pendingInitialMarkerKind = markerKind ?? .chapter
            return
        }

        self.pendingInitialChapterTitle = nil
        let elapsed = max(0, timestamp - (startedAt ?? timestamp))

        let markerWordOffset: Int
        if let existingOffset = baseOffsetByPage[safePage] {
            currentPassIndex += 1
            markerWordOffset = existingOffset
        } else {
            let assignedOffset = nextPageWordOffset
            baseOffsetByPage[safePage] = assignedOffset
            nextPageWordOffset += spoken.count
            markerWordOffset = assignedOffset
        }

        if let cleanTitle {
            recordedMarkers.append(
                TakeMarker(
                    kind: markerKind ?? .chapter,
                    timestampSeconds: elapsed,
                    label: cleanTitle,
                    wordIndex: markerWordOffset
                )
            )
        } else {
            recordedMarkers.append(
                TakeMarker(
                    kind: markerKind ?? .pageBreak,
                    timestampSeconds: elapsed,
                    label: "Page \(safePage + 1)",
                    wordIndex: markerWordOffset
                )
            )
        }

        currentPageIndex = safePage
        lastSpokenWordCursor = 0
        lastEventAt = max(lastEventAt ?? timestamp, timestamp)
    }

    /// Compatibility overload for iOS (`PromptSessionController`) and multi-page chapter tests.
    mutating func switchPage(
        to script: PromptScript,
        pageIndex: Int,
        chapterTitle: String?,
        markerKind: TakeMarkerKind? = nil,
        at timestamp: TimeInterval
    ) {
        switchToPage(
            index: pageIndex,
            script: script,
            chapterTitle: chapterTitle,
            markerKind: markerKind,
            at: timestamp
        )
    }

    /// Updates the current page script in place (for Director Mode live edits) without wiping
    /// startedAt or previously recorded timings.
    mutating func updateLiveScript(_ script: PromptScript) {
        let spoken = script.words.filter { !$0.isAnnotation }
        self.script = script
        self.spokenWords = spoken
        lastSpokenWordCursor = min(lastSpokenWordCursor, spoken.count)
        let cursorCharOffset = lastSpokenWordCursor < spoken.count
            ? spoken[lastSpokenWordCursor].characterRange.lowerBound
            : script.characterCount
        reconcileEmittedLockedBlocks(for: script, cursorCharOffset: cursorCharOffset)
        if baseOffsetByPage.count <= 1 {
            nextPageWordOffset = max(nextPageWordOffset, currentPageWordOffset + spoken.count)
        }
    }

    /// Updates the current page script in place after a mid-take inline edit, purging any
    /// stale post-cursor word timings on the active page (preventing ghost deleted words in
    /// caption export), incrementing `currentPassIndex` when rewound, and advancing `lastEventAt`
    /// so time spent paused editing does not stretch the next word's timing backward.
    mutating func updateScript(
        _ script: PromptScript,
        preservingCharacterOffset offset: Int,
        at timestamp: TimeInterval? = nil
    ) {
        let spoken = script.words.filter { !$0.isAnnotation }
        self.script = script
        self.spokenWords = spoken

        let clampedOffset = max(0, min(offset, script.characterCount))
        let newCursor = spokenWordCount(upTo: clampedOffset)
        let pageOffset = currentPageWordOffset
        let nextPageBase = baseOffsetByPage.values.filter { $0 > pageOffset }.min() ?? Int.max
        let purgeLower = pageOffset + newCursor
        recordedTimings.removeAll { sample in
            sample.wordIndex >= purgeLower && sample.wordIndex < nextPageBase
        }
        var purgedMarkerIDs: [UUID] = []
        recordedMarkers.removeAll { marker in
            if marker.kind == .sponsorRead,
               marker.wordIndex >= purgeLower,
               marker.wordIndex < nextPageBase {
                purgedMarkerIDs.append(marker.id)
                return true
            }
            return false
        }
        for markerID in purgedMarkerIDs {
            if let blockIdx = lockedBlockIndexByMarkerID.removeValue(forKey: markerID) {
                emittedLockedBlockIndices.remove(blockIdx)
            }
        }
        reconcileEmittedLockedBlocks(for: script, cursorCharOffset: clampedOffset)

        if newCursor < lastSpokenWordCursor {
            currentPassIndex += 1
        }
        lastSpokenWordCursor = newCursor
        if baseOffsetByPage.count <= 1 {
            nextPageWordOffset = max(nextPageWordOffset, pageOffset + spoken.count)
        }
        if let timestamp, startedAt != nil {
            lastEventAt = max(lastEventAt ?? timestamp, timestamp)
        }
    }

    private mutating func reconcileEmittedLockedBlocks(for script: PromptScript, cursorCharOffset: Int) {
        let validCount = script.lockedBlocks.count
        let staleIndices = emittedLockedBlockIndices.filter { idx in
            guard idx >= 0 && idx < validCount else { return true }
            return script.lockedBlocks[idx].characterRange.lowerBound >= cursorCharOffset
        }
        for idx in staleIndices {
            emittedLockedBlockIndices.remove(idx)
        }
        if !staleIndices.isEmpty {
            let staleSet = Set(staleIndices)
            lockedBlockIndexByMarkerID = lockedBlockIndexByMarkerID.filter { !staleSet.contains($0.value) }
        }
    }

    mutating func recordProgress(
        characterOffset: Int,
        at timestamp: TimeInterval,
        isRetake: Bool = false
    ) {
        let clampedOffset = max(0, characterOffset)
        let newCursor = spokenWordCount(upTo: clampedOffset)

        if startedAt == nil {
            guard newCursor > 0 else { return }
            startedAt = timestamp
            lastEventAt = timestamp
            recordedMarkers.removeAll { $0.kind == .goodTakeStart }
            recordedMarkers.insert(
                TakeMarker(kind: .goodTakeStart, timestampSeconds: 0, label: "Take Start", wordIndex: 0),
                at: 0
            )
            emitInitialChapterIfNeeded()
        }

        let startOrigin = startedAt ?? timestamp
        let elapsed = max(0, timestamp - startOrigin)
        let prevElapsed = max(0, (lastEventAt ?? timestamp) - startOrigin)
        let pageOffset = currentPageWordOffset

        // Emit inline `# Heading` chapter markers the first time spoken reading crosses each heading
        if newCursor > 0 && !script.chapterHeadings.isEmpty {
            for heading in script.chapterHeadings {
                if clampedOffset >= heading.characterRange.lowerBound
                    && emittedInlineChapterOffsets.insert(heading.characterRange.lowerBound).inserted {
                    let marker = TakeMarker(
                        kind: .chapter,
                        timestampSeconds: elapsed,
                        label: heading.title,
                        wordIndex: pageOffset + newCursor
                    )
                    inlineChapterOffsetByMarkerID[marker.id] = heading.characterRange.lowerBound
                    recordedMarkers.append(marker)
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
                    wordIndex: pageOffset + newCursor
                )
            )
            lastSpokenWordCursor = newCursor
            lastEventAt = max(lastEventAt ?? timestamp, timestamp)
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
            let localIdx = lastSpokenWordCursor + offsetIndex
            guard localIdx < spokenWords.count else { break }
            let word = spokenWords[localIdx]
            let wStart = burstStart + Double(offsetIndex) * stepDuration
            let wEnd = max(wStart + 0.08, wStart + stepDuration)
            recordedTimings.append(
                WordTimingSample(
                    wordIndex: pageOffset + localIdx,
                    text: word.text,
                    startSeconds: wStart,
                    endSeconds: wEnd,
                    passIndex: currentPassIndex
                )
            )
            if emitLockedBlockMarkers,
               let lockedBlockIndex = word.lockedBlockIndex,
               emittedLockedBlockIndices.insert(lockedBlockIndex).inserted {
                let marker = TakeMarker(
                    kind: .sponsorRead,
                    timestampSeconds: wStart,
                    label: TakeMarkerKind.sponsorRead.displayLabel,
                    wordIndex: pageOffset + localIdx
                )
                lockedBlockIndexByMarkerID[marker.id] = lockedBlockIndex
                recordedMarkers.append(marker)
            }
        }

        lastSpokenWordCursor = newCursor
        lastEventAt = max(lastEventAt ?? timestamp, timestamp)
    }

    mutating func recordPageBreak(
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
                wordIndex: currentPageWordOffset + lastSpokenWordCursor
            )
        )
    }

    mutating func addManualMarker(label: String = "Studio Marker", at timestamp: TimeInterval) {
        if startedAt == nil {
            markStart(at: timestamp)
        }
        let elapsed = startedAt.map { max(0, timestamp - $0) } ?? 0
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        recordedMarkers.append(
            TakeMarker(
                kind: .manual,
                timestampSeconds: elapsed,
                label: cleanLabel.isEmpty ? "Studio Marker" : cleanLabel,
                wordIndex: currentPageWordOffset + lastSpokenWordCursor
            )
        )
    }

    func makeRecord(
        at timestamp: TimeInterval,
        scriptTitle: String,
        targetWPM: Int,
        scriptID: UUID? = nil,
        obsOutputFilename: String? = nil,
        createdAt: Date = Date(),
        localeIdentifier: String? = nil
    ) -> TakeTranscriptRecord {
        let elapsed = startedAt.map { max(0, timestamp - $0) } ?? 0
        let maxEnd = recordedTimings.reduce(0.0) { max($0, $1.endSeconds) }
        let maxMarker = recordedMarkers.reduce(0.0) { max($0, $1.timestampSeconds) }
        let duration = max(elapsed, max(maxEnd, maxMarker))
        return TakeTranscriptRecord(
            id: sessionID,
            scriptTitle: scriptTitle.isEmpty ? "Untitled Take" : scriptTitle,
            createdAt: createdAt,
            durationSeconds: duration,
            targetWPM: ScriptMetrics.clampedWPM(targetWPM),
            wordTimings: recordedTimings,
            markers: recordedMarkers,
            scriptID: scriptID,
            obsAnchored: isOBSAnchored ? true : nil,
            obsOutputFilename: obsOutputFilename,
            localeIdentifier: localeIdentifier
        )
    }

    private func spokenWordCount(upTo characterOffset: Int) -> Int {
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
