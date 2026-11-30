//
//  PacingCoachEngine.swift
//  Dante for Creators
//
//  Real-time speaking pace & take analytics engine shared across macOS and iOS.
//  Tracks rolling WPM (15s sliding window), target schedule delta (+/- seconds),
//  pause hotspots, and post-take summary metrics while ignoring backward retakes.
//

import Foundation

nonisolated enum PaceStatus: String, Equatable, Sendable {
    case slow
    case onPace
    case fast

    var label: String {
        switch self {
        case .slow: return "Slow"
        case .onPace: return "On pace"
        case .fast: return "Fast"
        }
    }
}

nonisolated struct PaceSnapshot: Equatable, Sendable {
    let rollingWPM: Int
    let averageWPM: Int
    let targetWPM: Int
    let spokenWordsCompleted: Int
    let totalSpokenWords: Int
    let elapsedSeconds: TimeInterval
    /// Negative means ahead of target schedule (speaking faster); positive means behind.
    let deltaSeconds: Int
    let projectedTotalSeconds: Int
    let status: PaceStatus

    var wpmLabel: String {
        rollingWPM > 0 ? "\(rollingWPM) WPM" : "-- WPM"
    }

    var deltaLabel: String {
        if rollingWPM == 0 {
            return "Ready"
        }
        if abs(deltaSeconds) <= 1 {
            return "On pace"
        }
        return deltaSeconds < 0 ? "\(deltaSeconds)s" : "+\(deltaSeconds)s"
    }

    var compactReadout: String {
        guard rollingWPM > 0 else { return "Target \(targetWPM) WPM" }
        return "\(rollingWPM) WPM · \(deltaLabel)"
    }
}

nonisolated struct TakeSummary: Equatable, Codable, Sendable {
    let durationSeconds: TimeInterval
    let averageWPM: Int
    let targetWPM: Int
    let spokenWordsCompleted: Int
    let totalSpokenWords: Int
    let completionRatio: Double
    let retakeCount: Int
    let longestPauseSeconds: TimeInterval

    init(
        durationSeconds: TimeInterval,
        averageWPM: Int,
        targetWPM: Int,
        spokenWordsCompleted: Int,
        totalSpokenWords: Int,
        completionRatio: Double,
        retakeCount: Int,
        longestPauseSeconds: TimeInterval
    ) {
        self.durationSeconds = Self.sanitizedNonNegative(durationSeconds)
        self.averageWPM = max(0, averageWPM)
        self.targetWPM = ScriptMetrics.clampedWPM(targetWPM)
        self.spokenWordsCompleted = max(0, spokenWordsCompleted)
        self.totalSpokenWords = max(0, totalSpokenWords)
        self.completionRatio = min(1.0, Self.sanitizedNonNegative(completionRatio))
        self.retakeCount = max(0, retakeCount)
        self.longestPauseSeconds = Self.sanitizedNonNegative(longestPauseSeconds)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let duration = try container.decodeIfPresent(TimeInterval.self, forKey: .durationSeconds) ?? 0
        let avgWPM = try container.decodeIfPresent(Int.self, forKey: .averageWPM) ?? 0
        let target = try container.decodeIfPresent(Int.self, forKey: .targetWPM) ?? ScriptMetrics.defaultWPM
        let completed = try container.decodeIfPresent(Int.self, forKey: .spokenWordsCompleted) ?? 0
        let total = try container.decodeIfPresent(Int.self, forKey: .totalSpokenWords) ?? 0
        let ratio = try container.decodeIfPresent(Double.self, forKey: .completionRatio) ?? 0
        let retakes = try container.decodeIfPresent(Int.self, forKey: .retakeCount) ?? 0
        let pause = try container.decodeIfPresent(TimeInterval.self, forKey: .longestPauseSeconds) ?? 0
        self.init(
            durationSeconds: duration,
            averageWPM: avgWPM,
            targetWPM: target,
            spokenWordsCompleted: completed,
            totalSpokenWords: total,
            completionRatio: ratio,
            retakeCount: retakes,
            longestPauseSeconds: pause
        )
    }

    private static func sanitizedNonNegative(_ value: Double) -> Double {
        value.isFinite ? max(0, value) : 0
    }

    var formattedDuration: String {
        ScriptMetrics.formattedDuration(seconds: Int(durationSeconds.rounded()))
    }

    var formattedSummaryText: String {
        let pct = Int((completionRatio * 100).rounded())
        let pauseStr = longestPauseSeconds >= 1.5
            ? String(format: " · Longest pause %.1fs", longestPauseSeconds)
            : ""
        let retakeStr = retakeCount == 1 ? "1 retake" : "\(retakeCount) retakes"
        return "Take Summary: \(formattedDuration) · \(averageWPM) WPM (target \(targetWPM)) · \(spokenWordsCompleted)/\(totalSpokenWords) words (\(pct)%) · \(retakeStr)\(pauseStr)"
    }
}

