//
//  RambleScriptEngine.swift
//  Dante for Creators
//
//  Deterministic, 100% offline "Ramble -> Teleprompter Script" engine:
//  - Lossless grapheme-cluster tokenizer & single-pass 1:1 diff span tracker
//  - Locale-gated, quote-protected filler & Whisper artifact stripping
//  - Anti-anaphora false-start & explicit multi-word repair collapsing
//  - Knuth-Plass optimal dynamic-programming teleprompter line wrapping (Latin + CJK)
//  - Suggested [hook] / [pause] stage cues & breathable paragraph dividers
//  - O(1)-slider runtime estimator with CJK CPM normalization & [pause] cue accounting
//  - Pinned-baseline undoable draft history & session state machine
//

import Foundation
import NaturalLanguage

// MARK: - Target Format & Options

nonisolated struct RambleTargetFormat: Equatable, Hashable, Sendable {
    static let minDurationSeconds = 15
    static let maxDurationSeconds = 600
    static let durationStepSeconds = 15

    var presetID: CreatorPresetID
    var targetWPM: Int
    var targetDurationSeconds: Int

    init(
        presetID: CreatorPresetID = .shortsReels,
        targetWPM: Int? = nil,
        targetDurationSeconds: Int? = nil,
        baselineWPM: Int? = nil
    ) {
        let preset = CreatorPreset.preset(for: presetID)
        self.presetID = presetID
        let defaultWPM = preset.targetWPM(forBaseline: baselineWPM)
        self.targetWPM = ScriptMetrics.clampedWPM(targetWPM ?? defaultWPM)
        let defaultDuration = preset.targetDurationSeconds ?? Self.defaultDurationSeconds(for: presetID)
        self.targetDurationSeconds = Self.clampedDuration(targetDurationSeconds ?? defaultDuration)
    }

    var preset: CreatorPreset {
        CreatorPreset.preset(for: presetID)
    }

    var targetWordBudget: Int {
        max(1, Int((Double(targetDurationSeconds) / 60.0 * Double(targetWPM)).rounded()))
    }

    var formattedTargetDuration: String {
        Self.formattedTargetLabel(seconds: targetDurationSeconds)
    }

    var pickerLabel: String {
        "\(formattedTargetDuration) \(preset.shortName) · \(targetWPM) WPM"
    }

    static func defaultDurationSeconds(for presetID: CreatorPresetID) -> Int {
        switch presetID {
        case .shortsReels: return 60
        case .youtubeStudio: return 300
        case .podcastInterview: return 180
        case .keynoteLive: return 300
        }
    }

    static func clampedDuration(_ seconds: Int) -> Int {
        min(max(seconds, minDurationSeconds), maxDurationSeconds)
    }

    static func formattedTargetLabel(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped < 90 {
            return "\(clamped)s"
        }
        if clamped.isMultiple(of: 60) {
            return "\(clamped / 60)m"
        }
        return ScriptMetrics.formattedDuration(seconds: clamped)
    }
}

nonisolated struct RambleCleanupOptions: Equatable, Sendable {
    var stripFillerWords: Bool
    var collapseFalseStarts: Bool
    var breakIntoTeleprompterLines: Bool
    var insertStageCues: Bool
    var targetWordsPerLineRange: ClosedRange<Int>
    var localeIdentifier: String

    init(
        stripFillerWords: Bool = true,
        collapseFalseStarts: Bool = true,
        breakIntoTeleprompterLines: Bool = true,
        insertStageCues: Bool = true,
        targetWordsPerLineRange: ClosedRange<Int> = 10...16,
        localeIdentifier: String = "en-US"
    ) {
        self.stripFillerWords = stripFillerWords
        self.collapseFalseStarts = collapseFalseStarts
        self.breakIntoTeleprompterLines = breakIntoTeleprompterLines
        self.insertStageCues = insertStageCues
        let low = max(6, min(targetWordsPerLineRange.lowerBound, 16))
        let high = max(low + 2, min(targetWordsPerLineRange.upperBound, 20))
        self.targetWordsPerLineRange = low...high
        self.localeIdentifier = localeIdentifier
    }

    var isEnglishLocale: Bool {
        let lower = localeIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty || lower.hasPrefix("en")
    }
}

// MARK: - Tokenization & Diff Models

nonisolated enum RamblePunctKind: Equatable, Sendable {
    case terminal
    case comma
    case colonSemi
    case dash
    case openQuote
    case closeQuote
    case openParen
    case closeParen
    case strayBracket
    case other
}

nonisolated enum RambleTokenKind: Equatable, Sendable {
    case word(
        normalized: String,
        isAllCaps: Bool,
        isAbbreviation: Bool,
        isCJK: Bool,
        isNumeric: Bool,
        isTruncatedPrefix: Bool
    )
    case cue(isWhisperArtifact: Bool)
    case punctuation(RamblePunctKind)
    case symbol
    case whitespace(hasNewline: Bool, isParagraphBreak: Bool)

    var isSpokenWord: Bool {
        if case .word = self { return true }
        return false
    }

    var isWhitespace: Bool {
        if case .whitespace = self { return true }
        return false
    }

    var isValidCue: Bool {
        if case .cue(let isArtifact) = self { return !isArtifact }
        return false
    }
}

nonisolated struct RambleToken: Equatable, Sendable {
    let range: Range<String.Index>
    let raw: String
    var kind: RambleTokenKind
    var status: RambleTokenStatus = .kept
    var replacement: String?
    var insideQuotes: Bool = false
}

nonisolated enum RambleTokenStatus: Equatable, Sendable {
    case kept
    case removedFiller
    case removedFalseStart
    case normalized
}

nonisolated struct RambleRawSegment: Identifiable, Equatable, Sendable {
    let id: Int
    let text: String
    let status: RambleTokenStatus
    let replacement: String?
}

nonisolated struct RambleEditSummary: Equatable, Sendable {
    let fillersRemovedCount: Int
    let falseStartsCollapsedCount: Int
    let cuesInsertedCount: Int
    let lineCount: Int
    let rawWordCount: Int
    let cleanedWordCount: Int

    var totalRemovals: Int {
        fillersRemovedCount + falseStartsCollapsedCount
    }
}

// MARK: - Runtime Estimator (O(1) Slider Evaluation)

nonisolated enum RambleFitStatus: Equatable, Sendable {
    case empty
    case underTarget
    case fits
    case slightlyOver
    case overBudget
}

nonisolated struct RambleTextTimingProfile: Equatable, Sendable {
    let spokenWordCount: Int
    let effectiveSpokenUnits: Double
    let pauseSeconds: Double
    let pauseCueCount: Int
    let hasUnbalancedBrackets: Bool

    static let empty = RambleTextTimingProfile(
        spokenWordCount: 0,
        effectiveSpokenUnits: 0,
        pauseSeconds: 0,
        pauseCueCount: 0,
        hasUnbalancedBrackets: false
    )
}