nonisolated struct PacingCoachEngine: Sendable {
    private struct WordStep: Sendable {
        let timestamp: TimeInterval
        let wordsAdded: Int
        let activeInterval: TimeInterval
    }

    private var spokenWordEndOffsets: [Int]
    private(set) var targetWPM: Int
    private let windowSeconds: TimeInterval
    private let maxActiveGapSeconds: TimeInterval

    private var currentPageIndex: Int
    private var visitedPages: Set<Int>
    private var wordCountByPage: [Int: Int]
    private var maxReachedByPage: [Int: Int]

    private var startedAt: TimeInterval?
    private var hasSpokenFirstWord: Bool = false
    private var lastEventAt: TimeInterval?
    private var lastCharacterOffset: Int = 0
    private var totalForwardWordsSpoken: Int = 0
    private var totalActiveSpeakingSeconds: TimeInterval = 0
    private var longestPauseSeconds: TimeInterval = 0
    private(set) var retakeCount: Int = 0
    private var recentSteps: [WordStep] = []

    init(
        script: PromptScript,
        targetWPM: Int = ScriptMetrics.defaultWPM,
        initialPageIndex: Int = 0,
        windowSeconds: TimeInterval = 15.0,
        maxActiveGapSeconds: TimeInterval = 4.0
    ) {
        let offsets = script.words
            .filter { !$0.isAnnotation }
            .map { $0.characterRange.upperBound }
        let safePage = max(0, initialPageIndex)
        self.spokenWordEndOffsets = offsets
        self.targetWPM = ScriptMetrics.clampedWPM(targetWPM)
        self.windowSeconds = max(5.0, windowSeconds)
        self.maxActiveGapSeconds = max(1.5, maxActiveGapSeconds)
        self.currentPageIndex = safePage
        self.visitedPages = [safePage]
        self.wordCountByPage = [safePage: offsets.count]
        self.maxReachedByPage = [safePage: 0]
    }

    var totalSpokenWords: Int {
        wordCountByPage.values.reduce(0, +)
    }

    mutating func reset(
        script: PromptScript? = nil,
        targetWPM: Int? = nil,
        initialPageIndex: Int? = nil
    ) {
        let nextTarget = ScriptMetrics.clampedWPM(targetWPM ?? self.targetWPM)
        let nextPage = max(0, initialPageIndex ?? currentPageIndex)
        if let script {
            self = PacingCoachEngine(
                script: script,
                targetWPM: nextTarget,
                initialPageIndex: nextPage,
                windowSeconds: windowSeconds,
                maxActiveGapSeconds: maxActiveGapSeconds
            )
        } else {
            self.targetWPM = nextTarget
            currentPageIndex = nextPage
            visitedPages = [nextPage]
            wordCountByPage = [nextPage: spokenWordEndOffsets.count]
            maxReachedByPage = [nextPage: 0]
            startedAt = nil
            hasSpokenFirstWord = false
            lastEventAt = nil
            lastCharacterOffset = 0
            totalForwardWordsSpoken = 0
            totalActiveSpeakingSeconds = 0
            longestPauseSeconds = 0
            retakeCount = 0
            recentSteps.removeAll(keepingCapacity: true)
        }
    }

    /// Anchors pacing start time (for example, to a confirmed OBS recording start event)
    /// without poisoning first-word WPM seeding or pre-speech pause metrics.
    mutating func anchorStart(at timestamp: TimeInterval) {
        startedAt = timestamp
        lastEventAt = max(lastEventAt ?? timestamp, timestamp)
        recentSteps.removeAll { $0.timestamp < timestamp }
        if !hasSpokenFirstWord {
            longestPauseSeconds = 0
        }
    }

    /// Transitions to another script page within the same continuous take, preserving elapsed
    /// time, active speaking history, and cumulative spoken-word counts across pages.
    mutating func switchToPage(index: Int, script: PromptScript, at timestamp: TimeInterval) {
        let safePage = max(0, index)
        let offsets = script.words
            .filter { !$0.isAnnotation }
            .map { $0.characterRange.upperBound }

        visitedPages.insert(safePage)

        currentPageIndex = safePage
        spokenWordEndOffsets = offsets
        wordCountByPage[safePage] = offsets.count
        if maxReachedByPage[safePage] == nil {
            maxReachedByPage[safePage] = 0
        }
        lastCharacterOffset = 0
        if startedAt != nil {
            lastEventAt = max(lastEventAt ?? timestamp, timestamp)
        }
        pruneWindow(at: timestamp)
    }

    /// Updates the active page's script in place (for example, Director Mode live edits)
    /// while preserving timing history and clamping cursors safely.
    mutating func updateLiveScript(_ script: PromptScript) {
        let offsets = script.words
            .filter { !$0.isAnnotation }
            .map { $0.characterRange.upperBound }
        spokenWordEndOffsets = offsets
        wordCountByPage[currentPageIndex] = offsets.count
        lastCharacterOffset = min(lastCharacterOffset, script.characterCount)
        let currentMax = maxReachedByPage[currentPageIndex] ?? 0
        maxReachedByPage[currentPageIndex] = min(currentMax, offsets.count)
    }

    /// Updates the active page's script in place after a mid-take inline edit, preserving
    /// timing history, updating `lastCharacterOffset` to the preserved offset (avoiding false
    /// retakes), clamping `maxReachedByPage`, and optionally advancing `lastEventAt` so pause
    /// time spent editing does not inflate `longestPauseSeconds`.
    mutating func updateScript(
        _ script: PromptScript,
        preservingCharacterOffset offset: Int,
        at timestamp: TimeInterval? = nil
    ) {
        let offsets = script.words
            .filter { !$0.isAnnotation }
            .map { $0.characterRange.upperBound }
        spokenWordEndOffsets = offsets
        wordCountByPage[currentPageIndex] = offsets.count
        let clamped = max(0, min(offset, script.characterCount))
        lastCharacterOffset = clamped
        let completedAtOffset = spokenWordsCompleted(at: clamped)
        let currentMax = maxReachedByPage[currentPageIndex] ?? 0
        maxReachedByPage[currentPageIndex] = min(offsets.count, max(currentMax, completedAtOffset))
        if let timestamp, startedAt != nil {
            lastEventAt = max(lastEventAt ?? timestamp, timestamp)
        }
    }

    @discardableResult
    mutating func recordProgress(
        characterOffset: Int,
        at timestamp: TimeInterval,
        isRetake: Bool = false
    ) -> PaceSnapshot {
        let clampedOffset = max(0, characterOffset)
        let currentWordCount = spokenWordsCompleted(at: clampedOffset)

        if !hasSpokenFirstWord {
            if currentWordCount > 0 {
                if startedAt == nil {
                    startedAt = timestamp
                }
                hasSpokenFirstWord = true
                lastEventAt = max(startedAt ?? timestamp, timestamp)
                lastCharacterOffset = clampedOffset
                maxReachedByPage[currentPageIndex] = max(maxReachedByPage[currentPageIndex] ?? 0, currentWordCount)
                totalForwardWordsSpoken = currentWordCount
                // Seed initial interval assuming target pace for the first batch so rolling WPM starts smoothly.
                let seedInterval = max(0.5, Double(currentWordCount) / (Double(targetWPM) / 60.0))
                totalActiveSpeakingSeconds = seedInterval
                recentSteps.append(WordStep(timestamp: timestamp, wordsAdded: currentWordCount, activeInterval: seedInterval))
            }
            return snapshot(at: timestamp)
        }

        let previousWords = spokenWordsCompleted(at: lastCharacterOffset)
        let rawDeltaTime = max(0, timestamp - (lastEventAt ?? timestamp))

        if isRetake || clampedOffset < lastCharacterOffset {
            retakeCount += 1
            lastCharacterOffset = clampedOffset
            lastEventAt = max(lastEventAt ?? timestamp, timestamp)
            pruneWindow(at: timestamp)
            return snapshot(at: timestamp)
        }

        if rawDeltaTime > longestPauseSeconds {
            longestPauseSeconds = rawDeltaTime
        }

        let wordsDelta = currentWordCount - previousWords
        if wordsDelta > 0 {
            let activeDt = rawDeltaTime > maxActiveGapSeconds
                ? min(maxActiveGapSeconds, Double(wordsDelta) / (Double(targetWPM) / 60.0))
                : max(0.05, rawDeltaTime)
            totalForwardWordsSpoken += wordsDelta
            totalActiveSpeakingSeconds += activeDt
            maxReachedByPage[currentPageIndex] = max(maxReachedByPage[currentPageIndex] ?? 0, currentWordCount)
            recentSteps.append(WordStep(timestamp: timestamp, wordsAdded: wordsDelta, activeInterval: activeDt))
            lastCharacterOffset = clampedOffset
            lastEventAt = max(lastEventAt ?? timestamp, timestamp)
        } else if clampedOffset > lastCharacterOffset {
            lastCharacterOffset = clampedOffset
        }

        pruneWindow(at: timestamp)
        return snapshot(at: timestamp)
    }

    mutating func recordRetake(at timestamp: TimeInterval) {
        retakeCount += 1
        lastEventAt = max(lastEventAt ?? timestamp, timestamp)
        pruneWindow(at: timestamp)
    }

    func snapshot(at timestamp: TimeInterval) -> PaceSnapshot {
        let elapsed = startedAt.map { max(0, timestamp - $0) } ?? 0
        let currentPageCompleted = spokenWordsCompleted(at: lastCharacterOffset)
        let otherPagesCompleted = maxReachedByPage.reduce(0) { sum, pair in
            pair.key == currentPageIndex ? sum : sum + pair.value
        }
        let completed = otherPagesCompleted + currentPageCompleted

        let windowCutoff = timestamp - windowSeconds
        var windowWords = 0
        var windowSecondsActive: TimeInterval = 0
        for step in recentSteps where step.timestamp >= windowCutoff {
            windowWords += step.wordsAdded
            windowSecondsActive += step.activeInterval
        }

        let averageWPM: Int
        if totalForwardWordsSpoken > 0, totalActiveSpeakingSeconds > 0.25 {
            averageWPM = Self.clampedDisplayWPM(Double(totalForwardWordsSpoken) / (totalActiveSpeakingSeconds / 60.0))
        } else {
            averageWPM = 0
        }

        let rollingWPM: Int
        if windowWords > 0, windowSecondsActive > 0.25 {
            rollingWPM = Self.clampedDisplayWPM(Double(windowWords) / (windowSecondsActive / 60.0))
        } else {
            rollingWPM = averageWPM
        }

        let expectedElapsedForCompleted = Double(completed) / (Double(targetWPM) / 60.0)
        // Positive delta = behind target schedule (took longer than target); negative = ahead of schedule.
        let deltaSeconds = completed > 0 ? Int((elapsed - expectedElapsedForCompleted).rounded()) : 0

        let effectivePace = rollingWPM > 0 ? Double(rollingWPM) : Double(targetWPM)
        let total = totalSpokenWords
        let remainingWords = max(0, total - completed)
        let projectedRemaining = Double(remainingWords) / (effectivePace / 60.0)
        let projectedTotal = Int((elapsed + projectedRemaining).rounded())

        let status: PaceStatus
        if rollingWPM == 0 {
            status = .onPace
        } else {
            let ratio = Double(rollingWPM) / Double(targetWPM)
            if ratio < 0.88 {
                status = .slow
            } else if ratio > 1.12 {
                status = .fast
            } else {
                status = .onPace
            }
        }

        return PaceSnapshot(
            rollingWPM: rollingWPM,
            averageWPM: averageWPM,
            targetWPM: targetWPM,
            spokenWordsCompleted: completed,
            totalSpokenWords: total,
            elapsedSeconds: elapsed,
            deltaSeconds: deltaSeconds,
            projectedTotalSeconds: projectedTotal,
            status: status
        )
    }

    func makeSummary(at timestamp: TimeInterval) -> TakeSummary {
        let snap = snapshot(at: timestamp)
        let total = totalSpokenWords
        let completed = min(total, maxReachedByPage.values.reduce(0, +))
        let ratio = total > 0
            ? min(1.0, Double(completed) / Double(total))
            : 0
        return TakeSummary(
            durationSeconds: snap.elapsedSeconds,
            averageWPM: snap.averageWPM,
            targetWPM: targetWPM,
            spokenWordsCompleted: completed,
            totalSpokenWords: total,
            completionRatio: ratio,
            retakeCount: retakeCount,
            longestPauseSeconds: longestPauseSeconds
        )
    }

    private func spokenWordsCompleted(at characterOffset: Int) -> Int {
        guard !spokenWordEndOffsets.isEmpty, characterOffset > 0 else { return 0 }
        // Binary search for number of spoken words whose upperBound <= characterOffset
        var low = 0
        var high = spokenWordEndOffsets.count
        while low < high {
            let mid = (low + high) / 2
            if spokenWordEndOffsets[mid] <= characterOffset {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private mutating func pruneWindow(at timestamp: TimeInterval) {
        let cutoff = timestamp - windowSeconds
        if let firstKeep = recentSteps.firstIndex(where: { $0.timestamp >= cutoff }) {
            if firstKeep > 0 {
                recentSteps.removeFirst(firstKeep)
            }
        } else {
            recentSteps.removeAll(keepingCapacity: true)
        }
    }

    private static func clampedDisplayWPM(_ raw: Double) -> Int {
        guard raw.isFinite, raw > 0 else { return 0 }
        return min(360, max(40, Int(raw.rounded())))
    }
}