nonisolated struct RambleRuntimeEstimate: Equatable, Sendable {
    let spokenWordCount: Int
    let spokenSeconds: Int
    let pauseSeconds: Double
    let pauseCueCount: Int
    let estimatedSeconds: Int
    let targetSeconds: Int
    let targetWPM: Int
    let targetWordBudget: Int
    let deltaSeconds: Int
    let wordsToTrim: Int
    let fitStatus: RambleFitStatus
    let hasUnbalancedBrackets: Bool

    var formattedEstimatedDuration: String {
        ScriptMetrics.formattedDuration(seconds: estimatedSeconds)
    }

    var formattedTargetDuration: String {
        RambleTargetFormat.formattedTargetLabel(seconds: targetSeconds)
    }

    var badgeText: String {
        switch fitStatus {
        case .empty:
            return "Target \(formattedTargetDuration)"
        case .fits:
            return "Fits \(formattedTargetDuration)"
        case .underTarget:
            return "-\(abs(deltaSeconds))s under \(formattedTargetDuration)"
        case .slightlyOver, .overBudget:
            return "+\(deltaSeconds)s over \(formattedTargetDuration) · trim ~\(wordsToTrim)w"
        }
    }

    var accessibilitySummary: String {
        let targetSpoken = Self.spokenDuration(seconds: targetSeconds)
        switch fitStatus {
        case .empty:
            return "No spoken words yet. Target duration is \(targetSpoken) at \(targetWPM) words per minute."
        case .fits:
            let estSpoken = Self.spokenDuration(seconds: estimatedSeconds)
            return "Runtime estimate: \(estSpoken), fits \(targetSpoken) target at \(targetWPM) words per minute."
        case .underTarget:
            return "Runtime estimate: \(abs(deltaSeconds)) seconds under \(targetSpoken) target."
        case .slightlyOver, .overBudget:
            return "Runtime estimate: \(deltaSeconds) seconds over \(targetSpoken) target. Trim about \(wordsToTrim) words."
        }
    }

    var detailSubtitle: String {
        let wordUnit = spokenWordCount == 1 ? "word" : "words"
        if spokenWordCount == 0 {
            return "0 words · \(targetWPM) WPM"
        }
        let roundedPause = Int(pauseSeconds.rounded())
        if pauseCueCount > 0 && roundedPause > 0 {
            return "\(spokenWordCount) \(wordUnit) · ~\(formattedEstimatedDuration) @ \(targetWPM) WPM (+\(roundedPause)s pauses)"
        }
        return "\(spokenWordCount) \(wordUnit) · ~\(formattedEstimatedDuration) @ \(targetWPM) WPM"
    }

    static func profile(for text: String) -> RambleTextTimingProfile {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        let prompt = PromptScript(text)
        var nonCJKCount = 0
        var cjkCount = 0
        for word in prompt.words where !word.isAnnotation {
            if word.text.unicodeScalars.count == 1,
               let scalar = word.text.unicodeScalars.first,
               scalar.isPromptCJK {
                cjkCount += 1
            } else {
                nonCJKCount += 1
            }
        }

        let spokenWordCount = nonCJKCount + cjkCount
        let effectiveUnits = Double(nonCJKCount) + Double(cjkCount) / 2.2

        let (pauseSeconds, pauseCount, unbalanced) = scanPauseCuesAndBrackets(in: text)
        return RambleTextTimingProfile(
            spokenWordCount: spokenWordCount,
            effectiveSpokenUnits: effectiveUnits,
            pauseSeconds: pauseSeconds,
            pauseCueCount: pauseCount,
            hasUnbalancedBrackets: unbalanced
        )
    }

    static func evaluate(
        profile: RambleTextTimingProfile,
        targetSeconds: Int,
        targetWPM: Int
    ) -> RambleRuntimeEstimate {
        let safeWPM = ScriptMetrics.clampedWPM(targetWPM)
        let safeTarget = RambleTargetFormat.clampedDuration(targetSeconds)
        let targetWordBudget = max(1, Int((Double(safeTarget) / 60.0 * Double(safeWPM)).rounded()))

        guard profile.spokenWordCount > 0 else {
            return RambleRuntimeEstimate(
                spokenWordCount: 0,
                spokenSeconds: 0,
                pauseSeconds: 0,
                pauseCueCount: 0,
                estimatedSeconds: 0,
                targetSeconds: safeTarget,
                targetWPM: safeWPM,
                targetWordBudget: targetWordBudget,
                deltaSeconds: -safeTarget,
                wordsToTrim: 0,
                fitStatus: .empty,
                hasUnbalancedBrackets: profile.hasUnbalancedBrackets
            )
        }

        let rawSpokenSeconds = profile.effectiveSpokenUnits / Double(safeWPM) * 60.0
        let spokenSeconds = max(1, Int(rawSpokenSeconds.rounded()))
        let estimatedSeconds = max(1, Int((rawSpokenSeconds + profile.pauseSeconds).rounded()))
        let deltaSeconds = estimatedSeconds - safeTarget
        let overTolerance = max(3, Int((Double(safeTarget) * 0.08).rounded()))
        let underFloor = Int((Double(safeTarget) * 0.75).rounded())

        let fitStatus: RambleFitStatus
        if deltaSeconds <= 0 {
            fitStatus = estimatedSeconds >= underFloor ? .fits : .underTarget
        } else if deltaSeconds <= overTolerance {
            fitStatus = .slightlyOver
        } else {
            fitStatus = .overBudget
        }

        let wordsToTrim: Int
        if deltaSeconds > 0 {
            wordsToTrim = max(1, Int((Double(deltaSeconds) / 60.0 * Double(safeWPM)).rounded(.up)))
        } else {
            wordsToTrim = 0
        }

        return RambleRuntimeEstimate(
            spokenWordCount: profile.spokenWordCount,
            spokenSeconds: spokenSeconds,
            pauseSeconds: profile.pauseSeconds,
            pauseCueCount: profile.pauseCueCount,
            estimatedSeconds: estimatedSeconds,
            targetSeconds: safeTarget,
            targetWPM: safeWPM,
            targetWordBudget: targetWordBudget,
            deltaSeconds: deltaSeconds,
            wordsToTrim: wordsToTrim,
            fitStatus: fitStatus,
            hasUnbalancedBrackets: profile.hasUnbalancedBrackets
        )
    }

    static func measure(text: String, format: RambleTargetFormat) -> RambleRuntimeEstimate {
        evaluate(
            profile: profile(for: text),
            targetSeconds: format.targetDurationSeconds,
            targetWPM: format.targetWPM
        )
    }

    private static func scanPauseCuesAndBrackets(in text: String) -> (Double, Int, Bool) {
        var totalPause: Double = 0
        var pauseCount = 0
        var depth = 0
        var unbalanced = false
        var cueStart: String.Index?

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "[" {
                if depth > 0 {
                    unbalanced = true
                }
                depth += 1
                if depth == 1 {
                    cueStart = text.index(after: idx)
                }
            } else if ch == "]" {
                if depth == 0 {
                    unbalanced = true
                } else {
                    if depth == 1, let start = cueStart {
                        let body = String(text[start..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if body.contains("\n") {
                            unbalanced = true
                        } else if let seconds = parsePauseDuration(body) {
                            totalPause += seconds
                            pauseCount += 1
                        }
                    }
                    depth -= 1
                    if depth == 0 { cueStart = nil }
                }
            }
            idx = text.index(after: idx)
        }
        if depth != 0 {
            unbalanced = true
        }
        return (totalPause, pauseCount, unbalanced)
    }

    private static func parsePauseDuration(_ rawBody: String) -> Double? {
        let lower = rawBody.lowercased()
        if lower == "pause" {
            return 1.0
        }
        if lower == "beat" {
            return 0.5
        }
        if lower.hasPrefix("pause ") {
            let suffix = lower.dropFirst("pause ".count).trimmingCharacters(in: .whitespaces)
            var numeric = ""
            for ch in suffix {
                if ch.isNumber || ch == "." {
                    numeric.append(ch)
                } else {
                    break
                }
            }
            if let value = Double(numeric), value.isFinite, value > 0 {
                let unit = suffix.dropFirst(numeric.count).trimmingCharacters(in: .whitespaces)
                if unit.isEmpty || unit == "s" || unit == "sec" || unit == "secs" || unit == "second" || unit == "seconds" {
                    return min(max(value, 0.25), 10.0)
                }
            }
        }
        return nil
    }

    private static func spokenDuration(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let mins = clamped / 60
        let secs = clamped % 60
        if mins == 0 {
            return "\(secs) \(secs == 1 ? "second" : "seconds")"
        }
        if secs == 0 {
            return "\(mins) \(mins == 1 ? "minute" : "minutes")"
        }
        return "\(mins) \(mins == 1 ? "minute" : "minutes") \(secs) \(secs == 1 ? "second" : "seconds")"
    }
}

// MARK: - Transformation Result

nonisolated struct RambleTransformationResult: Equatable, Sendable {
    let rawTranscript: String
    let cleanedText: String
    let rawDiffSegments: [RambleRawSegment]
    let summary: RambleEditSummary
    let timingProfile: RambleTextTimingProfile
    let runtime: RambleRuntimeEstimate
    let suggestedTitle: String
}

// MARK: - Undoable Draft History & Session State Machine

nonisolated enum RambleCapturePhase: Equatable, Sendable {
    case idle
    case starting
    case recording
    case paused
    case finalizing
    case review
}

nonisolated enum RambleRevisionSource: String, Equatable, Sendable {
    case raw
    case deterministicCleanup
    case deterministicTighten
    case appleIntelligence
    case localLLM
    case gemini
    case manualEdit
}

nonisolated struct RambleDraftRevision: Identifiable, Equatable, Sendable {
    let id: UUID
    let label: String
    let text: String
    let source: RambleRevisionSource
    let timestamp: Date

    init(
        id: UUID = UUID(),
        label: String,
        text: String,
        source: RambleRevisionSource,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.label = label
        self.text = text
        self.source = source
        self.timestamp = timestamp
    }
}

nonisolated struct RambleDraftHistory: Equatable, Sendable {
    static let maxIntermediateRevisions = 30

    /// Revision 0 is permanently pinned outside the bounded ring so `restoreRaw()` always works.
    let rawRevision: RambleDraftRevision
    private(set) var intermediateRevisions: [RambleDraftRevision]
    /// 0 refers to `rawRevision`; `1...intermediateRevisions.count` indexes into `intermediateRevisions`.
    private(set) var currentIndex: Int

    init(rawTranscript: String, initialCleanedText: String? = nil, initialLabel: String = "Auto Cleanup") {
        self.rawRevision = RambleDraftRevision(label: "Raw Transcript", text: rawTranscript, source: .raw)
        if let initialCleanedText, initialCleanedText != rawTranscript {
            self.intermediateRevisions = [
                RambleDraftRevision(label: initialLabel, text: initialCleanedText, source: .deterministicCleanup)
            ]
            self.currentIndex = 1
        } else {
            self.intermediateRevisions = []
            self.currentIndex = 0
        }
    }

    var currentRevision: RambleDraftRevision {
        if currentIndex == 0 {
            return rawRevision
        }
        return intermediateRevisions[currentIndex - 1]
    }

    var currentText: String {
        currentRevision.text
    }

    var totalCount: Int {
        1 + intermediateRevisions.count
    }

    var canUndo: Bool {
        currentIndex > 0
    }

    var canRedo: Bool {
        currentIndex < intermediateRevisions.count
    }

    var isAtRaw: Bool {
        currentIndex == 0 || currentText == rawRevision.text
    }

    var undoLabel: String? {
        guard canUndo else { return nil }
        return currentRevision.label
    }

    var redoLabel: String? {
        guard canRedo else { return nil }
        return intermediateRevisions[currentIndex].label
    }

    /// Pushes a new revision if `text` differs from `currentText` (idempotent on no-op).
    @discardableResult
    mutating func push(text: String, label: String, source: RambleRevisionSource) -> Bool {
        guard text != currentText else { return false }

        if currentIndex < intermediateRevisions.count {
            intermediateRevisions.removeSubrange(currentIndex..<intermediateRevisions.count)
        }

        intermediateRevisions.append(
            RambleDraftRevision(label: label, text: text, source: source)
        )

        if intermediateRevisions.count > Self.maxIntermediateRevisions {
            let overflow = intermediateRevisions.count - Self.maxIntermediateRevisions
            intermediateRevisions.removeFirst(overflow)
        }
        currentIndex = intermediateRevisions.count
        return true
    }

    @discardableResult
    mutating func undo() -> String? {
        guard canUndo else { return nil }
        currentIndex -= 1
        return currentText
    }

    @discardableResult
    mutating func redo() -> String? {
        guard canRedo else { return nil }
        currentIndex += 1
        return currentText
    }

    @discardableResult
    mutating func restoreRaw() -> String {
        if currentText != rawRevision.text {
            _ = push(text: rawRevision.text, label: "Restored Raw", source: .raw)
        }
        return currentText
    }
}

/// Pure, unit-testable state machine coordinating raw transcript, cleanup options,
/// manual edits, undo history, and O(1) runtime recalculation on slider/preset drags.
nonisolated struct RambleDraftSession: Equatable, Sendable {
    var rawTranscript: String
    var format: RambleTargetFormat
    var options: RambleCleanupOptions
    var title: String
    var hasUserEditedTitle: Bool = false

    private(set) var transformation: RambleTransformationResult
    private(set) var history: RambleDraftHistory
    private(set) var editableText: String
    private(set) var timingProfile: RambleTextTimingProfile
    private(set) var hasUncommittedManualEdits: Bool = false
    private(set) var lastNotice: String?

    init(
        rawTranscript: String = "",
        format: RambleTargetFormat = RambleTargetFormat(),
        options: RambleCleanupOptions = RambleCleanupOptions()
    ) {
        self.rawTranscript = rawTranscript
        self.format = format
        self.options = options
        let result = RambleScriptEngine.transform(
            rawTranscript: rawTranscript,
            format: format,
            options: options
        )
        self.transformation = result
        self.history = RambleDraftHistory(
            rawTranscript: rawTranscript,
            initialCleanedText: result.cleanedText
        )
        self.editableText = result.cleanedText
        self.timingProfile = result.timingProfile
        self.title = result.suggestedTitle
    }

    var runtime: RambleRuntimeEstimate {
        RambleRuntimeEstimate.evaluate(
            profile: timingProfile,
            targetSeconds: format.targetDurationSeconds,
            targetWPM: format.targetWPM
        )
    }

    var canSaveOrStart: Bool {
        runtime.spokenWordCount > 0
    }

    /// Re-initializes session after finishing a voice capture (or pasting new raw text).
    mutating func loadCapturedTranscript(_ newRaw: String) {
        rawTranscript = newRaw
        let result = RambleScriptEngine.transform(
            rawTranscript: newRaw,
            format: format,
            options: options
        )
        transformation = result
        history = RambleDraftHistory(
            rawTranscript: newRaw,
            initialCleanedText: result.cleanedText
        )
        editableText = result.cleanedText
        timingProfile = result.timingProfile
        hasUncommittedManualEdits = false
        lastNotice = nil
        if !hasUserEditedTitle {
            title = result.suggestedTitle
        }
    }

    /// Updates editable script text during live typing without flooding the 30-entry undo stack.
    mutating func applyManualEdit(_ newText: String) {
        guard newText != editableText else { return }
        editableText = newText
        timingProfile = RambleRuntimeEstimate.profile(for: newText)
        hasUncommittedManualEdits = (newText != history.currentText)
    }

    /// Commits pending coalesced typing into `RambleDraftHistory`.
    mutating func commitManualEditsIfNeeded() {
        guard hasUncommittedManualEdits else { return }
        _ = history.push(text: editableText, label: "Manual Edit", source: .manualEdit)
        hasUncommittedManualEdits = false
    }

    /// Side-effect-free target duration update (O(1), never overwrites `editableText`).
    mutating func setTargetDuration(seconds: Int) {
        format.targetDurationSeconds = RambleTargetFormat.clampedDuration(seconds)
    }

    /// Side-effect-free WPM update (O(1), never overwrites `editableText`).
    mutating func setTargetWPM(_ wpm: Int) {
        format.targetWPM = ScriptMetrics.clampedWPM(wpm)
    }

    /// Side-effect-free preset switch (updates format WPM & default duration, never overwrites `editableText`).
    mutating func selectPreset(_ presetID: CreatorPresetID, baselineWPM: Int? = nil) {
        format = RambleTargetFormat(presetID: presetID, baselineWPM: baselineWPM)
    }

    /// Updates cleanup options, checkpointing any uncommitted manual edits into Undo first.
    mutating func updateCleanupOptions(_ updated: RambleCleanupOptions, changeLabel: String = "Updated Cleanup") {
        guard updated != options else { return }
        let hadEdits = hasUncommittedManualEdits
        commitManualEditsIfNeeded()
        options = updated
        let result = RambleScriptEngine.transform(
            rawTranscript: rawTranscript,
            format: format,
            options: options
        )
        transformation = result
        _ = history.push(text: result.cleanedText, label: changeLabel, source: .deterministicCleanup)
        editableText = history.currentText
        timingProfile = RambleRuntimeEstimate.profile(for: editableText)
        hasUncommittedManualEdits = false
        if !hasUserEditedTitle {
            title = result.suggestedTitle
        }
        lastNotice = hadEdits ? "Previous edits saved to Undo Pass." : nil
    }

    /// Applies deterministic Tier-2 budget tightening (idempotent, undoable).
    @discardableResult
    mutating func applyDeterministicTighten() -> Bool {
        commitManualEditsIfNeeded()
        let tightened = RambleScriptEngine.tightenToTargetBudget(
            text: editableText,
            format: format,
            options: options
        )
        let pushed = history.push(
            text: tightened,
            label: "Deterministic Tighten",
            source: .deterministicTighten
        )
        if pushed {
            editableText = history.currentText
            timingProfile = RambleRuntimeEstimate.profile(for: editableText)
            lastNotice = nil
        } else {
            lastNotice = "Script is already as tight as deterministic rules allow."
        }
        return pushed
    }

    /// Applies an AI / Local LLM refined script onto the undoable history stack.
    @discardableResult
    mutating func applyRefinedScript(_ refined: String, label: String, source: RambleRevisionSource) -> Bool {
        commitManualEditsIfNeeded()
        let pushed = history.push(text: refined, label: label, source: source)
        if pushed {
            editableText = history.currentText
            timingProfile = RambleRuntimeEstimate.profile(for: editableText)
            lastNotice = nil
        }
        return pushed
    }

    mutating func undoPass() {
        commitManualEditsIfNeeded()
        if let previous = history.undo() {
            editableText = previous
            timingProfile = RambleRuntimeEstimate.profile(for: editableText)
            hasUncommittedManualEdits = false
            lastNotice = nil
        }
    }

    mutating func redoPass() {
        if let next = history.redo() {
            editableText = next
            timingProfile = RambleRuntimeEstimate.profile(for: editableText)
            hasUncommittedManualEdits = false
            lastNotice = nil
        }
    }

    mutating func restoreRaw() {
        commitManualEditsIfNeeded()
        editableText = history.restoreRaw()
        timingProfile = RambleRuntimeEstimate.profile(for: editableText)
        hasUncommittedManualEdits = false
        lastNotice = nil
    }
}

// MARK: - Core Deterministic Engine

nonisolated enum RambleScriptEngine {

    // MARK: Public Entry Points

    static func transform(
        rawTranscript: String,
        format: RambleTargetFormat = RambleTargetFormat(),
        options: RambleCleanupOptions = RambleCleanupOptions()
    ) -> RambleTransformationResult {
        guard !rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let emptySegments: [RambleRawSegment] = rawTranscript.isEmpty
                ? []
                : [RambleRawSegment(id: 0, text: rawTranscript, status: .kept, replacement: nil)]
            let runtime = RambleRuntimeEstimate.evaluate(
                profile: .empty,
                targetSeconds: format.targetDurationSeconds,
                targetWPM: format.targetWPM
            )
            return RambleTransformationResult(
                rawTranscript: rawTranscript,
                cleanedText: "",
                rawDiffSegments: emptySegments,
                summary: RambleEditSummary(
                    fillersRemovedCount: 0,
                    falseStartsCollapsedCount: 0,
                    cuesInsertedCount: 0,
                    lineCount: 0,
                    rawWordCount: 0,
                    cleanedWordCount: 0
                ),
                timingProfile: .empty,
                runtime: runtime,
                suggestedTitle: "Voice Ramble"
            )
        }

        var tokens = tokenize(rawTranscript)
        let rawWordCount = tokens.reduce(0) { $0 + ($1.kind.isSpokenWord ? 1 : 0) }

        var fillersRemoved = 0
        var falseStartsCollapsed = 0

        // Stage 0: Always strip Whisper non-speech tags & neutralize stray brackets
        for index in tokens.indices {
            switch tokens[index].kind {
            case .cue(let isWhisperArtifact) where isWhisperArtifact:
                tokens[index].status = .removedFiller
                fillersRemoved += 1
            case .punctuation(.strayBracket):
                tokens[index].status = .normalized
                if tokens[index].raw == "[" {
                    tokens[index].replacement = "("
                } else if tokens[index].raw == "]" {
                    tokens[index].replacement = ")"
                } else {
                    // Empty "[]"
                    tokens[index].replacement = ""
                }
            default:
                break
            }
        }

        // Stage 1: Locale-gated, quote-protected filler stripping
        if options.stripFillerWords && shouldApplyEnglishRules(options: options, tokens: tokens) {
            fillersRemoved += stripTier1Fillers(&tokens)
        }

        // Stage 2: False-start, stutter & explicit multi-word repair collapsing
        if options.collapseFalseStarts {
            let applyEnglishRepairs = shouldApplyEnglishRules(options: options, tokens: tokens)
            falseStartsCollapsed += collapseFalseStarts(&tokens, applyEnglishRepairs: applyEnglishRepairs)
        }

        // Cleanup orphan punctuation/spaces and repair sentence-start capitalization
        cleanupOrphanPunctuationAndCapitalization(&tokens)

        // Build lossless diff segments (merging contiguous same-status runs)
        let diffSegments = buildLosslessDiffSegments(from: tokens)

        // Reconstruct surviving token stream for Stages 3 & 4
        let (formattedText, cuesInserted, lineCount) = formatTeleprompterScript(
            from: tokens,
            options: options
        )

        let profile = RambleRuntimeEstimate.profile(for: formattedText)
        let runtime = RambleRuntimeEstimate.evaluate(
            profile: profile,
            targetSeconds: format.targetDurationSeconds,
            targetWPM: format.targetWPM
        )

        let summary = RambleEditSummary(
            fillersRemovedCount: fillersRemoved,
            falseStartsCollapsedCount: falseStartsCollapsed,
            cuesInsertedCount: cuesInserted,
            lineCount: lineCount,
            rawWordCount: rawWordCount,
            cleanedWordCount: profile.spokenWordCount
        )

        return RambleTransformationResult(
            rawTranscript: rawTranscript,
            cleanedText: formattedText,
            rawDiffSegments: diffSegments,
            summary: summary,
            timingProfile: profile,
            runtime: runtime,
            suggestedTitle: deriveTitle(from: formattedText)
        )
    }

    /// Deterministic Tier-2 budget tightening pass (100% offline, idempotent).
    static func tightenToTargetBudget(
        text: String,
        format: RambleTargetFormat,
        options: RambleCleanupOptions
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var working = trimmed
        if options.isEnglishLocale {
            // High-precision concise phrase substitutions (preserving case where applicable).
            let phraseReplacements: [(String, String)] = [
                ("at this point in time", "now"),
                ("in order to", "to"),
                ("due to the fact that", "because"),
                ("the fact that", "that"),
                ("for the purpose of", "to"),
                ("in the event that", "if"),
                ("a large number of", "many"),
                ("in spite of the fact that", "although"),
                ("with regard to", "about"),
                ("in terms of", "for"),
                ("each and every", "every"),
                ("first and foremost", "first"),
                ("basically, ", ""),
                ("honestly, ", ""),
                ("actually, ", ""),
                ("literally, ", "")
            ]
            for (needle, replacement) in phraseReplacements {
                working = replaceCaseInsensitiveWholePhrase(in: working, phrase: needle, replacement: replacement)
            }
            // Strip parenthetical ", right, " (never "right now", "right below", or ", right?").
            working = replaceCaseInsensitiveWholePhrase(in: working, phrase: ", right, ", replacement: ", ")
            // Strip "kind of " / "sort of " only before common adjectives/verbs, never before determiners/nouns.
            working = stripSafeHedgeAdverbs(in: working)
        }

        // Preserve existing cues while re-applying clean capitalization and DP line wrapping.
        var rewrapOptions = options
        rewrapOptions.insertStageCues = false
        var mutableTokens = tokenize(working)
        cleanupOrphanPunctuationAndCapitalization(&mutableTokens)
        var (reformatted, _, _) = formatTeleprompterScript(from: mutableTokens, options: rewrapOptions)

        // If still strictly over target duration, deterministically trim trailing sentences
        // to fit within format.targetDurationSeconds (idempotent once within budget).
        let estimateAfterPhrases = RambleRuntimeEstimate.measure(text: reformatted, format: format)
        if estimateAfterPhrases.estimatedSeconds > format.targetDurationSeconds {
            let trimmedToBudget = trimTrailingSentencesToBudget(
                reformatted,
                format: format,
                options: rewrapOptions
            )
            if !trimmedToBudget.isEmpty {
                reformatted = trimmedToBudget
            }
        }
        return reformatted
    }

    private static func trimTrailingSentencesToBudget(
        _ text: String,
        format: RambleTargetFormat,
        options: RambleCleanupOptions
    ) -> String {
        var sentences: [String] = []
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let s = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty {
                sentences.append(s)
            }
            return true
        }
        // Fall back to deterministic punctuation splitting if NLTokenizer didn't segment
        // (e.g. lowercase ASR transcripts or synthetic tokens).
        if sentences.count <= 1 {
            sentences = splitSentencesDeterministically(text)
        }
        guard sentences.count > 1 else { return text }

        var kept: [String] = []
        for sentence in sentences {
            let candidate = (kept + [sentence]).joined(separator: " ")
            let candidateEst = RambleRuntimeEstimate.measure(text: candidate, format: format)
            if candidateEst.estimatedSeconds <= format.targetDurationSeconds || kept.isEmpty {
                kept.append(sentence)
            } else {
                break
            }
        }
        guard kept.count < sentences.count else { return text }

        let joined = kept.joined(separator: " ")
        var tokens = tokenize(joined)
        cleanupOrphanPunctuationAndCapitalization(&tokens)
        let (reformatted, _, _) = formatTeleprompterScript(from: tokens, options: options)
        return reformatted
    }

    private static func splitSentencesDeterministically(_ text: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            current.append(ch)
            let isCJKTerminal = (ch == "。" || ch == "！" || ch == "？")
            let isLatinTerminal = (ch == "." || ch == "!" || ch == "?")
            let nextIsBoundary = (i + 1 == chars.count) || chars[i + 1].isWhitespace
            if isCJKTerminal || (isLatinTerminal && nextIsBoundary) {
                // Don't split on decimal numbers like 26.0 or known abbreviations like Dr.
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                let lastWord = trimmed.split(whereSeparator: \.isWhitespace).last.map { String($0).lowercased() } ?? ""
                if !knownAbbreviations.contains(lastWord) && !trimmed.isEmpty {
                    sentences.append(trimmed)
                    current = ""
                }
            }
            i += 1
        }
        let remainder = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty {
            sentences.append(remainder)
        }
        return sentences
    }

    /// Post-sanitizes and validates AI output against the source draft, rejecting empty,
    /// truncated, or runaway-hallucinated responses (>2.2x spoken word expansion).
    static func sanitizeRefinedOutput(
        _ rawOutput: String,
        sourceText: String,
        format: RambleTargetFormat,
        options: RambleCleanupOptions
    ) -> String? {
        let cleaned = sanitizeRefinedOutput(rawOutput, options: options)
        guard !cleaned.isEmpty else { return nil }
        let sourceEst = RambleRuntimeEstimate.measure(text: sourceText, format: format)
        let outEst = RambleRuntimeEstimate.measure(text: cleaned, format: format)
        guard outEst.spokenWordCount > 0 else { return nil }
        if sourceEst.spokenWordCount >= 4 {
            let maxAllowedWords = max(sourceEst.spokenWordCount + 12, Int((Double(sourceEst.spokenWordCount) * 2.2).rounded(.up)))
            if outEst.spokenWordCount > maxAllowedWords {
                return nil
            }
        }
        return cleaned
    }

    /// Post-sanitizes output from Apple Intelligence or Local LLM before accepting into Undo history.
    static func sanitizeRefinedOutput(
        _ rawOutput: String,
        options: RambleCleanupOptions
    ) -> String {
        // 1. Strip NUL, C0/C1 control chars (except \n and \t), and Unicode bidi overrides.
        var cleanedScalars = String.UnicodeScalarView()
        cleanedScalars.reserveCapacity(rawOutput.unicodeScalars.count)
        for scalar in rawOutput.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x09 {
                cleanedScalars.append(scalar)
                continue
            }
            if v < 0x20 || (v >= 0x7F && v <= 0x9F) {
                continue
            }
            if (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069) {
                continue
            }
            cleanedScalars.append(scalar)
        }

        var text = String(cleanedScalars)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 2. Strip common LLM conversational preambles on line 1 BEFORE checking for code fences.
        let preamblePrefixes = [
            "here is your", "here's your", "here is the", "here's the",
            "sure, here", "sure! here", "certainly, here", "tightened script:"
        ]
        var lines = text.components(separatedBy: "\n")
        if let first = lines.first?.trimmingCharacters(in: .whitespaces).lowercased(),
           preamblePrefixes.contains(where: { first.hasPrefix($0) }),
           lines.count > 1 {
            lines.removeFirst()
            while let next = lines.first, next.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.removeFirst()
            }
        }

        // 3. Strip markdown code fences (``` or ```markdown ... ```).
        if lines.first?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true {
            lines.removeFirst()
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.removeLast()
            }
            if lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true {
                lines.removeLast()
            }
        }

        // 4. Clean per-line markdown artifacts: headings, task checkboxes, links, bold/italic markers.
        let sanitizedLines: [String] = lines.map { rawLine in
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            // Strip markdown heading prefixes ("# ", "## ", "### ")
            while line.hasPrefix("#") {
                let afterHashes = line.drop(while: { $0 == "#" })
                if afterHashes.first == " " {
                    line = String(afterHashes.dropFirst()).trimmingCharacters(in: .whitespaces)
                } else {
                    break
                }
            }
            // Strip task checkboxes "- [ ] " / "- [x] " / "* [ ] "
            for box in ["- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] ", "* [X] "] {
                if line.hasPrefix(box) {
                    line = String(line.dropFirst(box.count))
                }
            }
            // Strip markdown links [label](https://...) -> label
            line = stripMarkdownLinks(in: line)
            // Strip bold/italic emphasis markers
            line = line.replacingOccurrences(of: "**", with: "")
            line = line.replacingOccurrences(of: "__", with: "")
            return line
        }

        text = sanitizedLines.joined(separator: "\n")

        // 5. Neutralize any stray/unbalanced/nested brackets via Stage 0 scanner.
        var tokens = tokenize(text)
        for index in tokens.indices {
            if case .punctuation(.strayBracket) = tokens[index].kind {
                tokens[index].status = .normalized
                tokens[index].replacement = tokens[index].raw == "[" ? "(" : (tokens[index].raw == "]" ? ")" : "")
            } else if case .cue(let isArtifact) = tokens[index].kind, isArtifact {
                tokens[index].status = .removedFiller
            }
        }

        var rewrapOptions = options
        rewrapOptions.insertStageCues = false
        let (finalText, _, _) = formatTeleprompterScript(from: tokens, options: rewrapOptions)
        return finalText
    }

    static func deriveTitle(from text: String) -> String {
        // Strip all balanced [...] stage cues before extracting the first spoken line.
        let withoutCues = stripBracketCues(from: text)
        let candidateLine = withoutCues
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""

        guard !candidateLine.isEmpty else { return "Voice Ramble" }

        // Stop at first sentence-ending punctuation
        let terminalSet: Set<Character> = [".", "!", "?", "。", "！", "？", "؟"]
        var firstClause = candidateLine
        if let stopIndex = candidateLine.firstIndex(where: { terminalSet.contains($0) }) {
            let prefix = String(candidateLine[..<stopIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix.count >= 4 {
                firstClause = prefix
            }
        }

        let trimChars = CharacterSet(charactersIn: "\"'“”‘’()[] ,;:—–-")
        firstClause = firstClause.trimmingCharacters(in: trimChars)
        guard !firstClause.isEmpty else { return "Voice Ramble" }

        let maxChars = 48
        if firstClause.count <= maxChars {
            return firstClause
        }

        let limitIndex = firstClause.index(firstClause.startIndex, offsetBy: maxChars)
        var cut = limitIndex
        if let lastSpace = firstClause[..<limitIndex].lastIndex(where: \.isWhitespace),
           firstClause.distance(from: firstClause.startIndex, to: lastSpace) >= 12 {
            cut = lastSpace
        }
        return String(firstClause[..<cut]).trimmingCharacters(in: trimChars) + "…"
    }

    // MARK: Stage 0 — Single-Pass Lossless Scanner

    static func tokenize(_ input: String) -> [RambleToken] {
        var tokens: [RambleToken] = []
        tokens.reserveCapacity(max(16, input.count / 4))

        var index = input.startIndex
        let end = input.endIndex

        while index < end {
            let ch = input[index]

            // 1. Whitespace run
            if ch.isWhitespace {
                let start = index
                var newlineCount = 0
                while index < end && input[index].isWhitespace {
                    if input[index] == "\n" || input[index] == "\r\n" {
                        newlineCount += 1
                    }
                    index = input.index(after: index)
                }
                let raw = String(input[start..<index])
                tokens.append(
                    RambleToken(
                        range: start..<index,
                        raw: raw,
                        kind: .whitespace(hasNewline: newlineCount > 0, isParagraphBreak: newlineCount >= 2)
                    )
                )
                continue
            }

            // 2. Bracket handling: balanced single-line cues, nested neutralization, stray brackets
            if ch == "[" {
                if let (cueEnd, token) = scanBracketToken(in: input, from: index) {
                    tokens.append(token)
                    index = cueEnd
                    continue
                }
                let next = input.index(after: index)
                tokens.append(
                    RambleToken(range: index..<next, raw: "[", kind: .punctuation(.strayBracket))
                )
                index = next
                continue
            }
            if ch == "]" {
                let next = input.index(after: index)
                tokens.append(
                    RambleToken(range: index..<next, raw: "]", kind: .punctuation(.strayBracket))
                )
                index = next
                continue
            }

            // 2b. Parenthesized Whisper artifacts: "(blank audio)", "(silence)", "(music)", "(laughter)"
            if ch == "(" {
                if let (endIdx, rawStr) = scanParenthesizedWhisperArtifact(in: input, from: index) {
                    tokens.append(
                        RambleToken(range: index..<endIdx, raw: rawStr, kind: .cue(isWhisperArtifact: true))
                    )
                    index = endIdx
                    continue
                }
            }

            // 3. Structured numbers / currency / versions / times / ratios ($1,000, $4.5M, 99.9%, iOS 26.0, 10:30, f/1.8)
            if let (numEnd, numRaw) = scanStructuredNumber(in: input, from: index) {
                tokens.append(
                    RambleToken(
                        range: index..<numEnd,
                        raw: numRaw,
                        kind: .word(
                            normalized: numRaw.lowercased(),
                            isAllCaps: false,
                            isAbbreviation: false,
                            isCJK: false,
                            isNumeric: true,
                            isTruncatedPrefix: false
                        )
                    )
                )
                index = numEnd
                continue
            }

            // 4. Handles & hashtags (@handle, #tag)
            if (ch == "@" || ch == "#") {
                let afterSigil = input.index(after: index)
                if afterSigil < end && (input[afterSigil].isLetter || input[afterSigil].isNumber) {
                    var cursor = afterSigil
                    while cursor < end && (input[cursor].isLetter || input[cursor].isNumber || input[cursor] == "_") {
                        cursor = input.index(after: cursor)
                    }
                    let raw = String(input[index..<cursor])
                    tokens.append(
                        RambleToken(
                            range: index..<cursor,
                            raw: raw,
                            kind: .word(
                                normalized: raw.lowercased(),
                                isAllCaps: false,
                                isAbbreviation: false,
                                isCJK: false,
                                isNumeric: false,
                                isTruncatedPrefix: false
                            )
                        )
                    )
                    index = cursor
                    continue
                }
            }

            // 5. CJK / Thai runs segmented with NLTokenizer(unit: .word)
            if isCJKOrThaiCharacter(ch) {
                let start = index
                while index < end && isCJKOrThaiCharacter(input[index]) {
                    index = input.index(after: index)
                }
                let runRange = start..<index
                let segmented = segmentCJKRun(in: input, range: runRange)
                tokens.append(contentsOf: segmented)
                continue
            }

            // 6. Space-delimited words (excluding emoji keycaps like 1️⃣ containing U+20E3)
            if isWordStart(ch) {
                let (wordEnd, wordToken) = scanSpaceDelimitedWord(in: input, from: index)
                tokens.append(wordToken)
                index = wordEnd
                continue
            }

            // 7. Multi-char dashes / ellipsis ("--", "...")
            if ch == "-" {
                let next = input.index(after: index)
                if next < end && input[next] == "-" {
                    var cursor = next
                    while cursor < end && input[cursor] == "-" {
                        cursor = input.index(after: cursor)
                    }
                    tokens.append(
                        RambleToken(range: index..<cursor, raw: String(input[index..<cursor]), kind: .punctuation(.dash))
                    )
                    index = cursor
                    continue
                }
                tokens.append(RambleToken(range: index..<next, raw: "-", kind: .punctuation(.dash)))
                index = next
                continue
            }
            if ch == "." {
                var cursor = index
                var dotCount = 0
                while cursor < end && input[cursor] == "." && dotCount < 3 {
                    cursor = input.index(after: cursor)
                    dotCount += 1
                }
                if dotCount == 3 {
                    tokens.append(
                        RambleToken(range: index..<cursor, raw: "...", kind: .punctuation(.dash))
                    )
                    index = cursor
                    continue
                }
            }

            // 8. Single-char punctuation or symbol/emoji
            let next = input.index(after: index)
            let raw = String(input[index..<next])
            if let punctKind = classifyPunctuation(ch) {
                tokens.append(RambleToken(range: index..<next, raw: raw, kind: .punctuation(punctKind)))
            } else {
                tokens.append(RambleToken(range: index..<next, raw: raw, kind: .symbol))
            }
            index = next
        }

        annotateBalancedQuotes(&tokens)
        return tokens
    }

    private static func scanBracketToken(in input: String, from start: String.Index) -> (String.Index, RambleToken)? {
        let end = input.endIndex
        var cursor = input.index(after: start)
        var scannedChars = 0
        var depth = 1
        var hadNestedOpen = false

        while cursor < end && scannedChars < 64 {
            let ch = input[cursor]
            if ch == "\n" || ch == "\r\n" {
                return nil
            }
            if ch == "[" {
                depth += 1
                hadNestedOpen = true
            } else if ch == "]" {
                depth -= 1
                if depth == 0 {
                    let finalEnd = input.index(after: cursor)
                    let raw = String(input[start..<finalEnd])
                    let innerRaw = String(raw.dropFirst().dropLast())
                    let body = innerRaw.trimmingCharacters(in: .whitespaces)
                    if body.isEmpty {
                        return (
                            finalEnd,
                            RambleToken(range: start..<finalEnd, raw: raw, kind: .punctuation(.strayBracket))
                        )
                    }
                    if hadNestedOpen {
                        let inner = innerRaw
                            .replacingOccurrences(of: "[", with: "(")
                            .replacingOccurrences(of: "]", with: ")")
                        var token = RambleToken(
                            range: start..<finalEnd,
                            raw: raw,
                            kind: .cue(isWhisperArtifact: isWhisperArtifactBody(inner))
                        )
                        token.status = .normalized
                        token.replacement = "[\(inner)]"
                        return (finalEnd, token)
                    }
                    // Inline numeric citation like [1] or [12] -> normalize to (1) so PromptMatcher doesn't treat as cue
                    if body.allSatisfy({ $0.isASCII && $0.isNumber }) {
                        var token = RambleToken(
                            range: start..<finalEnd,
                            raw: raw,
                            kind: .word(
                                normalized: body,
                                isAllCaps: false,
                                isAbbreviation: false,
                                isCJK: false,
                                isNumeric: true,
                                isTruncatedPrefix: false
                            )
                        )
                        token.status = .normalized
                        token.replacement = "(\(body))"
                        return (finalEnd, token)
                    }
                    let token = RambleToken(
                        range: start..<finalEnd,
                        raw: raw,
                        kind: .cue(isWhisperArtifact: isWhisperArtifactBody(body))
                    )
                    return (finalEnd, token)
                }
            }
            cursor = input.index(after: cursor)
            scannedChars += 1
        }
        return nil
    }

    private static func scanParenthesizedWhisperArtifact(
        in input: String,
        from start: String.Index
    ) -> (String.Index, String)? {
        let end = input.endIndex
        var cursor = input.index(after: start)
        var count = 0
        while cursor < end && count < 32 {
            let ch = input[cursor]
            if ch == "\n" || ch == "(" { return nil }
            if ch == ")" {
                let finalEnd = input.index(after: cursor)
                let raw = String(input[start..<finalEnd])
                let body = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if isWhisperArtifactBody(body) {
                    return (finalEnd, raw)
                }
                return nil
            }
            cursor = input.index(after: cursor)
            count += 1
        }
        return nil
    }

    private static func isWhisperArtifactBody(_ rawBody: String) -> Bool {
        let normalized = rawBody
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
        guard !normalized.isEmpty else { return false }
        if whisperArtifactExact.contains(normalized) { return true }
        return whisperArtifactPrefixes.contains { normalized.hasPrefix($0) }
    }

    private static let whisperArtifactExact: Set<String> = [
        "blank audio", "silence", "music", "music playing", "applause",
        "laughter", "inaudible", "no speech", "crosstalk", "cough",
        "coughing", "sigh", "noise", "static", "bell", "beep", "cheering"
    ]

    private static let whisperArtifactPrefixes: [String] = [
        "inaudible ", "music ", "background noise", "ambient noise"
    ]

    private static func scanStructuredNumber(in input: String, from start: String.Index) -> (String.Index, String)? {
        let end = input.endIndex
        var cursor = start
        let first = input[cursor]

        // Special camera aperture / ratio pattern: f/1.8, F/2.8
        if (first == "f" || first == "F") {
            let next = input.index(after: cursor)
            if next < end && input[next] == "/" {
                let afterSlash = input.index(after: next)
                if afterSlash < end && input[afterSlash].isASCII && input[afterSlash].isNumber {
                    cursor = afterSlash
                    while cursor < end && (input[cursor].isASCII && input[cursor].isNumber) {
                        cursor = input.index(after: cursor)
                    }
                    if cursor < end && input[cursor] == "." {
                        let afterDot = input.index(after: cursor)
                        if afterDot < end && input[afterDot].isASCII && input[afterDot].isNumber {
                            cursor = afterDot
                            while cursor < end && input[cursor].isASCII && input[cursor].isNumber {
                                cursor = input.index(after: cursor)
                            }
                        }
                    }
                    return (cursor, String(input[start..<cursor]))
                }
            }
        }

        let currencySet: Set<Character> = ["$", "€", "£", "¥"]
        let hasPrefixSign: Bool
        if currencySet.contains(first) || first == "±" || first == "+" {
            let next = input.index(after: cursor)
            guard next < end && input[next].isASCII && input[next].isNumber else { return nil }
            cursor = next
            hasPrefixSign = true
        } else if first.isASCII && first.isNumber && !isEmojiKeycap(first) {
            hasPrefixSign = false
        } else {
            return nil
        }

        while cursor < end && input[cursor].isASCII && input[cursor].isNumber {
            cursor = input.index(after: cursor)
        }

        // Absorb internal decimal/comma/colon numeric groups (e.g. 1,000, 26.0, 10:30, 16:9)
        while cursor < end {
            let sep = input[cursor]
            if sep == "." || sep == "," || sep == ":" {
                let afterSep = input.index(after: cursor)
                if afterSep < end && input[afterSep].isASCII && input[afterSep].isNumber {
                    cursor = afterSep
                    while cursor < end && input[cursor].isASCII && input[cursor].isNumber {
                        cursor = input.index(after: cursor)
                    }
                    continue
                }
            }
            break
        }

        // Absorb trailing compact units/ordinals (%, k, M, B, st, nd, rd, th, fps, px, ms, x, s, p, K)
        if cursor < end {
            if input[cursor] == "%" || input[cursor] == "×" {
                cursor = input.index(after: cursor)
            } else if input[cursor].isASCII && input[cursor].isLetter {
                let unitStart = cursor
                var unitEnd = cursor
                while unitEnd < end && input[unitEnd].isASCII && input[unitEnd].isLetter {
                    unitEnd = input.index(after: unitEnd)
                }
                let unit = String(input[unitStart..<unitEnd])
                let lowerUnit = unit.lowercased()
                let validUnits: Set<String> = [
                    "k", "m", "b", "bn", "st", "nd", "rd", "th",
                    "fps", "px", "ms", "x", "p", "s", "w", "hz", "khz", "gb", "mb", "tb"
                ]
                if validUnits.contains(lowerUnit) {
                    cursor = unitEnd
                } else if !hasPrefixSign {
                    // Words like "4th" matched above; words like "3d" or "24-hour" fall through to word scanner.
                    if unitEnd < end && input[unitEnd] == "-" {
                        return nil
                    }
                    return nil
                }
            }
        }

        // Don't swallow hyphenated compound words like "24-hour" or "60-second" here; let word scanner handle them.
        if cursor < end && input[cursor] == "-" {
            let afterHyphen = input.index(after: cursor)
            if afterHyphen < end && (input[afterHyphen].isLetter || input[afterHyphen].isNumber) {
                return nil
            }
        }

        return (cursor, String(input[start..<cursor]))
    }

    private static func scanSpaceDelimitedWord(in input: String, from start: String.Index) -> (String.Index, RambleToken) {
        let end = input.endIndex
        var cursor = start

        while cursor < end {
            let ch = input[cursor]
            if isWordBodyCharacter(ch) {
                cursor = input.index(after: cursor)
                continue
            }
            // Internal apostrophe between letters (I'm, don't, l'homme) or trailing possessive (creators')
            if ch == "'" || ch == "’" {
                let next = input.index(after: cursor)
                if next < end && input[next].isLetter {
                    cursor = next
                    continue
                }
                if cursor > start {
                    let prev = input[input.index(before: cursor)]
                    let nextIsBoundary = next == end || input[next].isWhitespace || classifyPunctuation(input[next]) != nil
                    if (prev == "s" || prev == "S") && nextIsBoundary {
                        cursor = next
                        break
                    }
                }
                break
            }
            // Internal single hyphen between letters/numbers (on-device, 24-hour, forty-two)
            if ch == "-" || ch == "‐" {
                let next = input.index(after: cursor)
                if next < end && (input[next].isLetter || input[next].isNumber) && !isCJKOrThaiCharacter(input[next]) {
                    cursor = next
                    continue
                }
                break
            }
            // Internal ZWNJ between letters (Persian/Arabic)
            if ch.unicodeScalars.count == 1 && ch.unicodeScalars.first?.value == 0x200C {
                let next = input.index(after: cursor)
                if next < end && input[next].isLetter {
                    cursor = next
                    continue
                }
            }
            break
        }

        var raw = String(input[start..<cursor])
        var isAbbreviation = false

        // Absorb dotted initialisms (u.s., e.g., i.e., a.m., p.m., ph.d.) and known abbreviations (dr., mr., vs.)
        if cursor < end && input[cursor] == "." {
            // Check multi-dot initialism like "e.g." / "u.s." / "ph.d."
            var probe = cursor
            var built = raw
            while probe < end && input[probe] == "." {
                let afterDot = input.index(after: probe)
                built.append(".")
                if afterDot < end && input[afterDot].isASCII && input[afterDot].isLetter {
                    let nextLetterEnd = input.index(after: afterDot)
                    if nextLetterEnd < end && input[nextLetterEnd] == "." {
                        built.append(input[afterDot])
                        probe = nextLetterEnd
                        continue
                    }
                }
                probe = afterDot
                break
            }
            let lowerBuilt = built.lowercased()
            if knownAbbreviations.contains(lowerBuilt) {
                cursor = probe
                raw = built
                isAbbreviation = true
            }
        }

        // Check truncated word stutter marker: 2+ letter word immediately followed by "-" + whitespace ("pro- probably")
        var isTruncatedPrefix = false
        if !isAbbreviation && cursor < end && input[cursor] == "-" {
            let afterHyphen = input.index(after: cursor)
            if afterHyphen < end && input[afterHyphen].isWhitespace && raw.count >= 2 && raw.allSatisfy(\.isLetter) {
                isTruncatedPrefix = true
            }
        }

        let normalized = raw
            .replacingOccurrences(of: "’", with: "'")
            .lowercased()
        let letters = raw.filter(\.isLetter)
        let isAllCaps = letters.count >= 2 && letters.allSatisfy(\.isUppercase)

        let token = RambleToken(
            range: start..<cursor,
            raw: raw,
            kind: .word(
                normalized: normalized,
                isAllCaps: isAllCaps,
                isAbbreviation: isAbbreviation,
                isCJK: false,
                isNumeric: false,
                isTruncatedPrefix: isTruncatedPrefix
            )
        )
        return (cursor, token)
    }

    private static func segmentCJKRun(in input: String, range: Range<String.Index>) -> [RambleToken] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = input
        var pieces: [RambleToken] = []
        var cursor = range.lowerBound

        tokenizer.enumerateTokens(in: range) { tokenRange, _ in
            if tokenRange.lowerBound > cursor {
                appendPerCharacterCJK(in: input, range: cursor..<tokenRange.lowerBound, into: &pieces)
            }
            let raw = String(input[tokenRange])
            pieces.append(
                RambleToken(
                    range: tokenRange,
                    raw: raw,
                    kind: .word(
                        normalized: raw,
                        isAllCaps: false,
                        isAbbreviation: false,
                        isCJK: true,
                        isNumeric: false,
                        isTruncatedPrefix: false
                    )
                )
            )
            cursor = tokenRange.upperBound
            return true
        }

        if cursor < range.upperBound {
            appendPerCharacterCJK(in: input, range: cursor..<range.upperBound, into: &pieces)
        }
        return pieces
    }

    private static func appendPerCharacterCJK(
        in input: String,
        range: Range<String.Index>,
        into tokens: inout [RambleToken]
    ) {
        var idx = range.lowerBound
        while idx < range.upperBound {
            let next = input.index(after: idx)
            let raw = String(input[idx..<next])
            tokens.append(
                RambleToken(
                    range: idx..<next,
                    raw: raw,
                    kind: .word(
                        normalized: raw,
                        isAllCaps: false,
                        isAbbreviation: false,
                        isCJK: true,
                        isNumeric: false,
                        isTruncatedPrefix: false
                    )
                )
            )
            idx = next
        }
    }

    private static func annotateBalancedQuotes(_ tokens: inout [RambleToken]) {
        // Pair straight double quotes ("..."), curly double quotes (“...”), and curly single quotes (‘...’).
        var activeDoubleOpen: Int?
        var activeCurlyDoubleOpen: Int?
        var activeCurlySingleOpen: Int?

        for i in tokens.indices {
            let raw = tokens[i].raw
            if raw == "\"" {
                if let openIdx = activeDoubleOpen {
                    tokens[i].kind = .punctuation(.closeQuote)
                    markQuoted(&tokens, openIndex: openIdx, closeIndex: i)
                    activeDoubleOpen = nil
                } else {
                    tokens[i].kind = .punctuation(.openQuote)
                    activeDoubleOpen = i
                }
            } else if raw == "“" {
                activeCurlyDoubleOpen = i
            } else if raw == "”", let openIdx = activeCurlyDoubleOpen {
                markQuoted(&tokens, openIndex: openIdx, closeIndex: i)
                activeCurlyDoubleOpen = nil
            } else if raw == "‘" {
                activeCurlySingleOpen = i
            } else if raw == "’", let openIdx = activeCurlySingleOpen {
                markQuoted(&tokens, openIndex: openIdx, closeIndex: i)
                activeCurlySingleOpen = nil
            }
        }

        // Also pair standalone straight single quotes ('...') that weren't absorbed into contractions.
        var activeSingleOpen: Int?
        for i in tokens.indices {
            if tokens[i].raw == "'" && !tokens[i].kind.isSpokenWord {
                if let openIdx = activeSingleOpen {
                    tokens[i].kind = .punctuation(.closeQuote)
                    markQuoted(&tokens, openIndex: openIdx, closeIndex: i)
                    activeSingleOpen = nil
                } else {
                    tokens[i].kind = .punctuation(.openQuote)
                    activeSingleOpen = i
                }
            }
        }
    }

    private static func markQuoted(_ tokens: inout [RambleToken], openIndex: Int, closeIndex: Int) {
        guard openIndex < closeIndex else { return }
        for idx in (openIndex + 1)..<closeIndex {
            tokens[idx].insideQuotes = true
        }
    }

    // MARK: Stage 1 — High-Precision, Locale-Gated Filler Stripping

    private static func shouldApplyEnglishRules(options: RambleCleanupOptions, tokens: [RambleToken]) -> Bool {
        guard options.isEnglishLocale else { return false }
        let latinWords = tokens.reduce(0) { count, token in
            if case .word(let norm, _, _, let isCJK, let isNumeric, _) = token.kind,
               !isCJK, !isNumeric,
               norm.unicodeScalars.contains(where: { ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) }) {
                return count + 1
            }
            return count
        }
        return latinWords > 0
    }

    private static func stripTier1Fillers(_ tokens: inout [RambleToken]) -> Int {
        var removedCount = 0
        let wordIndices = tokens.indices.filter { tokens[$0].kind.isSpokenWord && tokens[$0].status == .kept }
        guard !wordIndices.isEmpty else { return 0 }

        // Pass 1A: Multi-word hesitation phrases (same sentence only)
        var pos = 0
        while pos + 1 < wordIndices.count {
            let idx1 = wordIndices[pos]
            let idx2 = wordIndices[pos + 1]
            guard tokens[idx1].status == .kept,
                  tokens[idx2].status == .kept,
                  !tokens[idx1].insideQuotes,
                  !tokens[idx2].insideQuotes,
                  !crossesSentenceOrCue(tokens, from: idx1, to: idx2),
                  case .word(let w1, _, _, false, false, _) = tokens[idx1].kind,
                  case .word(let w2, _, _, false, false, _) = tokens[idx2].kind else {
                pos += 1
                continue
            }

            let pair = "\(w1) \(w2)"
            let prevWord = previousSpokenNormalized(tokens, beforeWordIndexPos: pos, wordIndices: wordIndices)
            let nextWord = nextSpokenNormalized(tokens, afterWordIndexPos: pos + 1, wordIndices: wordIndices)

            var shouldRemovePair = false

            if pair == "you know" {
                let forbiddenPrev: Set<String> = [
                    "do", "did", "does", "don't", "didn't", "would", "will", "can", "could",
                    "should", "might", "must", "if", "when", "since", "as", "that", "what",
                    "how", "to", "let", "make", "never", "always", "already", "also", "only",
                    "even", "just", "all", "we", "they"
                ]
                let forbiddenNext: Set<String> = [
                    "what", "how", "why", "who", "where", "when", "that", "if", "whether",
                    "the", "a", "an", "this", "these", "those", "my", "your", "our", "their",
                    "his", "her", "its", "me", "him", "us", "them", "it", "about", "better",
                    "more", "less", "nothing", "something", "everything", "anyone", "someone"
                ]
                let prevSafe = prevWord.map { !forbiddenPrev.contains($0) } ?? true
                let nextSafe = nextWord.map { !forbiddenNext.contains($0) } ?? true
                if prevSafe && nextSafe && isPauseDelimitedPhrase(tokens, startIdx: idx1, endIdx: idx2) {
                    shouldRemovePair = true
                }
            } else if pair == "i mean" {
                let forbiddenPrev: Set<String> = ["what", "that", "which", "do", "did", "don't", "didn't", "when", "if"]
                let forbiddenNext: Set<String> = ["it", "that", "this", "to", "business", "well", "harm", "no", "every", "what", "by"]
                let prevSafe = prevWord.map { !forbiddenPrev.contains($0) } ?? true
                let nextSafe = nextWord.map { !forbiddenNext.contains($0) } ?? true
                if prevSafe && nextSafe && isPauseDelimitedPhrase(tokens, startIdx: idx1, endIdx: idx2) {
                    shouldRemovePair = true
                }
            } else if pair == "so yeah" || pair == "yeah so" {
                let atClauseStart = isAtClauseStart(tokens, before: idx1)
                let atClauseEnd = isAtClauseEnd(tokens, after: idx2)
                if atClauseStart || atClauseEnd {
                    shouldRemovePair = true
                }
            } else if pair == "or whatever" {
                if isAtClauseEnd(tokens, after: idx2) || isPauseDelimitedPhrase(tokens, startIdx: idx1, endIdx: idx2) {
                    shouldRemovePair = true
                }
            } else if pair == "and uh" || pair == "but uh" || pair == "and um" || pair == "but um" {
                // Only strip the trailing hesitation token (preserve "and"/"but" connector)
                tokens[idx2].status = .removedFiller
                absorbAdjacentCommaOrSpace(&tokens, around: idx2)
                removedCount += 1
                pos += 2
                continue
            }

            if shouldRemovePair {
                for idx in idx1...idx2 {
                    if tokens[idx].status == .kept {
                        tokens[idx].status = .removedFiller
                    }
                }
                absorbSurroundingFillerPunctuation(&tokens, startIdx: idx1, endIdx: idx2)
                removedCount += 1
                pos += 2
                continue
            }
            pos += 1
        }

        // Pass 1B: Single-word Tier-1 hesitations + context-guarded er/ah/like
        for (posIndex, idx) in wordIndices.enumerated() {
            guard tokens[idx].status == .kept,
                  !tokens[idx].insideQuotes,
                  case .word(let norm, let isAllCaps, false, false, false, false) = tokens[idx].kind else {
                continue
            }

            if isAllCaps && (norm == "er" || norm == "ah" || norm == "mm" || norm == "ok" || norm == "so") {
                continue
            }

            // Unconditional elongated hesitations (never "mm", only "mmm+")
            if isUnconditionalHesitation(norm) {
                tokens[idx].status = .removedFiller
                absorbSurroundingFillerPunctuation(&tokens, startIdx: idx, endIdx: idx)
                removedCount += 1
                continue
            }

            // Guarded "er" / "ah" / "ahh+" (not after numeric token, must be pause-isolated for short forms)
            if norm == "er" || norm == "ah" || isElongatedAh(norm) {
                let precededByNumeric = isImmediatelyPrecededByNumeric(tokens, before: idx)
                if precededByNumeric { continue }
                if isElongatedAh(norm) || isPauseDelimitedPhrase(tokens, startIdx: idx, endIdx: idx) {
                    tokens[idx].status = .removedFiller
                    absorbSurroundingFillerPunctuation(&tokens, startIdx: idx, endIdx: idx)
                    removedCount += 1
                    continue
                }
            }

            // Guarded "like"
            if norm == "like" {
                // Creator CTA guard: "Like, comment, and subscribe!"
                let upcomingWindow = upcomingSpokenNormalized(
                    tokens,
                    afterWordIndexPos: posIndex,
                    wordIndices: wordIndices,
                    limit: 4
                )
                let ctaWords: Set<String> = ["comment", "share", "subscribe", "follow", "save", "repost", "rate"]
                if upcomingWindow.contains(where: { ctaWords.contains($0) }) { continue }

                let parenthetical = isStrictlyParenthetical(tokens, startIdx: idx, endIdx: idx)
                if !parenthetical {
                    let prevWord = previousSpokenNormalized(tokens, beforeWordIndexPos: posIndex, wordIndices: wordIndices)
                    let forbiddenPrev: Set<String> = [
                        "i", "you", "we", "they", "he", "she", "it", "don't", "doesn't", "didn't",
                        "would", "really", "just", "look", "looks", "looked", "feel", "feels", "felt",
                        "sound", "sounds", "seem", "seems", "act", "acts", "something", "nothing",
                        "anything", "more", "less", "much", "not", "hit", "leave", "drop", "smash",
                        "click", "tap", "press", "a", "the", "to", "will", "can", "might", "also"
                    ]
                    if let prevWord, forbiddenPrev.contains(prevWord) { continue }
                }

                let adjacentHesitation = isAdjacentToRemovedFiller(tokens, around: idx)
                let sentenceInitialPause = isAtClauseStart(tokens, before: idx) && hasImmediatePauseAfter(tokens, after: idx)

                if parenthetical || adjacentHesitation || sentenceInitialPause {
                    tokens[idx].status = .removedFiller
                    absorbSurroundingFillerPunctuation(&tokens, startIdx: idx, endIdx: idx)
                    removedCount += 1
                }
            }
        }

        return removedCount
    }

    private static func isUnconditionalHesitation(_ norm: String) -> Bool {
        if norm == "uh-huh" || norm == "mm-hmm" || norm == "uhh" || norm == "umm" {
            return true
        }
        // Matches: um+, uh+, erm+, hmm+, mhm+, mmm+
        if norm.hasPrefix("u") && norm.count >= 2 {
            let tail = norm.dropFirst()
            if tail.allSatisfy({ $0 == "m" }) || tail.allSatisfy({ $0 == "h" }) { return true }
        }
        if norm.hasPrefix("er") && norm.count >= 3 && norm.dropFirst(2).allSatisfy({ $0 == "m" }) {
            return true
        }
        if norm.hasPrefix("h") && norm.count >= 3 && norm.dropFirst().allSatisfy({ $0 == "m" }) {
            return true
        }
        if norm.count >= 3 && norm.allSatisfy({ $0 == "m" }) {
            return true
        }
        if norm == "mhm" || norm == "mhmm" {
            return true
        }
        return false
    }

    private static func isElongatedAh(_ norm: String) -> Bool {
        norm.hasPrefix("a") && norm.count >= 3 && norm.dropFirst().allSatisfy({ $0 == "h" })
    }

    // MARK: Stage 2 — Anti-Anaphora False-Start & Repair Collapsing

    private static func collapseFalseStarts(_ tokens: inout [RambleToken], applyEnglishRepairs: Bool) -> Int {
        var collapsedCount = 0

        // Pass 2A: Explicit multi-word repair markers (English-gated)
        if applyEnglishRepairs {
            collapsedCount += collapseExplicitRepairMarkers(&tokens)
        }

        // Pass 2B: Truncated word stutters ("pro- probably") + immediate 1-word stutters
        collapsedCount += collapseImmediateWordStutters(&tokens)

        // Pass 2C: Multi-word restart loops (n = 2...6, longest-match first)
        collapsedCount += collapseMultiWordRestartLoops(&tokens)

        return collapsedCount
    }

    private static func collapseExplicitRepairMarkers(_ tokens: inout [RambleToken]) -> Int {
        var collapsed = 0
        var changed = true
        while changed {
            changed = false
            let wordIndices = tokens.indices.filter { tokens[$0].kind.isSpokenWord && tokens[$0].status == .kept }
            guard wordIndices.count >= 3 else { break }

            let repairPhrases: [[String]] = [
                ["let", "me", "start", "over"],
                ["let", "me", "rephrase"],
                ["sorry", "i", "meant"],
                ["sorry", "let", "me"],
                ["scratch", "that"],
                ["wait", "no"],
                ["no", "wait"],
                ["sorry", "no"],
                ["actually", "no"],
                ["no", "actually"]
            ]

            for pos in 0..<wordIndices.count {
                let startTokenIdx = wordIndices[pos]
                guard !tokens[startTokenIdx].insideQuotes else { continue }

                var matchedLength: Int?
                var matchedPhrase: [String] = []
                for phrase in repairPhrases {
                    guard pos + phrase.count <= wordIndices.count else { continue }
                    var matches = true
                    for offset in 0..<phrase.count {
                        let idx = wordIndices[pos + offset]
                        guard !tokens[idx].insideQuotes,
                              case .word(let norm, _, _, false, false, _) = tokens[idx].kind,
                              norm == phrase[offset] else {
                            matches = false
                            break
                        }
                        if offset > 0 && crossesSentenceOrCue(tokens, from: wordIndices[pos + offset - 1], to: idx) {
                            matches = false
                            break
                        }
                    }
                    if matches {
                        matchedLength = phrase.count
                        matchedPhrase = phrase
                        break
                    }
                }

                guard let len = matchedLength else { continue }
                let markerEndTokenIdx = wordIndices[pos + len - 1]

                // Lexical guard on preceding word
                let prevNorm = previousSpokenNormalized(tokens, beforeWordIndexPos: pos, wordIndices: wordIndices)
                if matchedPhrase == ["wait", "no"] || matchedPhrase == ["no", "wait"] {
                    let blocked: Set<String> = ["don't", "can't", "won't", "to", "a"]
                    if let prevNorm, blocked.contains(prevNorm) { continue }
                }
                if matchedPhrase.first == "sorry" {
                    let blocked: Set<String> = ["i'm", "we're", "feel", "so", "very", "really", "not"]
                    if let prevNorm, blocked.contains(prevNorm) { continue }
                }

                // Require >= 2 continuation words in the script (never erase entire script)
                let remainingAfterMarker = wordIndices.count - (pos + len)
                if matchedPhrase == ["scratch", "that"] {
                    if remainingAfterMarker < 2 && pos < 2 { continue }
                } else if remainingAfterMarker < 2 {
                    continue
                }

                // Walk backward in the same sentence/paragraph to find abandoned fragment (1...8 words)
                var sentenceStartPos = pos
                while sentenceStartPos > 0 {
                    let prevIdx = wordIndices[sentenceStartPos - 1]
                    let currIdx = wordIndices[sentenceStartPos]
                    if crossesSentenceOrCue(tokens, from: prevIdx, to: currIdx) {
                        break
                    }
                    sentenceStartPos -= 1
                }

                let abandonedWordCount = pos - sentenceStartPos
                guard (1...8).contains(abandonedWordCount) else { continue }

                // Require explicit break punctuation before the marker OR lexical overlap with continuation
                let hasBreakBefore = hasExplicitBreakPunctuation(
                    tokens,
                    from: wordIndices[pos - 1],
                    to: startTokenIdx
                )
                let continuationStartNorm: String? = (pos + len < wordIndices.count)
                    ? normalizedWord(at: wordIndices[pos + len], in: tokens)
                    : nil
                let abandonedStartNorm = normalizedWord(at: wordIndices[sentenceStartPos], in: tokens)
                let hasOverlap = continuationStartNorm != nil && continuationStartNorm == abandonedStartNorm
                guard hasBreakBefore || hasOverlap else { continue }

                let rangeStart = wordIndices[sentenceStartPos]
                for idx in rangeStart...markerEndTokenIdx {
                    if tokens[idx].status == .kept {
                        tokens[idx].status = .removedFalseStart
                    }
                }
                absorbTrailingRepairPunctuation(&tokens, after: markerEndTokenIdx)
                collapsed += 1
                changed = true
                break
            }
        }
        return collapsed
    }

    private static func collapseImmediateWordStutters(_ tokens: inout [RambleToken]) -> Int {
        var collapsed = 0
        let lexicalizedDoubles: Set<String> = ["had", "that", "ha", "bye", "knock", "blah", "so"]
        let closedClassWords: Set<String> = [
            "i", "we", "you", "they", "he", "she", "it",
            "the", "a", "an", "this", "that", "these", "those",
            "my", "our", "your", "his", "her", "its", "their",
            "and", "but", "or", "if", "when", "while",
            "to", "for", "in", "on", "at", "of", "with", "from", "by",
            "is", "are", "was", "were", "be", "can", "could", "will", "would", "should",
            "have", "has", "had", "do", "does", "did", "just",
            "i'm", "we're", "you're", "they're", "it's", "that's", "there's"
        ]

        var changed = true
        while changed {
            changed = false
            let wordIndices = tokens.indices.filter { tokens[$0].kind.isSpokenWord && tokens[$0].status == .kept }
            guard wordIndices.count >= 2 else { break }

            for pos in 0..<(wordIndices.count - 1) {
                let idx1 = wordIndices[pos]
                let idx2 = wordIndices[pos + 1]
                guard !tokens[idx1].insideQuotes, !tokens[idx2].insideQuotes else { continue }
                guard !crossesSentenceOrCue(tokens, from: idx1, to: idx2) else { continue }

                guard case .word(let w1, _, _, let isCJK1, let isNum1, let isTrunc1) = tokens[idx1].kind,
                      case .word(let w2, _, _, let isCJK2, let isNum2, _) = tokens[idx2].kind else {
                    continue
                }
                if isCJK1 || isCJK2 || isNum1 || isNum2 { continue }

                // Truncated word stutter: "pro- probably"
                if isTrunc1 && w1.count >= 2 && w2.hasPrefix(w1) && w2.count > w1.count {
                    for idx in idx1..<idx2 {
                        if tokens[idx].status == .kept {
                            tokens[idx].status = .removedFalseStart
                        }
                    }
                    collapsed += 1
                    changed = true
                    break
                }

                guard w1 == w2 else { continue }

                let bridge = analyzeBridge(tokens, from: idx1, to: idx2)
                if bridge.hasTerminal || bridge.hasCue || bridge.hasParagraphBreak { continue }

                if !bridge.hasDash && !bridge.hasRemovedFiller {
                    if lexicalizedDoubles.contains(w1) { continue }
                    if bridge.hasComma && !closedClassWords.contains(w1) {
                        // Preserve emphatic open-class repetition ("Never, never give up!")
                        continue
                    }
                }

                // Mark earlier word + interstitial punctuation/spaces as removedFalseStart, keeping 1 space before idx2 if needed
                for idx in idx1..<idx2 {
                    if tokens[idx].status == .kept {
                        tokens[idx].status = .removedFalseStart
                    }
                }
                collapsed += 1
                changed = true
                break
            }
        }
        return collapsed
    }

    private static func collapseMultiWordRestartLoops(_ tokens: inout [RambleToken]) -> Int {
        var collapsed = 0
        let coordinatorsAndCopulas: Set<String> = [
            "and", "or", "nor", "but", "yet", "so",
            "is", "are", "was", "were", "means", "vs", "versus", "then", "than"
        ]
        let danglingHeads: Set<String> = [
            "a", "an", "the", "my", "your", "our", "their", "his", "her",
            "to", "of", "in", "on", "at", "for", "with", "from", "by", "into", "about",
            "is", "are", "was", "were", "will", "would", "can", "could", "should",
            "that", "this", "very", "really"
        ]

        var changed = true
        while changed {
            changed = false
            let wordIndices = tokens.indices.filter { tokens[$0].kind.isSpokenWord && tokens[$0].status == .kept }
            guard wordIndices.count >= 4 else { break }

            outer: for i in 0..<(wordIndices.count - 3) {
                let maxN = min(6, (wordIndices.count - i) / 2)
                guard maxN >= 2 else { continue }

                for n in (2...maxN).reversed() {
                    // Try gap = 0 (immediate loop) first, then gap = 1...3 (abandoned tail)
                    for gap in 0...3 {
                        let j = i + n + gap
                        guard j + n <= wordIndices.count else { continue }

                        // Verify exact n-word match & zero CJK/quote/sentence crossings
                        var matches = true
                        for k in 0..<n {
                            let leftIdx = wordIndices[i + k]
                            let rightIdx = wordIndices[j + k]
                            if tokens[leftIdx].insideQuotes || tokens[rightIdx].insideQuotes {
                                matches = false
                                break
                            }
                            guard case .word(let lw, _, _, let lCJK, _, _) = tokens[leftIdx].kind,
                                  case .word(let rw, _, _, let rCJK, _, _) = tokens[rightIdx].kind,
                                  !lCJK, !rCJK, lw == rw else {
                                matches = false
                                break
                            }
                        }
                        guard matches else { continue }

                        // Never cross terminal punctuation, paragraph break, or cue between i and j+n-1
                        if crossesSentenceOrCue(tokens, from: wordIndices[i], to: wordIndices[j + n - 1]) {
                            continue
                        }

                        if gap == 0 {
                            // Exempt short emphatic exclamations ending in "!" ("No way, no way!")
                            if n <= 3 && endsWithExclamation(tokens, after: wordIndices[j + n - 1]) {
                                continue
                            }
                        } else {
                            // Abandoned-tail restart (1 <= gap <= 3): require positive disfluency evidence
                            let middleWords: [String] = (0..<gap).compactMap { offset in
                                normalizedWord(at: wordIndices[i + n + offset], in: tokens)
                            }
                            let preRepeatBridge = analyzeBridge(tokens, from: wordIndices[j - 1], to: wordIndices[j])
                            let hasExplicitDisfluency = preRepeatBridge.hasDash || preRepeatBridge.hasRemovedFiller

                            if !hasExplicitDisfluency {
                                // Block parallel/anaphoric clauses with coordinators/copulas
                                if middleWords.contains(where: { coordinatorsAndCopulas.contains($0) }) {
                                    continue
                                }
                                // Require dangling incomplete head with gap <= 2 and no comma
                                guard gap <= 2,
                                      !preRepeatBridge.hasComma,
                                      let tailWord = middleWords.last,
                                      danglingHeads.contains(tailWord) else {
                                    continue
                                }
                            }
                        }

                        // Collapse W[i..<j] as removedFalseStart
                        for idx in wordIndices[i]..<wordIndices[j] {
                            if tokens[idx].status == .kept {
                                tokens[idx].status = .removedFalseStart
                            }
                        }
                        collapsed += 1
                        changed = true
                        break outer
                    }
                }
            }
        }
        return collapsed
    }

    // MARK: Orphan Punctuation & Capitalization Repair

    private static func cleanupOrphanPunctuationAndCapitalization(_ tokens: inout [RambleToken]) {
        // 1. Remove dangling commas/dashes at start of document/sentence or duplicated consecutively.
        var lastSignificantKind: RambleTokenKind?
        var removedLeadingWordInSentence = false

        for i in tokens.indices {
            let status = tokens[i].status
            if status == .removedFiller || status == .removedFalseStart {
                if tokens[i].kind.isSpokenWord && lastSignificantKind == nil {
                    removedLeadingWordInSentence = true
                }
                continue
            }

            switch tokens[i].kind {
            case .whitespace:
                continue
            case .punctuation(let punct):
                if punct == .comma || punct == .dash || punct == .colonSemi {
                    if lastSignificantKind == nil {
                        tokens[i].status = .removedFiller
                        continue
                    }
                    if case .punctuation(let prevPunct) = lastSignificantKind,
                       prevPunct == .comma || prevPunct == .dash || prevPunct == .terminal {
                        tokens[i].status = .removedFiller
                        continue
                    }
                }
                if punct == .terminal {
                    lastSignificantKind = nil
                    removedLeadingWordInSentence = false
                    continue
                }
                lastSignificantKind = tokens[i].kind
            case .cue:
                lastSignificantKind = nil
                removedLeadingWordInSentence = false
            case .word(_, _, _, let isCJK, let isNumeric, _):
                if lastSignificantKind == nil && removedLeadingWordInSentence && !isCJK && !isNumeric {
                    let current = tokens[i].replacement ?? tokens[i].raw
                    if let first = current.first,
                       first.isLowercase,
                       !current.dropFirst().contains(where: \.isUppercase) {
                        var capitalized = String(first).uppercased()
                        capitalized.append(contentsOf: current.dropFirst())
                        tokens[i].status = .normalized
                        tokens[i].replacement = capitalized
                    }
                }
                lastSignificantKind = tokens[i].kind
                removedLeadingWordInSentence = false
            case .symbol:
                lastSignificantKind = tokens[i].kind
            }
        }
    }

    // MARK: Lossless Diff Builder

    private static func buildLosslessDiffSegments(from tokens: [RambleToken]) -> [RambleRawSegment] {
        var merged: [RambleRawSegment] = []
        merged.reserveCapacity(tokens.count / 2 + 1)

        var bufferText = ""
        var bufferStatus: RambleTokenStatus?

        func flushBuffer() {
            guard !bufferText.isEmpty, let status = bufferStatus else { return }
            merged.append(
                RambleRawSegment(
                    id: merged.count,
                    text: bufferText,
                    status: status,
                    replacement: nil
                )
            )
            bufferText = ""
            bufferStatus = nil
        }

        for token in tokens {
            if let replacement = token.replacement {
                flushBuffer()
                merged.append(
                    RambleRawSegment(
                        id: merged.count,
                        text: token.raw,
                        status: token.status,
                        replacement: replacement
                    )
                )
            } else if bufferStatus == token.status {
                bufferText.append(token.raw)
            } else {
                flushBuffer()
                bufferStatus = token.status
                bufferText = token.raw
            }
        }
        flushBuffer()
        return merged
    }

    // MARK: Stages 3 & 4 — Knuth-Plass DP Line Breaking & Stage Cues

    private nonisolated struct WrapUnit: Sendable {
        let text: String
        let spokenWeight: Double
        let isCJK: Bool
        let isStandaloneCue: Bool
        let endsSentence: Bool
        let endsClausePunct: Bool
        let startsWithPivot: Bool
        let endsWithDanglingHead: Bool
        let isTransitionStarter: Bool
        let precedesParagraphBreak: Bool
    }

    private static func formatTeleprompterScript(
        from tokens: [RambleToken],
        options: RambleCleanupOptions
    ) -> (text: String, cuesInserted: Int, lineCount: Int) {
        // Reconstruct surviving pieces into paragraph blocks
        let surviving = tokens.filter { $0.status == .kept || $0.status == .normalized }
        guard surviving.contains(where: { $0.kind.isSpokenWord || $0.kind.isValidCue }) else {
            return ("", 0, 0)
        }

        // Determine script ratio (CJK vs space-delimited)
        var cjkScalars = 0
        var totalAlphaCJKScalars = 0
        var spokenWordCount = 0
        for token in surviving {
            if case .word(_, _, _, let isCJK, _, _) = token.kind {
                spokenWordCount += 1
                let str = token.replacement ?? token.raw
                for scalar in str.unicodeScalars {
                    if scalar.isPromptCJK || (scalar.value >= 0x0E00 && scalar.value <= 0x0E7F) {
                        cjkScalars += 1
                        totalAlphaCJKScalars += 1
                    } else if CharacterSet.letters.contains(scalar) {
                        totalAlphaCJKScalars += 1
                    }
                }
            }
        }
        let isCJKMode = totalAlphaCJKScalars > 0 && (Double(cjkScalars) / Double(totalAlphaCJKScalars)) >= 0.30

        // If line breaking is disabled, reconstruct cleanly preserving original paragraph breaks
        if !options.breakIntoTeleprompterLines {
            let plain = reconstructPlainText(from: surviving, isCJKMode: isCJKMode)
            let (withCues, cuesAdded) = applyStageCuesIfNeeded(
                paragraphs: plain.components(separatedBy: "\n\n").filter { !$0.isEmpty },
                spokenWordCount: spokenWordCount,
                options: options
            )
            let finalText = withCues.joined(separator: "\n\n")
            let lines = finalText.components(separatedBy: .newlines).filter { !$0.isEmpty }.count
            return (finalText, cuesAdded, lines)
        }

        // Split surviving stream into explicit user paragraph groups (honoring \n\n and standalone cues)
        let atomicUnits = buildAtomicWrapUnits(from: surviving, isCJKMode: isCJKMode)
        guard !atomicUnits.isEmpty else { return ("", 0, 0) }

        var rawParagraphGroups: [[WrapUnit]] = []
        var currentGroup: [WrapUnit] = []
        for unit in atomicUnits {
            if unit.isStandaloneCue {
                if !currentGroup.isEmpty {
                    rawParagraphGroups.append(currentGroup)
                    currentGroup = []
                }
                rawParagraphGroups.append([unit])
                continue
            }
            currentGroup.append(unit)
            if unit.precedesParagraphBreak {
                rawParagraphGroups.append(currentGroup)
                currentGroup = []
            }
        }
        if !currentGroup.isEmpty {
            rawParagraphGroups.append(currentGroup)
        }

        // Wrap each group via Knuth-Plass DP and partition long runs into breathable 2-3 line paragraphs
        var paragraphs: [String] = []
        for group in rawParagraphGroups {
            if group.count == 1 && group[0].isStandaloneCue {
                paragraphs.append(group[0].text)
                continue
            }
            let wrappedLines = wrapUnitsWithDP(group, isCJKMode: isCJKMode, options: options)
            let grouped = groupLinesIntoBreathableParagraphs(wrappedLines, isCJKMode: isCJKMode, options: options)
            paragraphs.append(contentsOf: grouped)
        }

        let (finalParagraphs, cuesInserted) = applyStageCuesIfNeeded(
            paragraphs: paragraphs,
            spokenWordCount: spokenWordCount,
            options: options
        )
        let finalText = finalParagraphs.joined(separator: "\n\n")
        let lineCount = finalText.components(separatedBy: .newlines).filter { !$0.isEmpty }.count
        return (finalText, cuesInserted, lineCount)
    }

    private static func buildAtomicWrapUnits(
        from surviving: [RambleToken],
        isCJKMode: Bool
    ) -> [WrapUnit] {
        let openingPunct: Set<String> = ["“", "‘", "(", "「", "『", "（", "【", "《"]
        let closingPunct: Set<String> = [
            ".", ",", "!", "?", ";", ":", "…", "...", "—", "–", "-",
            "\"", "”", "’", ")", "。", "、", "，", "！", "？", "；", "：",
            "」", "』", "）", "】", "》", "،", "؛", "؟", "।"
        ]
        let pivotStarters: Set<String> = [
            "and", "but", "or", "so", "because", "however", "instead",
            "which", "while", "when", "that", "first", "second", "third", "finally", "next"
        ]
        let danglingHeadEnds: Set<String> = [
            "the", "a", "an", "to", "of", "in", "on", "at", "for", "with",
            "my", "your", "our", "his", "her", "their", "this", "that",
            "not", "don't", "very", "really"
        ]
        let transitionStarters: Set<String> = [
            "first", "second", "third", "next", "now", "finally", "here's", "but", "however"
        ]

        var units: [WrapUnit] = []
        var pendingPrefix = ""

        var i = 0
        while i < surviving.count {
            let token = surviving[i]
            let text = token.replacement ?? token.raw

            if case .whitespace(_, let isParagraphBreak) = token.kind {
                if isParagraphBreak, let lastIdx = units.indices.last {
                    let prev = units[lastIdx]
                    units[lastIdx] = WrapUnit(
                        text: prev.text,
                        spokenWeight: prev.spokenWeight,
                        isCJK: prev.isCJK,
                        isStandaloneCue: prev.isStandaloneCue,
                        endsSentence: prev.endsSentence,
                        endsClausePunct: prev.endsClausePunct,
                        startsWithPivot: prev.startsWithPivot,
                        endsWithDanglingHead: prev.endsWithDanglingHead,
                        isTransitionStarter: prev.isTransitionStarter,
                        precedesParagraphBreak: true
                    )
                }
                i += 1
                continue
            }

            if token.kind.isValidCue {
                if !pendingPrefix.isEmpty {
                    pendingPrefix = ""
                }
                let standalone = isStandaloneCueToken(in: surviving, at: i)
                units.append(
                    WrapUnit(
                        text: text,
                        spokenWeight: 0,
                        isCJK: false,
                        isStandaloneCue: standalone,
                        endsSentence: false,
                        endsClausePunct: false,
                        startsWithPivot: false,
                        endsWithDanglingHead: false,
                        isTransitionStarter: false,
                        precedesParagraphBreak: false
                    )
                )
                i += 1
                continue
            }

            if case .punctuation(let p) = token.kind {
                if p == .openQuote || p == .openParen || openingPunct.contains(text) {
                    pendingPrefix.append(text)
                } else if !units.isEmpty && (closingPunct.contains(text) || p == .terminal || p == .comma || p == .colonSemi || p == .closeQuote || p == .closeParen) {
                    let prev = units.removeLast()
                    let sep = (p == .dash && !isCJKMode && !prev.text.hasSuffix(" ")) ? " " : ""
                    let combined = prev.text + sep + text
                    units.append(
                        WrapUnit(
                            text: combined,
                            spokenWeight: prev.spokenWeight,
                            isCJK: prev.isCJK,
                            isStandaloneCue: prev.isStandaloneCue,
                            endsSentence: prev.endsSentence || p == .terminal,
                            endsClausePunct: prev.endsClausePunct || p == .comma || p == .colonSemi || p == .dash,
                            startsWithPivot: prev.startsWithPivot,
                            endsWithDanglingHead: false,
                            isTransitionStarter: prev.isTransitionStarter,
                            precedesParagraphBreak: prev.precedesParagraphBreak
                        )
                    )
                } else {
                    pendingPrefix.append(text)
                }
                i += 1
                continue
            }

            if case .symbol = token.kind {
                if !units.isEmpty {
                    let prev = units.removeLast()
                    let joiner = isCJKMode ? "" : " "
                    units.append(
                        WrapUnit(
                            text: prev.text + joiner + text,
                            spokenWeight: prev.spokenWeight,
                            isCJK: prev.isCJK,
                            isStandaloneCue: prev.isStandaloneCue,
                            endsSentence: prev.endsSentence,
                            endsClausePunct: prev.endsClausePunct,
                            startsWithPivot: prev.startsWithPivot,
                            endsWithDanglingHead: prev.endsWithDanglingHead,
                            isTransitionStarter: prev.isTransitionStarter,
                            precedesParagraphBreak: prev.precedesParagraphBreak
                        )
                    )
                } else {
                    pendingPrefix.append(text)
                }
                i += 1
                continue
            }

            if case .word(let norm, _, _, let isCJK, _, _) = token.kind {
                let fullText = pendingPrefix + text
                pendingPrefix = ""
                let weight: Double
                if isCJKMode {
                    weight = isCJK ? Double(max(1, text.count)) : 2.5
                } else {
                    weight = 1.0
                }
                units.append(
                    WrapUnit(
                        text: fullText,
                        spokenWeight: weight,
                        isCJK: isCJK,
                        isStandaloneCue: false,
                        endsSentence: false,
                        endsClausePunct: false,
                        startsWithPivot: pivotStarters.contains(norm),
                        endsWithDanglingHead: danglingHeadEnds.contains(norm),
                        isTransitionStarter: transitionStarters.contains(norm),
                        precedesParagraphBreak: false
                    )
                )
            }
            i += 1
        }

        // Never drop trailing punctuation/quotes stored in pendingPrefix at EOF.
        if !pendingPrefix.isEmpty, let last = units.popLast() {
            units.append(
                WrapUnit(
                    text: last.text + pendingPrefix,
                    spokenWeight: last.spokenWeight,
                    isCJK: last.isCJK,
                    isStandaloneCue: last.isStandaloneCue,
                    endsSentence: last.endsSentence,
                    endsClausePunct: last.endsClausePunct,
                    startsWithPivot: last.startsWithPivot,
                    endsWithDanglingHead: last.endsWithDanglingHead,
                    isTransitionStarter: last.isTransitionStarter,
                    precedesParagraphBreak: last.precedesParagraphBreak
                )
            )
        }

        return units
    }

    private static func isStandaloneCueToken(in surviving: [RambleToken], at index: Int) -> Bool {
        let prevHasNewline: Bool = {
            if index == 0 { return true }
            if case .whitespace(let hasNewline, _) = surviving[index - 1].kind { return hasNewline }
            return false
        }()
        let nextHasNewline: Bool = {
            if index + 1 >= surviving.count { return true }
            if case .whitespace(let hasNewline, _) = surviving[index + 1].kind { return hasNewline }
            return false
        }()
        return prevHasNewline && nextHasNewline
    }

    private nonisolated struct WrappedLine: Sendable {
        let text: String
        let spokenWeight: Double
        let endsSentence: Bool
        let startsTransition: Bool
    }

    private static func wrapUnitsWithDP(
        _ units: [WrapUnit],
        isCJKMode: Bool,
        options: RambleCleanupOptions
    ) -> [WrappedLine] {
        let n = units.count
        guard n > 0 else { return [] }

        let minW: Double = isCJKMode ? 24.0 : Double(options.targetWordsPerLineRange.lowerBound)
        let maxW: Double = isCJKMode ? 36.0 : Double(options.targetWordsPerLineRange.upperBound)
        let centerW: Double = (minW + maxW) / 2.0
        let hardMaxW: Double = isCJKMode ? 40.0 : Double(options.targetWordsPerLineRange.upperBound + 2)

        var prefixWeight = Array(repeating: 0.0, count: n + 1)
        for idx in 0..<n {
            prefixWeight[idx + 1] = prefixWeight[idx] + units[idx].spokenWeight
        }
        let totalWeight = prefixWeight[n]

        // If the entire group already fits cleanly within maxW, keep as a single line
        if totalWeight <= maxW {
            let lineText = joinWrapUnits(units[0..<n], isCJKMode: isCJKMode)
            return [
                WrappedLine(
                    text: lineText,
                    spokenWeight: totalWeight,
                    endsSentence: units.last?.endsSentence ?? false,
                    startsTransition: units.first?.isTransitionStarter ?? false
                )
            ]
        }

        // Target balanced line weight based on minimum line count so 17w -> 9+8 and 33w -> 11+11+11.
        let estimatedLines = max(2.0, ceil(totalWeight / maxW))
        let balancedTargetW = min(maxW, max(isCJKMode ? 14.0 : 6.0, totalWeight / estimatedLines))

        let inf = Double.greatestFiniteMagnitude / 4.0
        var dp = Array(repeating: inf, count: n + 1)
        var prevBreak = Array(repeating: 0, count: n + 1)
        dp[0] = 0

        for k in 1...n {
            var j = k - 1
            while j >= 0 {
                let w = prefixWeight[k] - prefixWeight[j]
                if w > hardMaxW && j < k - 1 {
                    break
                }
                if dp[j] < inf {
                    var cost = 0.0
                    let isFinal = (k == n)
                    let lastUnit = units[k - 1]
                    let balanceDelta = w - balancedTargetW

                    if w >= minW && w <= maxW {
                        // Quadratic raggedness prefers evenly balanced lines (11+11+11 over 13+13+7).
                        cost += (balanceDelta * balanceDelta) * 3.0 + abs(w - centerW) * 0.5
                    } else if w < minW {
                        if isFinal {
                            if totalWeight > 3.5 {
                                if w <= 1.5 {
                                    cost += 160.0
                                } else if w <= 2.5 {
                                    cost += 90.0
                                } else if w <= 3.5 {
                                    cost += 35.0
                                } else {
                                    let deficit = minW - w
                                    cost += (balanceDelta * balanceDelta) * 3.0 + (deficit * deficit) * 1.5
                                }
                            }
                        } else if lastUnit.endsSentence && w >= (isCJKMode ? 12.0 : 5.0) {
                            cost += 5.0
                        } else {
                            let deficit = minW - w
                            cost += (balanceDelta * balanceDelta) * 3.0 + (deficit * deficit) * 2.5
                        }
                    } else {
                        let excess = w - maxW
                        cost += excess * excess * 40.0
                    }

                    if !isFinal {
                        if lastUnit.endsSentence {
                            cost -= 30.0
                        } else if lastUnit.endsClausePunct {
                            cost -= 18.0
                        }
                        if units[k].startsWithPivot {
                            cost -= 10.0
                        }
                        if lastUnit.endsWithDanglingHead {
                            cost += 45.0
                        }
                    }

                    let candidate = dp[j] + cost
                    if candidate < dp[k] {
                        dp[k] = candidate
                        prevBreak[k] = j
                    }
                }
                j -= 1
            }
        }

        // Reconstruct lines backward
        var ranges: [Range<Int>] = []
        var cursor = n
        while cursor > 0 {
            let start = prevBreak[cursor]
            ranges.append(start..<cursor)
            cursor = start
        }
        ranges.reverse()

        return ranges.map { range in
            WrappedLine(
                text: joinWrapUnits(units[range], isCJKMode: isCJKMode),
                spokenWeight: prefixWeight[range.upperBound] - prefixWeight[range.lowerBound],
                endsSentence: units[range.upperBound - 1].endsSentence,
                startsTransition: units[range.lowerBound].isTransitionStarter
            )
        }
    }

    private static func joinWrapUnits(_ slice: ArraySlice<WrapUnit>, isCJKMode: Bool) -> String {
        var result = ""
        var prevWasCJK = false
        for unit in slice {
            if !result.isEmpty {
                let needsSpace = !(isCJKMode && prevWasCJK && unit.isCJK)
                if needsSpace {
                    result.append(" ")
                }
            }
            result.append(unit.text)
            prevWasCJK = unit.isCJK
        }
        return result
    }

    private static func groupLinesIntoBreathableParagraphs(
        _ lines: [WrappedLine],
        isCJKMode: Bool,
        options: RambleCleanupOptions
    ) -> [String] {
        guard !lines.isEmpty else { return [] }
        let targetParagraphWeight: Double = isCJKMode ? 85.0 : 34.0
        let maxLinesPerParagraph = 3

        var paragraphs: [String] = []
        var currentLines: [String] = []
        var currentWeight = 0.0

        for (index, line) in lines.enumerated() {
            let shouldBreakBefore = !currentLines.isEmpty
                && options.isEnglishLocale
                && line.startsTransition
                && currentWeight >= (isCJKMode ? 45.0 : 18.0)

            if shouldBreakBefore {
                paragraphs.append(currentLines.joined(separator: "\n"))
                currentLines = []
                currentWeight = 0
            }

            currentLines.append(line.text)
            currentWeight += line.spokenWeight

            let isLast = (index == lines.count - 1)
            let reachedLimit = currentLines.count >= maxLinesPerParagraph
                || (currentWeight >= targetParagraphWeight && (line.endsSentence || currentLines.count >= 2))

            if !isLast && reachedLimit {
                paragraphs.append(currentLines.joined(separator: "\n"))
                currentLines = []
                currentWeight = 0
            }
        }

        if !currentLines.isEmpty {
            paragraphs.append(currentLines.joined(separator: "\n"))
        }
        return paragraphs
    }

    private static func applyStageCuesIfNeeded(
        paragraphs: [String],
        spokenWordCount: Int,
        options: RambleCleanupOptions
    ) -> ([String], Int) {
        let nonEmpty = paragraphs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard options.insertStageCues, spokenWordCount > 0, !nonEmpty.isEmpty else {
            return (nonEmpty, 0)
        }

        var result: [String] = []
        var cuesInserted = 0

        // 1. Prepend [hook] above paragraph 1 only when >= 8 spoken words and not already starting with a cue
        let startsWithCue = nonEmpty[0].hasPrefix("[") && nonEmpty[0].contains("]")
        if spokenWordCount >= 8 && !startsWithCue {
            result.append("[hook]\n\(nonEmpty[0])")
            cuesInserted += 1
        } else {
            result.append(nonEmpty[0])
        }

        guard nonEmpty.count >= 2 else {
            return (result, cuesInserted)
        }

        // 2. Insert [pause] only when >= 2 paragraphs and >= 30 spoken words, sensibly capped
        let maxPauseCues = spokenWordCount >= 30 ? min(nonEmpty.count - 1, max(2, nonEmpty.count / 2)) : 0
        var pausesAdded = 0
        let transitionPrefixes = ["first", "second", "third", "next", "now", "finally", "here's", "the key", "but", "however"]

        for idx in 1..<nonEmpty.count {
            let paragraph = nonEmpty[idx]
            let alreadyCue = paragraph.hasPrefix("[") && paragraph.contains("]")
            if !alreadyCue && pausesAdded < maxPauseCues {
                let lower = paragraph.lowercased()
                let isTransition = options.isEnglishLocale
                    && transitionPrefixes.contains(where: { lower.hasPrefix($0) })
                let isPeriodicBreath = (idx == 2) || (idx > 2 && idx.isMultiple(of: 2))
                if isTransition || isPeriodicBreath {
                    result.append("[pause]\n\(paragraph)")
                    cuesInserted += 1
                    pausesAdded += 1
                    continue
                }
            }
            result.append(paragraph)
        }

        return (result, cuesInserted)
    }

    private static func reconstructPlainText(from surviving: [RambleToken], isCJKMode: Bool) -> String {
        var output = ""
        for idx in surviving.indices {
            let token = surviving[idx]
            let text = token.replacement ?? token.raw
            if case .whitespace(_, let isParagraphBreak) = token.kind {
                if isParagraphBreak {
                    if !output.hasSuffix("\n\n") && !output.isEmpty {
                        output = output.trimmingCharacters(in: .whitespaces)
                        output.append("\n\n")
                    }
                } else if !output.isEmpty && !output.hasSuffix(" ") && !output.hasSuffix("\n") {
                    if !isCJKMode {
                        output.append(" ")
                    } else if let prevScalar = output.unicodeScalars.last,
                              idx + 1 < surviving.count,
                              let nextScalar = (surviving[idx + 1].replacement ?? surviving[idx + 1].raw).unicodeScalars.first,
                              !prevScalar.isPromptCJK && !nextScalar.isPromptCJK,
                              CharacterSet.alphanumerics.contains(prevScalar),
                              CharacterSet.alphanumerics.contains(nextScalar) {
                        output.append(" ")
                    }
                }
                continue
            }
            output.append(text)
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Token Bridge & Context Helpers

    private nonisolated struct BridgeInfo: Sendable {
        let hasComma: Bool
        let hasDash: Bool
        let hasTerminal: Bool
        let hasCue: Bool
        let hasParagraphBreak: Bool
        let hasRemovedFiller: Bool
    }

    private static func analyzeBridge(_ tokens: [RambleToken], from leftIdx: Int, to rightIdx: Int) -> BridgeInfo {
        guard leftIdx + 1 < rightIdx else {
            return BridgeInfo(
                hasComma: false,
                hasDash: false,
                hasTerminal: false,
                hasCue: false,
                hasParagraphBreak: false,
                hasRemovedFiller: false
            )
        }
        var hasComma = false
        var hasDash = false
        var hasTerminal = false
        var hasCue = false
        var hasParagraphBreak = false
        var hasRemovedFiller = false

        for idx in (leftIdx + 1)..<rightIdx {
            if tokens[idx].status == .removedFiller {
                hasRemovedFiller = true
            }
            switch tokens[idx].kind {
            case .punctuation(.comma): hasComma = true
            case .punctuation(.dash): hasDash = true
            case .punctuation(.terminal): hasTerminal = true
            case .cue(let isArtifact) where !isArtifact: hasCue = true
            case .whitespace(_, true): hasParagraphBreak = true
            default: break
            }
        }
        return BridgeInfo(
            hasComma: hasComma,
            hasDash: hasDash,
            hasTerminal: hasTerminal,
            hasCue: hasCue,
            hasParagraphBreak: hasParagraphBreak,
            hasRemovedFiller: hasRemovedFiller
        )
    }

    private static func crossesSentenceOrCue(_ tokens: [RambleToken], from leftIdx: Int, to rightIdx: Int) -> Bool {
        guard leftIdx < rightIdx else { return false }
        for idx in (leftIdx + 1)..<rightIdx {
            switch tokens[idx].kind {
            case .punctuation(.terminal): return true
            case .cue(let isArtifact) where !isArtifact: return true
            case .whitespace(_, true): return true
            default: break
            }
        }
        return false
    }

    private static func hasExplicitBreakPunctuation(_ tokens: [RambleToken], from leftIdx: Int, to rightIdx: Int) -> Bool {
        let bridge = analyzeBridge(tokens, from: leftIdx, to: rightIdx)
        return bridge.hasDash || bridge.hasComma || bridge.hasRemovedFiller
    }

    private static func endsWithExclamation(_ tokens: [RambleToken], after idx: Int) -> Bool {
        var cursor = idx + 1
        while cursor < tokens.count {
            if tokens[cursor].kind.isWhitespace {
                cursor += 1
                continue
            }
            return tokens[cursor].raw == "!" || tokens[cursor].raw == "！"
        }
        return false
    }

    private static func normalizedWord(at idx: Int, in tokens: [RambleToken]) -> String? {
        if case .word(let norm, _, _, _, _, _) = tokens[idx].kind {
            return norm
        }
        return nil
    }

    private static func previousSpokenNormalized(
        _ tokens: [RambleToken],
        beforeWordIndexPos pos: Int,
        wordIndices: [Int]
    ) -> String? {
        var p = pos - 1
        while p >= 0 {
            let idx = wordIndices[p]
            if crossesSentenceOrCue(tokens, from: idx, to: wordIndices[pos]) { return nil }
            if tokens[idx].status == .kept {
                return normalizedWord(at: idx, in: tokens)
            }
            p -= 1
        }
        return nil
    }

    private static func nextSpokenNormalized(
        _ tokens: [RambleToken],
        afterWordIndexPos pos: Int,
        wordIndices: [Int]
    ) -> String? {
        var p = pos + 1
        while p < wordIndices.count {
            let idx = wordIndices[p]
            if crossesSentenceOrCue(tokens, from: wordIndices[pos], to: idx) { return nil }
            if tokens[idx].status == .kept {
                return normalizedWord(at: idx, in: tokens)
            }
            p += 1
        }
        return nil
    }

    private static func upcomingSpokenNormalized(
        _ tokens: [RambleToken],
        afterWordIndexPos pos: Int,
        wordIndices: [Int],
        limit: Int
    ) -> [String] {
        var results: [String] = []
        var p = pos + 1
        while p < wordIndices.count && results.count < limit {
            let idx = wordIndices[p]
            if crossesSentenceOrCue(tokens, from: wordIndices[pos], to: idx) { break }
            if tokens[idx].status == .kept, let norm = normalizedWord(at: idx, in: tokens) {
                results.append(norm)
            }
            p += 1
        }
        return results
    }

    private static func isAtClauseStart(_ tokens: [RambleToken], before idx: Int) -> Bool {
        var cursor = idx - 1
        while cursor >= 0 {
            if tokens[cursor].status == .removedFiller || tokens[cursor].status == .removedFalseStart {
                cursor -= 1
                continue
            }
            switch tokens[cursor].kind {
            case .whitespace:
                cursor -= 1
            case .punctuation(.terminal), .punctuation(.dash), .punctuation(.colonSemi), .cue:
                return true
            default:
                return false
            }
        }
        return true
    }

    private static func isAtClauseEnd(_ tokens: [RambleToken], after idx: Int) -> Bool {
        var cursor = idx + 1
        while cursor < tokens.count {
            if tokens[cursor].status == .removedFiller || tokens[cursor].status == .removedFalseStart {
                cursor += 1
                continue
            }
            switch tokens[cursor].kind {
            case .whitespace:
                cursor += 1
            case .punctuation(.terminal), .punctuation(.dash), .punctuation(.colonSemi), .cue:
                return true
            default:
                return false
            }
        }
        return true
    }

    private static func hasImmediatePauseBefore(_ tokens: [RambleToken], before idx: Int) -> Bool {
        var cursor = idx - 1
        while cursor >= 0 {
            if tokens[cursor].status == .removedFiller { return true }
            switch tokens[cursor].kind {
            case .whitespace:
                cursor -= 1
            case .punctuation(.comma), .punctuation(.dash), .punctuation(.terminal), .punctuation(.colonSemi):
                return true
            default:
                return false
            }
        }
        return true
    }

    private static func hasImmediatePauseAfter(_ tokens: [RambleToken], after idx: Int) -> Bool {
        var cursor = idx + 1
        while cursor < tokens.count {
            if tokens[cursor].status == .removedFiller { return true }
            switch tokens[cursor].kind {
            case .whitespace:
                cursor += 1
            case .punctuation(.comma), .punctuation(.dash), .punctuation(.terminal), .punctuation(.colonSemi):
                return true
            default:
                return false
            }
        }
        return true
    }

    private static func isPauseDelimitedPhrase(_ tokens: [RambleToken], startIdx: Int, endIdx: Int) -> Bool {
        let beforePause = hasImmediatePauseBefore(tokens, before: startIdx)
        let afterPause = hasImmediatePauseAfter(tokens, after: endIdx)
        if beforePause && afterPause { return true }
        if isAtClauseStart(tokens, before: startIdx) && afterPause { return true }
        if beforePause && isAtClauseEnd(tokens, after: endIdx) { return true }
        return isAdjacentToRemovedFiller(tokens, around: startIdx) || isAdjacentToRemovedFiller(tokens, around: endIdx)
    }

    private static func isStrictlyParenthetical(_ tokens: [RambleToken], startIdx: Int, endIdx: Int) -> Bool {
        var leftHasPause = false
        var cursor = startIdx - 1
        while cursor >= 0 {
            if tokens[cursor].kind.isWhitespace { cursor -= 1; continue }
            if case .punctuation(let p) = tokens[cursor].kind, p == .comma || p == .dash {
                leftHasPause = true
            }
            break
        }
        var rightHasPause = false
        cursor = endIdx + 1
        while cursor < tokens.count {
            if tokens[cursor].kind.isWhitespace { cursor += 1; continue }
            if case .punctuation(let p) = tokens[cursor].kind, p == .comma || p == .dash {
                rightHasPause = true
            }
            break
        }
        return leftHasPause && rightHasPause
    }

    private static func isAdjacentToRemovedFiller(_ tokens: [RambleToken], around idx: Int) -> Bool {
        var cursor = idx - 1
        while cursor >= 0 {
            if tokens[cursor].status == .removedFiller { return true }
            if tokens[cursor].kind.isWhitespace || tokens[cursor].kind == .punctuation(.comma) {
                cursor -= 1
                continue
            }
            break
        }
        cursor = idx + 1
        while cursor < tokens.count {
            if tokens[cursor].status == .removedFiller { return true }
            if tokens[cursor].kind.isWhitespace || tokens[cursor].kind == .punctuation(.comma) {
                cursor += 1
                continue
            }
            break
        }
        return false
    }

    private static func isImmediatelyPrecededByNumeric(_ tokens: [RambleToken], before idx: Int) -> Bool {
        var cursor = idx - 1
        while cursor >= 0 {
            if tokens[cursor].kind.isWhitespace { cursor -= 1; continue }
            if case .word(_, _, _, _, let isNumeric, _) = tokens[cursor].kind {
                return isNumeric
            }
            return false
        }
        return false
    }

    private static func absorbSurroundingFillerPunctuation(_ tokens: inout [RambleToken], startIdx: Int, endIdx: Int) {
        // Absorb a paired comma/dash directly after the filler, plus redundant space so words don't double-space.
        var after = endIdx + 1
        if after < tokens.count, case .punctuation(let p) = tokens[after].kind, p == .comma || p == .dash {
            tokens[after].status = .removedFiller
            after += 1
        }
        if after < tokens.count, case .whitespace(false, false) = tokens[after].kind {
            // If there is also a whitespace before startIdx (or startIdx is at start), mark trailing space removed
            if startIdx == 0 {
                tokens[after].status = .removedFiller
            } else if case .whitespace = tokens[startIdx - 1].kind {
                tokens[after].status = .removedFiller
            }
        }
        // Absorb a preceding comma if we didn't remove a trailing comma and there's no terminal after
        var before = startIdx - 1
        while before >= 0 && tokens[before].kind.isWhitespace {
            before -= 1
        }
        if before >= 0, case .punctuation(.comma) = tokens[before].kind {
            if after < tokens.count, case .punctuation(.terminal) = tokens[after].kind {
                tokens[before].status = .removedFiller
                if startIdx - 1 > before, case .whitespace(false, false) = tokens[startIdx - 1].kind {
                    tokens[startIdx - 1].status = .removedFiller
                }
            }
        }
    }

    private static func absorbAdjacentCommaOrSpace(_ tokens: inout [RambleToken], around idx: Int) {
        absorbSurroundingFillerPunctuation(&tokens, startIdx: idx, endIdx: idx)
    }

    private static func absorbTrailingRepairPunctuation(_ tokens: inout [RambleToken], after idx: Int) {
        var cursor = idx + 1
        while cursor < tokens.count {
            if case .punctuation(let p) = tokens[cursor].kind, p == .comma || p == .dash {
                tokens[cursor].status = .removedFalseStart
                cursor += 1
                continue
            }
            if case .whitespace(false, false) = tokens[cursor].kind {
                tokens[cursor].status = .removedFalseStart
                cursor += 1
                break
            }
            break
        }
    }

    // MARK: Character & String Helpers

    private static func isCJKOrThaiCharacter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        return scalar.isPromptCJK || (scalar.value >= 0x0E00 && scalar.value <= 0x0E7F)
    }

    private static func isEmojiKeycap(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { $0.value == 0x20E3 }
    }

    private static func isWordStart(_ ch: Character) -> Bool {
        !isEmojiKeycap(ch) && !isCJKOrThaiCharacter(ch) && (ch.isLetter || ch.isNumber)
    }

    private static func isWordBodyCharacter(_ ch: Character) -> Bool {
        !isEmojiKeycap(ch) && !isCJKOrThaiCharacter(ch) && (ch.isLetter || ch.isNumber)
    }

    private static func classifyPunctuation(_ ch: Character) -> RamblePunctKind? {
        switch ch {
        case ".", "!", "?", "。", "！", "？", "؟", "।":
            return .terminal
        case ",", "、", "，", "،":
            return .comma
        case ";", ":", "；", "：", "؛":
            return .colonSemi
        case "—", "–", "…", "-":
            return .dash
        case "“", "‘", "「", "『", "《", "【":
            return .openQuote
        case "”", "’", "」", "』", "》", "】":
            return .closeQuote
        case "\"", "'":
            return .openQuote
        case "(", "（":
            return .openParen
        case ")", "）":
            return .closeParen
        default:
            return nil
        }
    }

    private static let knownAbbreviations: Set<String> = [
        "dr.", "mr.", "mrs.", "ms.", "prof.", "jr.", "sr.", "st.",
        "vs.", "etc.", "fig.", "no.", "vol.", "approx.",
        "u.s.", "u.k.", "e.g.", "i.e.", "a.m.", "p.m.", "ph.d."
    ]

    private static func stripBracketCues(from text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == "[" {
                if let closeIdx = text[text.index(after: idx)..<text.endIndex].firstIndex(of: "]") {
                    idx = text.index(after: closeIdx)
                    continue
                }
            }
            result.append(text[idx])
            idx = text.index(after: idx)
        }
        return result
    }

    private static func stripMarkdownLinks(in line: String) -> String {
        var output = ""
        var index = line.startIndex
        let end = line.endIndex
        while index < end {
            if line[index] == "[",
               let closeBracket = line[index..<end].firstIndex(of: "]") {
                let afterBracket = line.index(after: closeBracket)
                if afterBracket < end && line[afterBracket] == "(",
                   let closeParen = line[afterBracket..<end].firstIndex(of: ")") {
                    let urlPart = String(line[line.index(after: afterBracket)..<closeParen])
                    if urlPart.hasPrefix("http://") || urlPart.hasPrefix("https://") || urlPart.hasPrefix("/") {
                        let label = String(line[line.index(after: index)..<closeBracket])
                        output.append(label)
                        index = line.index(after: closeParen)
                        continue
                    }
                }
            }
            output.append(line[index])
            index = line.index(after: index)
        }
        return output
    }

    private static func replaceCaseInsensitiveWholePhrase(
        in text: String,
        phrase: String,
        replacement: String
    ) -> String {
        guard !phrase.isEmpty else { return text }
        let phraseStartsWord = phrase.first.map { $0.isLetter || $0.isNumber } ?? false
        let phraseEndsWord = phrase.last.map { $0.isLetter || $0.isNumber } ?? false
        var result = text
        var searchStart = result.startIndex

        while searchStart < result.endIndex,
              let range = result.range(of: phrase, options: [.caseInsensitive], range: searchStart..<result.endIndex) {
            let beforeOK: Bool = {
                guard phraseStartsWord, range.lowerBound > result.startIndex else { return true }
                let prev = result[result.index(before: range.lowerBound)]
                return !prev.isLetter && !prev.isNumber
            }()
            let afterOK: Bool = {
                guard phraseEndsWord, range.upperBound < result.endIndex else { return true }
                let next = result[range.upperBound]
                return !next.isLetter && !next.isNumber
            }()

            if beforeOK && afterOK {
                let matchedFirstWasUpper = result[range.lowerBound..<range.upperBound].first?.isUppercase == true
                var effectiveReplacement = replacement
                if matchedFirstWasUpper,
                   let firstRep = effectiveReplacement.first,
                   firstRep.isLowercase {
                    effectiveReplacement = String(firstRep).uppercased() + effectiveReplacement.dropFirst()
                }
                result.replaceSubrange(range, with: effectiveReplacement)
                let afterInsert = result.index(range.lowerBound, offsetBy: effectiveReplacement.count, limitedBy: result.endIndex) ?? result.endIndex
                // If an uppercase leading adverb like "Basically, " was stripped completely, capitalize the next letter.
                if effectiveReplacement.isEmpty && matchedFirstWasUpper && afterInsert < result.endIndex {
                    let nextCh = result[afterInsert]
                    if nextCh.isLowercase {
                        let nextEnd = result.index(after: afterInsert)
                        result.replaceSubrange(afterInsert..<nextEnd, with: String(nextCh).uppercased())
                    }
                }
                searchStart = afterInsert
            } else {
                searchStart = range.upperBound
            }
        }
        return result
    }

    private static func stripSafeHedgeAdverbs(in text: String) -> String {
        let forbiddenFollowers: Set<String> = ["a", "an", "the", "lens", "thing", "stuff", "person", "video", "camera", "rig", "script"]
        var working = text
        for hedge in ["kind of ", "sort of "] {
            var searchStart = working.startIndex
            while searchStart < working.endIndex,
                  let range = working.range(of: hedge, options: [.caseInsensitive], range: searchStart..<working.endIndex) {
                let beforeOK = range.lowerBound == working.startIndex
                    || (!working[working.index(before: range.lowerBound)].isLetter
                        && !working[working.index(before: range.lowerBound)].isNumber)
                let followerSlice = working[range.upperBound..<working.endIndex]
                let nextWord = followerSlice.prefix(while: { $0.isLetter || $0 == "'" }).lowercased()
                if beforeOK && !nextWord.isEmpty && !forbiddenFollowers.contains(nextWord) {
                    working.removeSubrange(range)
                    searchStart = range.lowerBound
                } else {
                    searchStart = range.upperBound
                }
            }
        }
        return working
    }
}
