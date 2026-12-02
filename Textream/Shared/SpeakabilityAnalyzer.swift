//
//  SpeakabilityAnalyzer.swift
//  Dante for Creators
//
//  Zero-allocation, pure-Foundation O(N) live speakability linter and
//  deterministic, idempotent spoken-line formatter shared by macOS, iOS,
//  and the speech-tracking SwiftPM target (macOS 14+ compatible).
//

import Foundation

// MARK: - Public Configuration & Models

nonisolated struct SpeakabilityConfiguration: Equatable, Hashable, Sendable {
    static let defaultMaxWordsPerSentence = 22
    static let minWordsPerSentence = 12
    static let maxWordsPerSentenceLimit = 40
    static let defaultMaxLinesPerParagraph = 4
    static let minLinesPerParagraph = 2
    static let maxLinesPerParagraphLimit = 10
    static let defaultWordsPerVisualLine = 11

    static let `default` = SpeakabilityConfiguration()

    var maxWordsPerSentence: Int
    var maxLinesPerParagraph: Int
    var wordsPerVisualLine: Int
    var enableTongueTwisterCheck: Bool
    var includePronunciationHints: Bool

    init(
        maxWordsPerSentence: Int = defaultMaxWordsPerSentence,
        maxLinesPerParagraph: Int = defaultMaxLinesPerParagraph,
        wordsPerVisualLine: Int = defaultWordsPerVisualLine,
        enableTongueTwisterCheck: Bool = true,
        includePronunciationHints: Bool = false
    ) {
        self.maxWordsPerSentence = Self.clampedSentenceWordLimit(maxWordsPerSentence)
        self.maxLinesPerParagraph = min(max(maxLinesPerParagraph, Self.minLinesPerParagraph), Self.maxLinesPerParagraphLimit)
        self.wordsPerVisualLine = min(max(wordsPerVisualLine, 4), 50)
        self.enableTongueTwisterCheck = enableTongueTwisterCheck
        self.includePronunciationHints = includePronunciationHints
    }

    static func clampedSentenceWordLimit(_ value: Int) -> Int {
        min(max(value, minWordsPerSentence), maxWordsPerSentenceLimit)
    }

    /// Defensively clamps mutable fields so callers can never trigger divide-by-zero traps.
    var sanitized: SpeakabilityConfiguration {
        SpeakabilityConfiguration(
            maxWordsPerSentence: maxWordsPerSentence,
            maxLinesPerParagraph: maxLinesPerParagraph,
            wordsPerVisualLine: wordsPerVisualLine,
            enableTongueTwisterCheck: enableTongueTwisterCheck,
            includePronunciationHints: includePronunciationHints
        )
    }
}

nonisolated enum SpeakabilityDiagnosticKind: String, CaseIterable, Equatable, Hashable, Sendable {
    case breathTrap
    case tongueTwister
    case wallOfText

    var label: String {
        switch self {
        case .breathTrap:    return "Breath trap"
        case .tongueTwister: return "Tongue-twister"
        case .wallOfText:    return "Dense block"
        }
    }

    var systemImage: String {
        switch self {
        case .breathTrap:    return "wind"
        case .tongueTwister: return "character.bubble"
        case .wallOfText:    return "text.alignleft"
        }
    }
}

nonisolated enum SpeakabilitySeverity: Int, Comparable, Equatable, Hashable, Sendable {
    case advisory = 0
    case warning = 1

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

nonisolated struct SpeakabilityDiagnostic: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let kind: SpeakabilityDiagnosticKind
    let severity: SpeakabilitySeverity
    let utf16Range: NSRange
    let headline: String
    let explanation: String
    let suggestion: String
    let spokenWordCount: Int?
    let estimatedLineCount: Int?
    let suggestedSplitUTF16Offset: Int?
}

nonisolated struct SpeakabilityMetrics: Equatable, Hashable, Sendable {
    let spokenWordCount: Int
    let sentenceCount: Int
    let breathUnitCount: Int
    let averageSentenceLength: Double
    let averageBreathUnitLength: Double
    let estimatedBreaths: Int
    let speakabilityScore: Int
    let breathTrapCount: Int
    let tongueTwisterCount: Int
    let wallOfTextCount: Int

    var issueCount: Int {
        breathTrapCount + tongueTwisterCount + wallOfTextCount
    }

    var gradeLabel: String {
        if spokenWordCount == 0 { return "Ready" }
        switch speakabilityScore {
        case 85...100: return "Great"
        case 70..<85:  return "Good"
        case 50..<70:  return "Needs polish"
        default:       return "Dense"
        }
    }
}

// MARK: - Pillar 06 Pronunciation & OOV Audit Types

nonisolated enum SpeakabilityIssueKind: String, Equatable, Hashable, Codable, Sendable {
    case unknownAcronymOrOOV
    case longBreathSentence
    case denseNumericOrSymbol
    case ambiguousAbbreviation

    var title: String {
        switch self {
        case .unknownAcronymOrOOV:   return "Check Pronunciation"
        case .longBreathSentence:    return "Long Breath Sentence"
        case .denseNumericOrSymbol:  return "Dense Numbers / Symbols"
        case .ambiguousAbbreviation: return "Abbreviation"
        }
    }

    var offersPronunciationQuickFix: Bool {
        switch self {
        case .unknownAcronymOrOOV, .denseNumericOrSymbol, .ambiguousAbbreviation:
            return true
        case .longBreathSentence:
            return false
        }
    }
}

nonisolated struct SpeakabilityIssue: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let kind: SpeakabilityIssueKind
    let term: String
    let rawUTF16Location: Int
    let rawUTF16Length: Int
    let suggestion: String

    var rawUTF16Range: NSRange {
        NSRange(location: rawUTF16Location, length: rawUTF16Length)
    }
}

nonisolated struct SpeakabilityReport: Equatable, Sendable {
    let metrics: SpeakabilityMetrics
    let diagnostics: [SpeakabilityDiagnostic]
    let configuration: SpeakabilityConfiguration
    let analyzedUTF16Length: Int
    let sourceUTF16Length: Int
    let isTruncated: Bool

    // Pillar 06 Pronunciation & Rehearsal OOV Audit fields
    let issues: [SpeakabilityIssue]
    let totalSpokenWords: Int
    let longSentenceCount: Int
    let unconfiguredPronunciationTerms: [String]
    let elapsedMilliseconds: Double

    nonisolated init(
        metrics: SpeakabilityMetrics,
        diagnostics: [SpeakabilityDiagnostic],
        configuration: SpeakabilityConfiguration,
        analyzedUTF16Length: Int,
        sourceUTF16Length: Int,
        isTruncated: Bool,
        issues: [SpeakabilityIssue] = [],
        totalSpokenWords: Int? = nil,
        longSentenceCount: Int? = nil,
        unconfiguredPronunciationTerms: [String] = [],
        elapsedMilliseconds: Double = 0
    ) {
        self.metrics = metrics
        self.diagnostics = diagnostics
        self.configuration = configuration
        self.analyzedUTF16Length = analyzedUTF16Length
        self.sourceUTF16Length = sourceUTF16Length
        self.isTruncated = isTruncated
        self.issues = issues
        self.totalSpokenWords = totalSpokenWords ?? metrics.spokenWordCount
        self.longSentenceCount = longSentenceCount ?? metrics.breathTrapCount
        self.unconfiguredPronunciationTerms = unconfiguredPronunciationTerms
        self.elapsedMilliseconds = elapsedMilliseconds
    }

    nonisolated init(
        issues: [SpeakabilityIssue],
        totalSpokenWords: Int,
        longSentenceCount: Int,
        unconfiguredPronunciationTerms: [String],
        elapsedMilliseconds: Double
    ) {
        self.metrics = SpeakabilityMetrics(
            spokenWordCount: totalSpokenWords,
            sentenceCount: longSentenceCount,
            breathUnitCount: longSentenceCount,
            averageSentenceLength: 0,
            averageBreathUnitLength: 0,
            estimatedBreaths: 0,
            speakabilityScore: 100,
            breathTrapCount: longSentenceCount,
            tongueTwisterCount: 0,
            wallOfTextCount: 0
        )
        self.diagnostics = []
        self.configuration = .default
        self.analyzedUTF16Length = 0
        self.sourceUTF16Length = 0
        self.isTruncated = false
        self.issues = issues
        self.totalSpokenWords = totalSpokenWords
        self.longSentenceCount = longSentenceCount
        self.unconfiguredPronunciationTerms = unconfiguredPronunciationTerms
        self.elapsedMilliseconds = elapsedMilliseconds
    }

    static func empty(configuration: SpeakabilityConfiguration = .default) -> SpeakabilityReport {
        SpeakabilityReport(
            metrics: SpeakabilityMetrics(
                spokenWordCount: 0,
                sentenceCount: 0,
                breathUnitCount: 0,
                averageSentenceLength: 0,
                averageBreathUnitLength: 0,
                estimatedBreaths: 0,
                speakabilityScore: 100,
                breathTrapCount: 0,
                tongueTwisterCount: 0,
                wallOfTextCount: 0
            ),
            diagnostics: [],
            configuration: configuration.sanitized,
            analyzedUTF16Length: 0,
            sourceUTF16Length: 0,
            isTruncated: false
        )
    }

    /// Resolves the most specific diagnostic containing `utf16Offset` (smallest range, tie-broken by highest severity).
    func mostSpecificDiagnostic(atUTF16Offset offset: Int) -> SpeakabilityDiagnostic? {
        guard offset >= 0 else { return nil }
        var best: SpeakabilityDiagnostic?
        for diagnostic in diagnostics {
            let r = diagnostic.utf16Range
            guard r.location != NSNotFound, r.location >= 0, r.length > 0 else { continue }
            if offset >= r.location && offset < r.location + r.length {
                if let current = best {
                    if r.length < current.utf16Range.length
                        || (r.length == current.utf16Range.length && diagnostic.severity > current.severity) {
                        best = diagnostic
                    }
                } else {
                    best = diagnostic
                }
            }
        }
        return best
    }

    /// Returns all diagnostics overlapping `utf16Offset`, ordered by highest severity then smallest range.
    func diagnostics(atUTF16Offset offset: Int) -> [SpeakabilityDiagnostic] {
        guard offset >= 0 else { return [] }
        return diagnostics
            .filter { diag in
                let r = diag.utf16Range
                return r.location != NSNotFound && r.location >= 0 && r.length > 0
                    && offset >= r.location && offset < r.location + r.length
            }
            .sorted { lhs, rhs in
                if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
                return lhs.utf16Range.length < rhs.utf16Range.length
            }
    }
}

nonisolated struct SpeakabilityFormatCommand: Equatable, Sendable {
    let id: UUID
    let configuration: SpeakabilityConfiguration
    let explicitSelectionUTF16Range: NSRange?
    let documentIdentity: String

    init(
        id: UUID = UUID(),
        configuration: SpeakabilityConfiguration,
        explicitSelectionUTF16Range: NSRange? = nil,
        documentIdentity: String = ""
    ) {
        self.id = id
        self.configuration = configuration
        self.explicitSelectionUTF16Range = explicitSelectionUTF16Range
        self.documentIdentity = documentIdentity
    }
}

nonisolated struct SpeakabilityFocusRequest: Equatable, Sendable {
    let id: UUID
    let utf16Range: NSRange
    let diagnosticHeadline: String
    /// When `true` (default), selects `utf16Range` (Speakability diagnostics).
    /// When `false`, scrolls `utf16Range` into view and places a zero-length caret at its start
    /// so section jumps never leave a `# Heading` selected for accidental overwrite.
    let selectRange: Bool
    /// Optional page index targeted by this jump so cross-page `.onChange(of: pageIndex)`
    /// handlers preserve the request when arriving on the destination page.
    let targetPageIndex: Int?
    /// Optional editor `documentIdentity` guard preventing stale async focus execution
    /// after a concurrent script or page switch.
    let documentIdentity: String?

    nonisolated init(
        id: UUID = UUID(),
        utf16Range: NSRange,
        diagnosticHeadline: String = "",
        selectRange: Bool = true,
        targetPageIndex: Int? = nil,
        documentIdentity: String? = nil
    ) {
        self.id = id
        self.utf16Range = utf16Range
        self.diagnosticHeadline = diagnosticHeadline
        self.selectRange = selectRange
        self.targetPageIndex = targetPageIndex
        self.documentIdentity = documentIdentity
    }
}

nonisolated struct SpokenLineFormatResult: Equatable, Sendable {
    let targetUTF16Range: NSRange
    let replacementText: String
    let didChange: Bool
    let sentencesSplit: Int
    let paragraphBreaksAdded: Int
    let pronunciationHintsAdded: Int
    let wasSkippedDueToSizeLimit: Bool

    func accessibilityAnnouncement(isSelection: Bool, isMac: Bool) -> String {
        if wasSkippedDueToSizeLimit {
            return "Script is too large to format all at once. Select a smaller section to format."
        }
        let targetName = isSelection ? "selection" : "script"
        guard didChange else {
            return "\(targetName.prefix(1).uppercased() + targetName.dropFirst()) is already formatted for teleprompter. No changes needed."
        }
        var parts: [String] = []
        if sentencesSplit > 0 {
            parts.append("split \(sentencesSplit) long \(sentencesSplit == 1 ? "line" : "lines")")
        }
        if paragraphBreaksAdded > 0 {
            parts.append("added \(paragraphBreaksAdded) paragraph \(paragraphBreaksAdded == 1 ? "break" : "breaks")")
        }
        if pronunciationHintsAdded > 0 {
            parts.append("added \(pronunciationHintsAdded) pronunciation \(pronunciationHintsAdded == 1 ? "hint" : "hints")")
        }
        let detail = parts.isEmpty ? "cleaned spacing" : parts.joined(separator: ", ")
        let undoHint = isMac ? "Undo with Command Z." : "Undo available."
        return "Formatted \(targetName): \(detail). \(undoHint)"
    }
}

// MARK: - Overflow-Safe UTF-16 Range Helper

nonisolated enum SpeakabilityUTF16Range {
    /// Overflow-safe validation against a known UTF-16 length (handles `NSNotFound` and negative bounds).
    static func isValid(_ range: NSRange, withinUTF16Length length: Int) -> Bool {
        range.location != NSNotFound
            && range.location >= 0
            && range.length >= 0
            && length >= 0
            && range.location <= length
            && range.length <= length - range.location
    }

    static func clamped(_ range: NSRange, withinUTF16Length length: Int) -> NSRange {
        guard length >= 0, range.location != NSNotFound else {
            return NSRange(location: 0, length: 0)
        }
        let loc = min(max(0, range.location), length)
        let maxLen = length - loc
        let len = min(max(0, range.length), maxLen)
        return NSRange(location: loc, length: len)
    }
}

// MARK: - Zero-Allocation Core Analyzer

nonisolated enum SpeakabilityAnalyzer {
    static let maxAnalyzedUTF16Length = 200_000
    static let maxDiagnostics = 500

    // MARK: Shared O(N) Bracket Cue Scanner (Replaces O(N^2) NSRegularExpression in macOS & iOS Editors)

    /// Returns all non-empty balanced `[...]` stage-cue UTF-16 ranges in strictly `O(N)` time,
    /// unwrapping `[LOCKED: ...]` blocks via the canonical `StageCueParser` scanner.
    static func nonEmptyBracketCueRanges(in text: String) -> [NSRange] {
        StageCueParser.cueUTF16Ranges(in: text)
    }

    /// Returns all balanced `[...]` stage-cue UTF-16 ranges (including empty `[]`) in strictly `O(N)` time,
    /// unwrapping `[LOCKED: ...]` blocks and aligned with `StageCueParser.scanBracketStructure(in:)`.
    static func balancedBracketCueRanges(in text: String) -> [NSRange] {
        guard text.contains("[") && text.contains("]") else { return [] }
        let scan = StageCueParser.scanBracketStructure(in: text)
        if scan.emptyCueUTF16Ranges.isEmpty {
            return scan.stageCueUTF16Ranges
        }
        if scan.stageCueUTF16Ranges.isEmpty {
            return scan.emptyCueUTF16Ranges
        }
        var merged = scan.stageCueUTF16Ranges
        merged.append(contentsOf: scan.emptyCueUTF16Ranges)
        merged.sort { $0.location < $1.location }
        return merged
    }

    /// Returns the UTF-16 offset of an unclosed `[` that has no matching `]` before EOF, if any.
    static func firstUnclosedOpeningBracketUTF16Offset(in text: String) -> Int? {
        guard text.contains("[") else { return nil }
        return StageCueParser.scanBracketStructure(in: text).firstUnclosedOpenUTF16
    }

    private struct LockedByteSpan {
        let openByte: Int
        let contentByte: Int
        let closeByte: Int
    }

    private static func scanLockedByteSpans(
        in buf: UnsafeBufferPointer<UInt8>,
        upTo lastCloseIdx: Int
    ) -> [LockedByteSpan] {
        guard lastCloseIdx >= 8 else { return [] }
        // Fast check for ASCII case-insensitive `[locked:` before allocating stack/arrays.
        var hasPrefix = false
        var probe = 0
        let limit = lastCloseIdx - 7
        while probe <= limit {
            if buf[probe] == 0x5B && matchesLockedPrefix(in: buf, at: probe, limit: lastCloseIdx) {
                hasPrefix = true
                break
            }
            probe += 1
        }
        guard hasPrefix else { return [] }

        let count = lastCloseIdx + 1
        var matchedClose = Array(repeating: -1, count: count)
        var openStack: [Int] = []
        var scan = 0
        while scan < count {
            let b = buf[scan]
            if b == 0x5C, scan + 1 < count, (buf[scan + 1] == 0x5B || buf[scan + 1] == 0x5D) {
                scan += 2
                continue
            }
            if b == 0x5B {
                openStack.append(scan)
            } else if b == 0x5D, let openIdx = openStack.popLast() {
                matchedClose[openIdx] = scan
            }
            scan += 1
        }

        var spans: [LockedByteSpan] = []
        var activeClose = -1
        var i = 0
        while i < count {
            let b = buf[i]
            if b == 0x5C, i + 1 < count, (buf[i + 1] == 0x5B || buf[i + 1] == 0x5D) {
                i += 2
                continue
            }
            if i == activeClose {
                activeClose = -1
                i += 1
                continue
            }
            if b == 0x5B {
                let closeIdx = matchedClose[i]
                if closeIdx > i {
                    if activeClose < 0 && matchesLockedPrefix(in: buf, at: i, limit: closeIdx) {
                        var contentStart = i + 8
                        if contentStart < closeIdx && buf[contentStart] == 0x20 {
                            contentStart += 1
                        }
                        spans.append(LockedByteSpan(openByte: i, contentByte: contentStart, closeByte: closeIdx))
                        activeClose = closeIdx
                        i = contentStart
                        continue
                    }
                    i = closeIdx + 1
                    continue
                }
            }
            i += 1
        }
        return spans
    }

    private static func matchesLockedPrefix(
        in buf: UnsafeBufferPointer<UInt8>,
        at start: Int,
        limit: Int
    ) -> Bool {
        guard start + 8 <= limit else { return false }
        let expected: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
            0x5B, 0x6C, 0x6F, 0x63, 0x6B, 0x65, 0x64, 0x3A
        )
        func eq(_ offset: Int, _ want: UInt8) -> Bool {
            var b = buf[start + offset]
            if b >= 0x41 && b <= 0x5A { b &+= 32 }
            return b == want
        }
        return eq(0, expected.0) && eq(1, expected.1) && eq(2, expected.2) && eq(3, expected.3)
            && eq(4, expected.4) && eq(5, expected.5) && eq(6, expected.6) && eq(7, expected.7)
    }

    // MARK: Primary Synchronous Analysis Entry Point

    static func analyze(
        _ text: String,
        configuration: SpeakabilityConfiguration = .default
    ) -> SpeakabilityReport {
        let config = configuration.sanitized
        guard !text.isEmpty else { return .empty(configuration: config) }

        var contiguous = text
        contiguous.makeContiguousUTF8()
        return contiguous.utf8.withContiguousStorageIfAvailable { buf in
            analyzeUTF8(buf, fullText: contiguous, configuration: config)
        } ?? {
            let bytes = Array(text.utf8)
            return bytes.withUnsafeBufferPointer { analyzeUTF8($0, fullText: text, configuration: config) }
        }()
    }

    // MARK: POD Token Representation (Zero ARC / Zero String Allocation)

    fileprivate struct RawToken {
        var utf8Start: Int32
        var utf8End: Int32
        var utf16Start: Int32
        var utf16End: Int32
        var packedASCII8: UInt64      // First 8 lowercased ASCII letters packed MSB-first
        var letterCount: UInt8        // ASCII letter count (clamped 255)
        var visualColumns: UInt8      // Approximate monospace visual columns (CJK = 2)
        var onset: UInt8              // Fine phonetic onset ID
        var onsetFamily: UInt8        // Broad phonetic family ID
        var phoneticFlags: UInt8      // Bitmask: internal sibilant shift / liquid trap / heavy cluster
        var flags: UInt16             // Bitmask: cue, pauseCue, spoken, cjk, terminal, etc.
        var newlinesBefore: UInt8     // 0 = same line, 1 = single break, 2+ = blank line
    }

    // Token flags
    fileprivate enum TokenFlag {
        static let isCue: UInt16               = 1 << 0
        static let isPauseCue: UInt16          = 1 << 1
        static let isSpoken: UInt16            = 1 << 2
        static let isCJK: UInt16               = 1 << 3
        static let isLatinWord: UInt16         = 1 << 4
        static let startsUpperASCII: UInt16    = 1 << 5
        static let hasTerminalPunct: UInt16    = 1 << 6
        static let hasTrailingComma: UInt16    = 1 << 7
        static let hasTrailingSemi: UInt16     = 1 << 8
        static let hasEmDash: UInt16           = 1 << 9
        static let isEllipsis: UInt16          = 1 << 10
        static let isNumberedListItem: UInt16  = 1 << 11
        static let hasClosingParen: UInt16     = 1 << 12
        static let hasOpeningParen: UInt16     = 1 << 13
        static let isSingleDotOnly: UInt16     = 1 << 14
        static let isMarkdownBullet: UInt16    = 1 << 15
    }

    fileprivate enum PhoneticFlag {
        static let internalSibilantShift: UInt8 = 1 << 0
        static let internalLiquidTrap: UInt8    = 1 << 1
        static let heavyCluster: UInt8          = 1 << 2
        static let isHeavyOnsetCluster: UInt8   = 1 << 3
        static let isStopWord: UInt8            = 1 << 4
    }

    fileprivate enum OnsetFamily: UInt8 {
        case none = 0
        case s = 1
        case sh = 2
        case ch = 3
        case th = 4
        case f = 5
        case r = 6
        case l = 7
        case p = 8
        case b = 9
        case t = 10
        case d = 11
        case k = 12
        case g = 13
        case m = 14
        case n = 15
        case w = 16
        case h = 17
        case j = 18
        case v = 19
        case z = 20
        case y = 21
    }

    // MARK: Single-Pass UTF-8 Analysis Core

    private static func analyzeUTF8(
        _ buf: UnsafeBufferPointer<UInt8>,
        fullText: String,
        configuration config: SpeakabilityConfiguration
    ) -> SpeakabilityReport {
        let byteCount = buf.count
        if byteCount == 0 { return .empty(configuration: config) }

        // Pre-find last ']' within the bounded prefix for O(N) worst-case bracket matching.
        let maxCloseScanIndex = min(byteCount - 1, maxAnalyzedUTF16Length * 3)
        var lastCloseIdx = -1
        var back = maxCloseScanIndex
        while back >= 0 {
            if buf[back] == 0x5D {
                lastCloseIdx = back
                break
            }
            back -= 1
        }

        let lockedSpans = lastCloseIdx >= 8 ? scanLockedByteSpans(in: buf, upTo: lastCloseIdx) : []
        var lockedSpanCursor = 0
        var activeLockedCloseByte = -1

        var tokens = ContiguousArray<RawToken>()
        tokens.reserveCapacity(min(max(16, byteCount / 5), 65_536))

        var i = 0
        var utf16 = 0
        var isTruncated = false
        var newlinesSinceLastToken: UInt8 = 2 // Treat start of document as start of line/paragraph

        while i < byteCount {
            if utf16 >= maxAnalyzedUTF16Length {
                isTruncated = true
                break
            }

            if i == activeLockedCloseByte {
                activeLockedCloseByte = -1
                i += 1
                utf16 += 1
                continue
            }

            let b = buf[i]

            // 1. Fast ASCII whitespace & line-break path
            if b == 0x20 || b == 0x09 { // space / tab
                i += 1
                utf16 += 1
                continue
            }
            if b == 0x0D { // '\r' or '\r\n'
                if i + 1 < byteCount && buf[i + 1] == 0x0A {
                    i += 2
                    utf16 += 2
                } else {
                    i += 1
                    utf16 += 1
                }
                if newlinesSinceLastToken < 2 { newlinesSinceLastToken += 1 }
                continue
            }
            if b == 0x0A { // '\n'
                i += 1
                utf16 += 1
                if newlinesSinceLastToken < 2 { newlinesSinceLastToken += 1 }
                continue
            }
            if b < 0x20 || b == 0x7F { // NUL & C0 control chars
                i += 1
                utf16 += 1
                continue
            }

            // 2. Unicode whitespace, line separators, BOM, ZWSP, C1, Bidi controls
            if b >= 0x80 {
                let (scalar, step, u16) = decodeUTF8Scalar(buf, at: i)
                if isUnicodeHorizontalSpace(scalar) || isIgnoredControlScalar(scalar) {
                    i += step
                    utf16 += u16
                    continue
                }
                if scalar == 0x0085 || scalar == 0x2028 {
                    i += step
                    utf16 += u16
                    if newlinesSinceLastToken < 2 { newlinesSinceLastToken += 1 }
                    continue
                }
                if scalar == 0x2029 { // Paragraph separator
                    i += step
                    utf16 += u16
                    newlinesSinceLastToken = 2
                    continue
                }
            }

            // 2b. Non-spoken ATX `# Chapter Heading` lines (PR #109 chapter markers skipped by PromptMatcher)
            if b == 0x23 && (tokens.isEmpty || newlinesSinceLastToken >= 1) { // '#'
                // Verify at most 3 leading ASCII spaces since line start
                var leadCheck = i
                var leadSpaces = 0
                while leadCheck > 0 && buf[leadCheck - 1] == 0x20 && leadSpaces < 4 {
                    leadCheck -= 1
                    leadSpaces += 1
                }
                let atLineStart = leadSpaces <= 3 && (leadCheck == 0 || buf[leadCheck - 1] == 0x0A || buf[leadCheck - 1] == 0x0D)
                if atLineStart {
                    var scan = i
                    var hashes = 0
                    while scan < byteCount && buf[scan] == 0x23 && hashes < 7 {
                        scan += 1
                        hashes += 1
                    }
                    if (1...6).contains(hashes) && scan < byteCount && (buf[scan] == 0x20 || buf[scan] == 0x09) {
                        var titleStart = scan
                        while titleStart < byteCount && (buf[titleStart] == 0x20 || buf[titleStart] == 0x09) {
                            titleStart += 1
                        }
                        var lineEnd = titleStart
                        var lineUTF16 = utf16 + (titleStart - i)
                        var hitCap = false
                        while lineEnd < byteCount {
                            let lb = buf[lineEnd]
                            if lb == 0x0A || lb == 0x0D { break }
                            if lineUTF16 >= maxAnalyzedUTF16Length {
                                hitCap = true
                                break
                            }
                            let (step, u16) = utf8LeadStep(lb)
                            lineEnd += min(step, byteCount - lineEnd)
                            lineUTF16 += u16
                        }
                        if hitCap {
                            isTruncated = true
                            utf16 = lineUTF16
                            break
                        }
                        var titleEnd = lineEnd
                        while titleEnd > titleStart && (buf[titleEnd - 1] == 0x20 || buf[titleEnd - 1] == 0x09) {
                            titleEnd -= 1
                        }
                        if titleEnd > titleStart && buf[titleEnd - 1] == 0x23 {
                            var closeScan = titleEnd
                            while closeScan > titleStart && buf[closeScan - 1] == 0x23 {
                                closeScan -= 1
                            }
                            if closeScan == titleStart || buf[closeScan - 1] == 0x20 || buf[closeScan - 1] == 0x09 {
                                while closeScan > titleStart && (buf[closeScan - 1] == 0x20 || buf[closeScan - 1] == 0x09) {
                                    closeScan -= 1
                                }
                                titleEnd = closeScan
                            }
                        }
                        if titleEnd > titleStart {
                            i = lineEnd
                            utf16 = lineUTF16
                            newlinesSinceLastToken = 2
                            continue
                        }
                    }
                }
            }

            // 3. Locked sponsor block `[LOCKED: ...]` opener or Stage cue `[...]`
            if b == 0x5B && i < lastCloseIdx { // '['
                while lockedSpanCursor < lockedSpans.count && lockedSpans[lockedSpanCursor].openByte < i {
                    lockedSpanCursor += 1
                }
                if activeLockedCloseByte < 0,
                   lockedSpanCursor < lockedSpans.count,
                   lockedSpans[lockedSpanCursor].openByte == i {
                    let span = lockedSpans[lockedSpanCursor]
                    let openLen = span.contentByte - i
                    if utf16 + openLen >= maxAnalyzedUTF16Length {
                        isTruncated = true
                        utf16 = maxAnalyzedUTF16Length
                        break
                    }
                    activeLockedCloseByte = span.closeByte
                    i = span.contentByte
                    utf16 += openLen
                    lockedSpanCursor += 1
                    continue
                }

                let cueCloseLimit = activeLockedCloseByte >= 0 ? (activeLockedCloseByte - 1) : lastCloseIdx
                var closeIdx = i + 1
                var closeUTF16 = utf16 + 1
                var cueExceededCap = false
                while closeIdx <= cueCloseLimit && buf[closeIdx] != 0x5D {
                    if closeUTF16 >= maxAnalyzedUTF16Length {
                        cueExceededCap = true
                        break
                    }
                    let (step, u16) = utf8LeadStep(buf[closeIdx])
                    closeIdx += min(step, byteCount - closeIdx)
                    closeUTF16 += u16
                }
                if cueExceededCap {
                    isTruncated = true
                    utf16 = closeUTF16
                    break
                }
                if closeIdx <= cueCloseLimit && buf[closeIdx] == 0x5D {
                    let endUTF8 = closeIdx + 1
                    let endUTF16 = closeUTF16 + 1
                    let isPause = isPauseCueBytes(buf, start: i + 1, end: closeIdx)
                    var tokenFlags = TokenFlag.isCue
                    if isPause { tokenFlags |= TokenFlag.isPauseCue }
                    tokens.append(RawToken(
                        utf8Start: Int32(i),
                        utf8End: Int32(endUTF8),
                        utf16Start: Int32(utf16),
                        utf16End: Int32(endUTF16),
                        packedASCII8: 0,
                        letterCount: 0,
                        visualColumns: 0,
                        onset: 0,
                        onsetFamily: 0,
                        phoneticFlags: 0,
                        flags: tokenFlags,
                        newlinesBefore: newlinesSinceLastToken
                    ))
                    newlinesSinceLastToken = 0
                    i = endUTF8
                    utf16 = endUTF16
                    continue
                }
            }

            // 4. Standalone CJK ideograph / kana token (with any attached trailing punctuation/closers)
            if b >= 0x80 {
                let (scalar, step, u16) = decodeUTF8Scalar(buf, at: i)
                if isCJKScalar(scalar) {
                    let tokStartUTF8 = i
                    let tokStartUTF16 = utf16
                    i += step
                    utf16 += u16
                    var tokenFlags = TokenFlag.isSpoken | TokenFlag.isCJK
                    // Attach trailing CJK/ASCII punctuation & closers to this CJK scalar token
                    while i < byteCount && utf16 < maxAnalyzedUTF16Length {
                        let nb = buf[i]
                        if nb < 0x80 {
                            if nb == 0x2E || nb == 0x21 || nb == 0x3F {
                                tokenFlags |= TokenFlag.hasTerminalPunct
                                i += 1; utf16 += 1; continue
                            }
                            if nb == 0x2C {
                                tokenFlags |= TokenFlag.hasTrailingComma
                                i += 1; utf16 += 1; continue
                            }
                            if nb == 0x3B {
                                tokenFlags |= TokenFlag.hasTrailingSemi
                                i += 1; utf16 += 1; continue
                            }
                            if nb == 0x22 || nb == 0x27 || nb == 0x29 {
                                i += 1; utf16 += 1; continue
                            }
                            break
                        } else {
                            let (ns, nstep, nu16) = decodeUTF8Scalar(buf, at: i)
                            if isCombiningOrZeroWidthAttach(ns) || isCloserScalar(ns) {
                                i += nstep; utf16 += nu16; continue
                            }
                            if isCJKSentenceTerminal(ns) {
                                tokenFlags |= TokenFlag.hasTerminalPunct
                                i += nstep; utf16 += nu16; continue
                            }
                            if ns == 0xFF0C || ns == 0x3001 { // '，' / '、'
                                tokenFlags |= TokenFlag.hasTrailingComma
                                i += nstep; utf16 += nu16; continue
                            }
                            if ns == 0xFF1B { // '；'
                                tokenFlags |= TokenFlag.hasTrailingSemi
                                i += nstep; utf16 += nu16; continue
                            }
                            break
                        }
                    }
                    tokens.append(RawToken(
                        utf8Start: Int32(tokStartUTF8),
                        utf8End: Int32(i),
                        utf16Start: Int32(tokStartUTF16),
                        utf16End: Int32(utf16),
                        packedASCII8: 0,
                        letterCount: 1,
                        visualColumns: 2,
                        onset: 0,
                        onsetFamily: 0,
                        phoneticFlags: 0,
                        flags: tokenFlags,
                        newlinesBefore: newlinesSinceLastToken
                    ))
                    newlinesSinceLastToken = 0
                    continue
                }
            }

            // 5. General whitespace-delimited token (stops at whitespace, balanced '[', locked ']', CJK, em-dash, or cap)
            let tokStartUTF8 = i
            let tokStartUTF16 = utf16
            var hasAlnum = false
            var hasASCIILetter = false
            var hasNonASCIILetter = false
            var hasDigit = false
            var isOnlyDigitsAndTrailingDot = true
            var digitCount = 0
            var startsUpper = false
            var firstLetterSeen = false
            var letterCount: UInt8 = 0
            var packedASCII8: UInt64 = 0
            var visualCols = 0
            var hasOpenParen = false
            var hasCloseParen = false
            var hasEmDash = false

            while i < byteCount {
                if utf16 >= maxAnalyzedUTF16Length {
                    isTruncated = true
                    break
                }
                if i == activeLockedCloseByte {
                    break
                }
                let cb = buf[i]
                if cb == 0x20 || cb == 0x09 || cb == 0x0A || cb == 0x0D || cb < 0x20 || cb == 0x7F {
                    break
                }
                if cb == 0x5B && i < lastCloseIdx && i > tokStartUTF8 {
                    // Stop before an inline balanced `[cue]` (e.g. `word[pause]`)
                    break
                }
                if cb < 0x80 {
                    if cb == 0x28 { hasOpenParen = true }
                    if cb == 0x29 { hasCloseParen = true }
                    if (cb >= 0x41 && cb <= 0x5A) || (cb >= 0x61 && cb <= 0x7A) {
                        hasAlnum = true
                        hasASCIILetter = true
                        isOnlyDigitsAndTrailingDot = false
                        let lower = cb | 0x20
                        if !firstLetterSeen {
                            firstLetterSeen = true
                            startsUpper = (cb >= 0x41 && cb <= 0x5A)
                        }
                        if letterCount < 8 {
                            packedASCII8 = (packedASCII8 << 8) | UInt64(lower)
                        }
                        if letterCount < 255 { letterCount += 1 }
                    } else if cb >= 0x30 && cb <= 0x39 {
                        hasAlnum = true
                        hasDigit = true
                        digitCount += 1
                    } else if cb != 0x2E {
                        isOnlyDigitsAndTrailingDot = false
                    }
                    visualCols += 1
                    i += 1
                    utf16 += 1
                } else {
                    let (scalar, step, u16) = decodeUTF8Scalar(buf, at: i)
                    if isUnicodeHorizontalSpace(scalar) || isIgnoredControlScalar(scalar)
                        || scalar == 0x0085 || scalar == 0x2028 || scalar == 0x2029 {
                        break
                    }
                    if isCJKScalar(scalar) && i > tokStartUTF8 {
                        break
                    }
                    if scalar == 0x2014 || scalar == 0x2013 { // em-dash / en-dash
                        // Only treat as trailing split candidate when preceded by token characters (`line—Dante`).
                        if i > tokStartUTF8 {
                            hasEmDash = true
                            i += step
                            utf16 += u16
                            visualCols += 1
                            break
                        }
                    }
                    if !isCombiningOrZeroWidthAttach(scalar) {
                        if let uScalar = Unicode.Scalar(scalar) {
                            if uScalar.properties.isAlphabetic {
                                hasAlnum = true
                                hasNonASCIILetter = true
                                isOnlyDigitsAndTrailingDot = false
                            } else if uScalar.properties.numericType != nil {
                                hasAlnum = true
                                hasDigit = true
                                isOnlyDigitsAndTrailingDot = false
                            } else {
                                isOnlyDigitsAndTrailingDot = false
                            }
                        }
                        visualCols += 1
                    }
                    i += step
                    utf16 += u16
                }
            }

            let tokEndUTF8 = i
            let tokEndUTF16 = utf16
            guard tokEndUTF8 > tokStartUTF8 else {
                if isTruncated { break }
                // Safety progress guard
                let (step, u16) = utf8LeadStep(buf[i])
                i += min(step, byteCount - i)
                utf16 += u16
                continue
            }

            // Inspect trailing punctuation (ignoring closing quotes/brackets)
            let punctInfo = classifyTrailingPunctuation(buf, start: tokStartUTF8, end: tokEndUTF8)

            var tokenFlags: UInt16 = 0
            if startsUpper { tokenFlags |= TokenFlag.startsUpperASCII }
            if hasOpenParen { tokenFlags |= TokenFlag.hasOpeningParen }
            if hasCloseParen { tokenFlags |= TokenFlag.hasClosingParen }
            if hasEmDash || punctInfo.isDoubleHyphen { tokenFlags |= TokenFlag.hasEmDash }
            if punctInfo.isEllipsis { tokenFlags |= TokenFlag.isEllipsis }
            if punctInfo.hasTrailingComma { tokenFlags |= TokenFlag.hasTrailingComma }
            if punctInfo.hasTrailingSemi { tokenFlags |= TokenFlag.hasTrailingSemi }
            if punctInfo.isSingleDot { tokenFlags |= TokenFlag.isSingleDotOnly }

            let isNumberedList = newlinesSinceLastToken >= 1
                && isOnlyDigitsAndTrailingDot
                && hasDigit
                && digitCount <= 3
                && punctInfo.isSingleDot
                && !punctInfo.isEllipsis
            if isNumberedList {
                tokenFlags |= TokenFlag.isNumberedListItem
            }

            let isMarkdownMarker = newlinesSinceLastToken >= 1 && !hasAlnum && isMarkdownBulletToken(buf, start: tokStartUTF8, end: tokEndUTF8)
            if isMarkdownMarker {
                tokenFlags |= TokenFlag.isMarkdownBullet
            }

            if hasAlnum && !isNumberedList {
                tokenFlags |= TokenFlag.isSpoken
            }

            if punctInfo.hasTerminal && !isNumberedList && !punctInfo.isEllipsis {
                tokenFlags |= TokenFlag.hasTerminalPunct
            }

            var onset: UInt8 = 0
            var onsetFamily: UInt8 = 0
            var phoneticFlags: UInt8 = 0
            if hasASCIILetter && !hasNonASCIILetter && !hasDigit && (tokenFlags & TokenFlag.isSpoken) != 0 {
                tokenFlags |= TokenFlag.isLatinWord
                if config.enableTongueTwisterCheck {
                    let info = extractLatinPhonetics(
                        buf,
                        start: tokStartUTF8,
                        end: tokEndUTF8,
                        packedASCII8: packedASCII8,
                        letterCount: letterCount
                    )
                    onset = info.onset
                    onsetFamily = info.family
                    phoneticFlags = info.flags
                }
            }

            tokens.append(RawToken(
                utf8Start: Int32(tokStartUTF8),
                utf8End: Int32(tokEndUTF8),
                utf16Start: Int32(tokStartUTF16),
                utf16End: Int32(tokEndUTF16),
                packedASCII8: packedASCII8,
                letterCount: letterCount,
                visualColumns: UInt8(min(255, visualCols)),
                onset: onset,
                onsetFamily: onsetFamily,
                phoneticFlags: phoneticFlags,
                flags: tokenFlags,
                newlinesBefore: newlinesSinceLastToken
            ))
            newlinesSinceLastToken = 0
        }

        let analyzedUTF16Length = utf16
        // Compute full source UTF-16 length only when truncated so normal scripts stay strictly single-pass.
        let sourceUTF16Length = isTruncated ? fullText.utf16.count : utf16
        return evaluateTokens(
            tokens,
            buf: buf,
            analyzedUTF16Length: analyzedUTF16Length,
            sourceUTF16Length: sourceUTF16Length,
            isTruncated: isTruncated,
            configuration: config
        )
    }

    // MARK: Rule Evaluation & Laplace-Normalized Scoring

    private static func evaluateTokens(
        _ tokens: ContiguousArray<RawToken>,
        buf: UnsafeBufferPointer<UInt8>,
        analyzedUTF16Length: Int,
        sourceUTF16Length: Int,
        isTruncated initialTruncated: Bool,
        configuration config: SpeakabilityConfiguration
    ) -> SpeakabilityReport {
        if tokens.isEmpty {
            return SpeakabilityReport(
                metrics: SpeakabilityMetrics(
                    spokenWordCount: 0,
                    sentenceCount: 0,
                    breathUnitCount: 0,
                    averageSentenceLength: 0,
                    averageBreathUnitLength: 0,
                    estimatedBreaths: 0,
                    speakabilityScore: 100,
                    breathTrapCount: 0,
                    tongueTwisterCount: 0,
                    wallOfTextCount: 0
                ),
                diagnostics: [],
                configuration: config,
                analyzedUTF16Length: analyzedUTF16Length,
                sourceUTF16Length: sourceUTF16Length,
                isTruncated: initialTruncated
            )
        }

        let count = tokens.count
        var diagnostics: [SpeakabilityDiagnostic] = []
        diagnostics.reserveCapacity(32)
        var isTruncated = initialTruncated

        func appendDiagnostic(_ diag: SpeakabilityDiagnostic) {
            if diagnostics.count < maxDiagnostics {
                diagnostics.append(diag)
            } else {
                isTruncated = true
            }
        }

        // Totals
        var totalSpokenTokens = 0
        var totalEffectiveWords = 0.0
        var sentenceCount = 0
        var breathUnitCount = 0
        var paragraphRunCount = 0
        var pauseCueCount = 0
        var estimatedBreaths = 0
        var breathTrapCount = 0
        var breathTrapSeveritySum = 0.0
        var tongueTwisterCount = 0
        var wallOfTextCount = 0

        // Current grammatical sentence state
        var sentenceHasSpoken = false
        var parenDepth = 0

        // Current breath-unit state (resets on terminal punct, any newline, or pause cue)
        var breathStartIdx = -1
        var breathEndIdx = -1
        var breathEffectiveWords = 0.0
        var breathCJKCount = 0
        var breathVisualColumns = 0
        var breathSpokenCount = 0

        // Current uninterrupted paragraph-run state (resets on any newline or pause cue)
        var runStartIdx = -1
        var runEndIdx = -1
        var runEffectiveWords = 0.0
        var runVisualColumns = 0
        var runBreathUnits = 0
        var runHadSingleBreathTrap = false

        func closeSentence() {
            if sentenceHasSpoken {
                sentenceCount += 1
                sentenceHasSpoken = false
            }
            parenDepth = 0
        }

        func flushBreathUnit() {
            guard breathStartIdx >= 0, breathEndIdx >= breathStartIdx, breathSpokenCount > 0 else {
                breathStartIdx = -1
                breathEndIdx = -1
                breathEffectiveWords = 0
                breathCJKCount = 0
                breathVisualColumns = 0
                breathSpokenCount = 0
                return
            }

            breathUnitCount += 1
            runBreathUnits += 1
            let unitBreaths = max(1, Int(ceil(breathEffectiveWords / Double(config.maxWordsPerSentence))))
            estimatedBreaths += unitBreaths

            let startUTF16 = Int(tokens[breathStartIdx].utf16Start)
            let endUTF16 = Int(tokens[breathEndIdx].utf16End)
            let range = NSRange(location: startUTF16, length: max(0, endUTF16 - startUTF16))

            let roundedWords = Int(breathEffectiveWords.rounded())
            var flaggedAsBreathTrap = false
            if breathEffectiveWords > Double(config.maxWordsPerSentence) && range.length > 0 {
                flaggedAsBreathTrap = true
                breathTrapCount += 1
                let excess = breathEffectiveWords - Double(config.maxWordsPerSentence)
                breathTrapSeveritySum += 1.0 + excess / Double(config.maxWordsPerSentence)

                let estimatedLines = estimateVisualLines(
                    effectiveWords: breathEffectiveWords,
                    visualColumns: breathVisualColumns,
                    wordsPerVisualLine: config.wordsPerVisualLine
                )
                let splitHint = findBestSplitHint(
                    tokens: tokens,
                    buf: buf,
                    startIdx: breathStartIdx,
                    endIdx: breathEndIdx,
                    totalEffectiveWords: breathEffectiveWords,
                    maxWords: config.maxWordsPerSentence
                )

                let headline: String
                let countPrefix: String
                if breathCJKCount > breathSpokenCount / 2 {
                    headline = "Breath trap (\(breathCJKCount) chars)"
                    countPrefix = "\(breathCJKCount) characters (~\(roundedWords) spoken words)"
                } else {
                    headline = "Breath trap (\(roundedWords) words)"
                    countPrefix = "\(roundedWords) words"
                }

                let lineNote = estimatedLines > config.maxLinesPerParagraph ? " (~\(estimatedLines) lines)" : ""
                let explanation = "\(countPrefix)\(lineNote) — \(splitHint.actionPhrase)"

                appendDiagnostic(SpeakabilityDiagnostic(
                    id: "\(SpeakabilityDiagnosticKind.breathTrap.rawValue):\(range.location):\(range.length)",
                    kind: .breathTrap,
                    severity: .warning,
                    utf16Range: range,
                    headline: headline,
                    explanation: explanation,
                    suggestion: splitHint.shortSuggestion,
                    spokenWordCount: roundedWords,
                    estimatedLineCount: estimatedLines,
                    suggestedSplitUTF16Offset: splitHint.splitUTF16Offset
                ))
            }

            if runBreathUnits == 1 {
                runHadSingleBreathTrap = flaggedAsBreathTrap
            } else {
                runHadSingleBreathTrap = false
            }

            // Tongue-twister check within this breath unit
            if config.enableTongueTwisterCheck {
                let twisters = detectTongueTwisters(tokens: tokens, startIdx: breathStartIdx, endIdx: breathEndIdx)
                for twister in twisters {
                    tongueTwisterCount += 1
                    appendDiagnostic(twister)
                }
            }

            breathStartIdx = -1
            breathEndIdx = -1
            breathEffectiveWords = 0
            breathCJKCount = 0
            breathVisualColumns = 0
            breathSpokenCount = 0
        }

        func flushParagraphRun() {
            flushBreathUnit()
            guard runStartIdx >= 0, runEndIdx >= runStartIdx, runEffectiveWords > 0 else {
                runStartIdx = -1
                runEndIdx = -1
                runEffectiveWords = 0
                runVisualColumns = 0
                runBreathUnits = 0
                runHadSingleBreathTrap = false
                return
            }

            paragraphRunCount += 1
            let estimatedLines = estimateVisualLines(
                effectiveWords: runEffectiveWords,
                visualColumns: runVisualColumns,
                wordsPerVisualLine: config.wordsPerVisualLine
            )

            // Suppress redundant wallOfText when the entire run is a single breath unit already flagged as breathTrap.
            if estimatedLines > config.maxLinesPerParagraph && !(runBreathUnits == 1 && runHadSingleBreathTrap) {
                let startUTF16 = Int(tokens[runStartIdx].utf16Start)
                let endUTF16 = Int(tokens[runEndIdx].utf16End)
                let range = NSRange(location: startUTF16, length: max(0, endUTF16 - startUTF16))
                if range.length > 0 {
                    wallOfTextCount += 1
                    appendDiagnostic(SpeakabilityDiagnostic(
                        id: "\(SpeakabilityDiagnosticKind.wallOfText.rawValue):\(range.location):\(range.length)",
                        kind: .wallOfText,
                        severity: .advisory,
                        utf16Range: range,
                        headline: "Dense block (~\(estimatedLines) lines)",
                        explanation: "~\(estimatedLines) lines without a break — add a line break or [pause]",
                        suggestion: "Add a paragraph break or [pause]",
                        spokenWordCount: Int(runEffectiveWords.rounded()),
                        estimatedLineCount: estimatedLines,
                        suggestedSplitUTF16Offset: nil
                    ))
                }
            }

            runStartIdx = -1
            runEndIdx = -1
            runEffectiveWords = 0
            runVisualColumns = 0
            runBreathUnits = 0
            runHadSingleBreathTrap = false
        }

        for idx in 0..<count {
            let tok = tokens[idx]

            // Handle line breaks & blank lines before this token
            if idx > 0 {
                if tok.newlinesBefore >= 2 {
                    flushParagraphRun()
                    closeSentence()
                } else if tok.newlinesBefore == 1 {
                    flushParagraphRun()
                    if (tok.flags & (TokenFlag.isMarkdownBullet | TokenFlag.isNumberedListItem)) != 0 {
                        closeSentence()
                    }
                }
            }

            // Stage cues
            if (tok.flags & TokenFlag.isCue) != 0 {
                if (tok.flags & TokenFlag.isPauseCue) != 0 {
                    pauseCueCount += 1
                    flushParagraphRun()
                }
                continue
            }

            // Track parenthetical depth
            if (tok.flags & TokenFlag.hasOpeningParen) != 0 { parenDepth += 1 }

            // Spoken tokens
            if (tok.flags & TokenFlag.isSpoken) != 0 {
                let isCJK = (tok.flags & TokenFlag.isCJK) != 0
                let weight = isCJK ? 0.55 : 1.0

                totalSpokenTokens += 1
                totalEffectiveWords += weight
                sentenceHasSpoken = true

                if breathStartIdx < 0 { breathStartIdx = idx }
                breathEndIdx = idx
                breathSpokenCount += 1
                breathEffectiveWords += weight
                if isCJK { breathCJKCount += 1 }
                breathVisualColumns += Int(tok.visualColumns) + (isCJK ? 0 : 1)

                if runStartIdx < 0 { runStartIdx = idx }
                runEndIdx = idx
                runEffectiveWords += weight
                runVisualColumns += Int(tok.visualColumns) + (isCJK ? 0 : 1)
            }

            // Determine whether terminal punctuation actually closes the sentence/breath unit
            let closesHere = tokenClosesSentence(
                tokens: tokens,
                index: idx,
                buf: buf,
                parenDepth: parenDepth
            )

            if (tok.flags & TokenFlag.hasClosingParen) != 0 && parenDepth > 0 {
                parenDepth -= 1
            }

            if closesHere {
                flushBreathUnit()
                closeSentence()
            }
        }

        flushParagraphRun()
        closeSentence()

        if totalSpokenTokens > 0 {
            estimatedBreaths += pauseCueCount
        } else {
            estimatedBreaths = 0
        }

        let avgSentence = sentenceCount > 0 ? totalEffectiveWords / Double(sentenceCount) : 0.0
        let avgBreath = breathUnitCount > 0 ? totalEffectiveWords / Double(breathUnitCount) : 0.0

        let score = computeSpeakabilityScore(
            totalEffectiveWords: totalEffectiveWords,
            breathUnitCount: breathUnitCount,
            paragraphRunCount: paragraphRunCount,
            avgBreathUnitLength: avgBreath,
            breathTrapSeveritySum: breathTrapSeveritySum,
            wallOfTextCount: wallOfTextCount,
            tongueTwisterCount: tongueTwisterCount,
            maxWordsPerSentence: config.maxWordsPerSentence
        )

        let metrics = SpeakabilityMetrics(
            spokenWordCount: totalSpokenTokens,
            sentenceCount: sentenceCount,
            breathUnitCount: breathUnitCount,
            averageSentenceLength: avgSentence,
            averageBreathUnitLength: avgBreath,
            estimatedBreaths: estimatedBreaths,
            speakabilityScore: score,
            breathTrapCount: breathTrapCount,
            tongueTwisterCount: tongueTwisterCount,
            wallOfTextCount: wallOfTextCount
        )

        return SpeakabilityReport(
            metrics: metrics,
            diagnostics: diagnostics,
            configuration: config,
            analyzedUTF16Length: analyzedUTF16Length,
            sourceUTF16Length: sourceUTF16Length,
            isTruncated: isTruncated
        )
    }

    static func estimateVisualLines(
        effectiveWords: Double,
        visualColumns: Int,
        wordsPerVisualLine: Int
    ) -> Int {
        let safeWPL = Double(max(4, wordsPerVisualLine))
        let wordLines = effectiveWords / safeWPL
        let colLines = Double(visualColumns) / (safeWPL * 6.0)
        let raw = max(wordLines, colLines)
        guard raw.isFinite && raw > 0 else { return 0 }
        return Int(ceil(raw))
    }

    private static func computeSpeakabilityScore(
        totalEffectiveWords: Double,
        breathUnitCount: Int,
        paragraphRunCount: Int,
        avgBreathUnitLength: Double,
        breathTrapSeveritySum: Double,
        wallOfTextCount: Int,
        tongueTwisterCount: Int,
        maxWordsPerSentence: Int
    ) -> Int {
        guard totalEffectiveWords > 0 else { return 100 }
        let breathRate = breathTrapSeveritySum / (Double(breathUnitCount) + 3.0)
        let breathPenalty = 45.0 * (1.0 - exp(-2.2 * breathRate - 0.03 * breathTrapSeveritySum))

        let wallCount = Double(wallOfTextCount)
        let wallPenalty = 25.0 * (1.0 - exp(-2.0 * wallCount / (Double(paragraphRunCount) + 2.0) - 0.06 * wallCount))

        let twisterCount = Double(tongueTwisterCount)
        let twisterPenalty = 18.0 * (1.0 - exp(-1.5 * twisterCount / (totalEffectiveWords / 100.0 + 3.0) - 0.05 * twisterCount))

        let comfortTarget = Double(maxWordsPerSentence) * 0.82
        let pacePenalty = 12.0 * (1.0 - exp(-0.18 * max(0.0, avgBreathUnitLength - comfortTarget)))

        let rawScore = 100.0 - breathPenalty - wallPenalty - twisterPenalty - pacePenalty
        guard rawScore.isFinite else { return 100 }
        return max(0, min(100, Int(rawScore.rounded())))
    }

    // MARK: Sentence Closure & Two-Tier Abbreviation Rules

    private static func tokenClosesSentence(
        tokens: ContiguousArray<RawToken>,
        index: Int,
        buf: UnsafeBufferPointer<UInt8>,
        parenDepth: Int
    ) -> Bool {
        let tok = tokens[index]
        guard (tok.flags & TokenFlag.hasTerminalPunct) != 0 else { return false }

        // Look ahead to next non-cue token
        var nextIdx = index + 1
        while nextIdx < tokens.count && (tokens[nextIdx].flags & TokenFlag.isCue) != 0 {
            nextIdx += 1
        }
        let nextTok: RawToken? = nextIdx < tokens.count ? tokens[nextIdx] : nil

        // Mid-sentence parenthetical `(really!) and then...` should not split the outer sentence
        if parenDepth > 0, (tok.flags & TokenFlag.hasClosingParen) != 0,
           let next = nextTok, next.newlinesBefore == 0,
           (next.flags & TokenFlag.isLatinWord) != 0,
           (next.flags & TokenFlag.startsUpperASCII) == 0 {
            return false
        }

        // Only single-dot tokens can be abbreviations (`!` and `?` always terminate outside parentheticals)
        guard (tok.flags & TokenFlag.isSingleDotOnly) != 0 else { return true }

        let abbrevClass = classifyAbbreviation(tok, buf: buf)
        switch abbrevClass {
        case .none:
            return true
        case .tierAPreNominal:
            // Non-terminal unless followed by newline or EOF
            guard let next = nextTok else { return true }
            return next.newlinesBefore >= 1
        case .tierBSentenceFinalCapable:
            guard let next = nextTok else { return true }
            if next.newlinesBefore >= 1 { return true }
            // Followed by uppercase word → closes sentence
            return (next.flags & TokenFlag.startsUpperASCII) != 0
        case .tierBInitialism:
            // e.g. U.S., U.K., U.S.A., A.I. — close if newline/EOF or followed by common sentence starter
            guard let next = nextTok else { return true }
            if next.newlinesBefore >= 1 { return true }
            guard (next.flags & TokenFlag.startsUpperASCII) != 0 else { return false }
            return isCommonSentenceStarter(next)
        }
    }

    private enum AbbreviationClass {
        case none
        case tierAPreNominal
        case tierBSentenceFinalCapable
        case tierBInitialism
    }

    private static func packedKey(_ word: StaticString) -> UInt64 {
        let len = UInt64(word.utf8CodeUnitCount)
        return (len << 56) | packASCII(word)
    }

    private static let multiDotTierAKeys: Set<UInt64> = [
        packedKey("eg"), packedKey("ie")
    ]

    private static let multiDotTierBFinalKeys: Set<UInt64> = [
        packedKey("am"), packedKey("pm"), packedKey("phd")
    ]

    private static let multiDotTierBInitialismKeys: Set<UInt64> = [
        packedKey("us"), packedKey("uk"), packedKey("ai"), packedKey("usa")
    ]

    private static let tierAAbbreviationKeys: Set<UInt64> = [
        packedKey("v"),
        packedKey("dr"), packedKey("mr"), packedKey("ms"),
        packedKey("st"), packedKey("mt"), packedKey("ft"),
        packedKey("no"), packedKey("ch"), packedKey("vs"),
        packedKey("pp"), packedKey("ed"), packedKey("al"),
        packedKey("rd"), packedKey("lt"),
        packedKey("mrs"), packedKey("rev"), packedKey("sen"),
        packedKey("rep"), packedKey("gov"), packedKey("gen"),
        packedKey("col"), packedKey("sgt"), packedKey("fig"),
        packedKey("vol"), packedKey("sec"), packedKey("est"),
        packedKey("ave"), packedKey("jan"), packedKey("feb"),
        packedKey("mar"), packedKey("apr"), packedKey("jun"),
        packedKey("jul"), packedKey("aug"), packedKey("sep"),
        packedKey("oct"), packedKey("nov"), packedKey("dec"),
        packedKey("prof"), packedKey("capt"), packedKey("dept"),
        packedKey("blvd"), packedKey("sept"),
        packedKey("approx")
    ]

    private static let tierBAbbreviationKeys: Set<UInt64> = [
        packedKey("co"), packedKey("jr"), packedKey("sr"),
        packedKey("etc"), packedKey("inc"), packedKey("ltd"),
        packedKey("llc"), packedKey("corp")
    ]

    private static let sentenceStarterKeys: Set<UInt64> = [
        packedKey("i"),
        packedKey("we"), packedKey("it"), packedKey("in"),
        packedKey("on"), packedKey("so"), packedKey("if"),
        packedKey("the"), packedKey("you"), packedKey("now"),
        packedKey("for"), packedKey("and"), packedKey("but"),
        packedKey("let"), packedKey("our"),
        packedKey("this"), packedKey("that"), packedKey("next"),
        packedKey("here"), packedKey("when"), packedKey("then"),
        packedKey("today"), packedKey("there"), packedKey("after"),
        packedKey("before"),
        packedKey("however")
    ]

    private static func classifyAbbreviation(_ tok: RawToken, buf: UnsafeBufferPointer<UInt8>) -> AbbreviationClass {
        // Multi-dot initialisms like e.g., i.e., u.s., u.k., u.s.a., ph.d., a.m., p.m., a.i.
        let s = Int(tok.utf8Start)
        let e = Int(tok.utf8End)
        var dotCount = 0
        for p in s..<e where buf[p] == 0x2E { dotCount += 1 }
        if dotCount >= 2 {
            if tok.letterCount <= 3 {
                let key = (UInt64(tok.letterCount) << 56) | tok.packedASCII8
                if multiDotTierAKeys.contains(key) { return .tierAPreNominal }
                if multiDotTierBFinalKeys.contains(key) { return .tierBSentenceFinalCapable }
                if multiDotTierBInitialismKeys.contains(key) { return .tierBInitialism }
            }
            // URLs / versions ending in dot (`v1.12.0.` or `usedante.app.`) ARE terminal!
            return .none
        }

        // Single-letter capitalized middle initial (`J.`)
        if tok.letterCount == 1 && (tok.flags & TokenFlag.startsUpperASCII) != 0 && (tok.flags & TokenFlag.isLatinWord) != 0 {
            return .tierAPreNominal
        }

        guard tok.letterCount >= 1 && tok.letterCount <= 6 else { return .none }
        let key = (UInt64(tok.letterCount) << 56) | tok.packedASCII8
        if tierAAbbreviationKeys.contains(key) { return .tierAPreNominal }
        if tierBAbbreviationKeys.contains(key) { return .tierBSentenceFinalCapable }
        return .none
    }

    private static func isCommonSentenceStarter(_ tok: RawToken) -> Bool {
        guard tok.letterCount >= 1 && tok.letterCount <= 7 else { return false }
        let key = (UInt64(tok.letterCount) << 56) | tok.packedASCII8
        return sentenceStarterKeys.contains(key)
    }

    // MARK: Breath-Trap Split Suggestion Helper

    private struct SplitHint {
        let actionPhrase: String
        let shortSuggestion: String
        let splitUTF16Offset: Int?
    }

    private static func findBestSplitHint(
        tokens: ContiguousArray<RawToken>,
        buf: UnsafeBufferPointer<UInt8>,
        startIdx: Int,
        endIdx: Int,
        totalEffectiveWords: Double,
        maxWords: Int
    ) -> SplitHint {
        let minSide = max(3.0, min(5.0, Double(maxWords) / 4.0))
        let targetMid = totalEffectiveWords / 2.0

        var bestPriority = Int.max
        var bestDistance = Double.greatestFiniteMagnitude
        var bestOffset: Int?
        var bestAction = "consider breaking into two shorter lines"
        var bestShort = "Split into two shorter lines"

        var cumulative = 0.0
        for idx in startIdx...endIdx {
            let tok = tokens[idx]
            if (tok.flags & TokenFlag.isSpoken) != 0 {
                let w = (tok.flags & TokenFlag.isCJK) != 0 ? 0.55 : 1.0
                // Check bare conjunction BEFORE adding this token
                if idx > startIdx,
                   cumulative >= minSide,
                   (totalEffectiveWords - cumulative) >= minSide,
                   let conjLabel = coordinatingConjunctionLabel(tok) {
                    let dist = abs(cumulative - targetMid)
                    let priority = 4
                    if priority < bestPriority || (priority == bestPriority && dist < bestDistance) {
                        bestPriority = priority
                        bestDistance = dist
                        bestOffset = Int(tok.utf16Start)
                        bestAction = "consider splitting before '\(conjLabel)'"
                        bestShort = "Split before '\(conjLabel)'"
                    }
                }
                cumulative += w
            }

            guard idx < endIdx, cumulative >= minSide, (totalEffectiveWords - cumulative) >= minSide else { continue }
            let dist = abs(cumulative - targetMid)

            if (tok.flags & (TokenFlag.hasTrailingSemi | TokenFlag.hasEmDash)) != 0 {
                let priority = 1
                if priority < bestPriority || (priority == bestPriority && dist < bestDistance) {
                    bestPriority = priority
                    bestDistance = dist
                    bestOffset = Int(tok.utf16End)
                    let isSemi = (tok.flags & TokenFlag.hasTrailingSemi) != 0
                    bestAction = isSemi ? "consider splitting at semicolon" : "consider splitting at dash"
                    bestShort = isSemi ? "Split at semicolon" : "Split at dash"
                }
            } else if (tok.flags & TokenFlag.hasTrailingComma) != 0 {
                let nextTok = tokens[idx + 1]
                if !isNameOrCompanySuffix(nextTok) {
                    let isCJKComma = (tok.flags & TokenFlag.isCJK) != 0
                    let priority = coordinatingConjunctionLabel(nextTok) != nil ? 2 : 3
                    if priority < bestPriority || (priority == bestPriority && dist < bestDistance) {
                        bestPriority = priority
                        bestDistance = dist
                        bestOffset = Int(tok.utf16End)
                        bestAction = isCJKComma ? "consider splitting at '，'" : "consider splitting at comma"
                        bestShort = "Split at comma"
                    }
                }
            }
        }

        return SplitHint(
            actionPhrase: bestAction,
            shortSuggestion: bestShort,
            splitUTF16Offset: bestOffset
        )
    }

    // MARK: 3-Signal Tongue-Twister Detector (Latin Words Only)

    private static func detectTongueTwisters(
        tokens: ContiguousArray<RawToken>,
        startIdx: Int,
        endIdx: Int
    ) -> [SpeakabilityDiagnostic] {
        // Collect indices of spoken Latin words in this breath unit
        var latinIndices: [Int] = []
        latinIndices.reserveCapacity(max(0, endIdx - startIdx + 1))
        for idx in startIdx...endIdx {
            if (tokens[idx].flags & TokenFlag.isLatinWord) != 0 {
                latinIndices.append(idx)
            }
        }
        guard latinIndices.count >= 2 else { return [] }

        // Flagged ranges within latinIndices: (startPos, endPos, label)
        var rawHits: [(Int, Int, String)] = []

        // Signal 2d: alternating bigram/trigram loop (`toy boat, toy boat`, `unique New York, unique New York`)
        if latinIndices.count >= 4 {
            var p = 0
            while p + 3 < latinIndices.count {
                let t0 = tokens[latinIndices[p]]
                let t1 = tokens[latinIndices[p + 1]]
                let t2 = tokens[latinIndices[p + 2]]
                let t3 = tokens[latinIndices[p + 3]]
                if t0.letterCount <= 7 && t1.letterCount <= 7
                    && t0.packedASCII8 != t1.packedASCII8
                    && t0.onsetFamily != t1.onsetFamily
                    && t0.letterCount == t2.letterCount && t0.packedASCII8 == t2.packedASCII8
                    && t1.letterCount == t3.letterCount && t1.packedASCII8 == t3.packedASCII8
                    && (t0.phoneticFlags & PhoneticFlag.isStopWord) == 0
                    && (t1.phoneticFlags & PhoneticFlag.isStopWord) == 0 {
                    rawHits.append((p, p + 3, "repeated phrase loop"))
                    p += 2
                    continue
                }
                if p + 5 < latinIndices.count {
                    let t4 = tokens[latinIndices[p + 4]]
                    let t5 = tokens[latinIndices[p + 5]]
                    let nonStopInTrigram = ((t0.phoneticFlags & PhoneticFlag.isStopWord) == 0 ? 1 : 0)
                        + ((t1.phoneticFlags & PhoneticFlag.isStopWord) == 0 ? 1 : 0)
                        + ((t2.phoneticFlags & PhoneticFlag.isStopWord) == 0 ? 1 : 0)
                    if nonStopInTrigram >= 2
                        && t0.letterCount <= 7 && t1.letterCount <= 7 && t2.letterCount <= 7
                        && !(t0.packedASCII8 == t1.packedASCII8 && t1.packedASCII8 == t2.packedASCII8)
                        && t0.letterCount == t3.letterCount && t0.packedASCII8 == t3.packedASCII8
                        && t1.letterCount == t4.letterCount && t1.packedASCII8 == t4.packedASCII8
                        && t2.letterCount == t5.letterCount && t2.packedASCII8 == t5.packedASCII8 {
                        rawHits.append((p, p + 5, "repeated phrase loop"))
                        p += 3
                        continue
                    }
                }
                p += 1
            }
        }

        // Signal 2c: adjacent heavy cluster or internal liquid trap within 2 spoken words
        for p in 0..<latinIndices.count {
            let t = tokens[latinIndices[p]]
            guard (t.phoneticFlags & PhoneticFlag.isStopWord) == 0 else { continue }
            let hasHeavy = (t.phoneticFlags & (PhoneticFlag.heavyCluster | PhoneticFlag.internalLiquidTrap)) != 0
            guard hasHeavy else { continue }
            let upper = min(latinIndices.count - 1, p + 2)
            if p + 1 <= upper {
                for q in (p + 1)...upper {
                    let u = tokens[latinIndices[q]]
                    guard (u.phoneticFlags & PhoneticFlag.isStopWord) == 0 else { continue }
                    let uRisky = (u.phoneticFlags & (PhoneticFlag.heavyCluster | PhoneticFlag.internalLiquidTrap | PhoneticFlag.internalSibilantShift)) != 0
                        || ((t.phoneticFlags & PhoneticFlag.internalLiquidTrap) != 0 && (u.phoneticFlags & PhoneticFlag.isHeavyOnsetCluster) != 0)
                        || ((t.phoneticFlags & PhoneticFlag.heavyCluster) != 0 && (u.onsetFamily == OnsetFamily.s.rawValue || u.onsetFamily == OnsetFamily.sh.rawValue))
                    if uRisky && t.packedASCII8 != u.packedASCII8 {
                        let label = (t.phoneticFlags & PhoneticFlag.internalLiquidTrap) != 0 ? "r/l cluster" : "dense consonant cluster"
                        rawHits.append((p, q, label))
                        break
                    }
                }
            }
        }

        // Signal 2a & 2b: sliding 5-word window over Latin spoken words
        let windowSize = 5
        for start in 0..<latinIndices.count {
            let end = min(latinIndices.count - 1, start + windowSize - 1)
            guard end > start else { continue }

            // 2a: Confusable alternating pairs (S↔SH, S↔TH, SH↔CH, F↔TH, R↔L)
            if let pairHit = checkConfusablePairWindow(tokens: tokens, latinIndices: latinIndices, start: start, end: end) {
                rawHits.append(pairHit)
            }

            // 2b: Dense onset alliteration (≥4 distinct non-stop words same onset, OR ≥3 distinct sharing heavy onset cluster)
            if let allitHit = checkAlliterationWindow(tokens: tokens, latinIndices: latinIndices, start: start, end: end) {
                rawHits.append(allitHit)
            }
        }

        guard !rawHits.isEmpty else { return [] }

        // Sort & merge overlapping hits within this breath unit
        rawHits.sort { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            return lhs.1 < rhs.1
        }
        var merged: [(Int, Int, String)] = []
        for hit in rawHits {
            if let last = merged.last, hit.0 <= last.1 + 1 {
                merged[merged.count - 1] = (last.0, max(last.1, hit.1), last.2)
            } else {
                merged.append(hit)
            }
        }

        return merged.compactMap { (startPos, endPos, label) in
            let firstTok = tokens[latinIndices[startPos]]
            let lastTok = tokens[latinIndices[endPos]]
            let loc = Int(firstTok.utf16Start)
            let len = max(0, Int(lastTok.utf16End) - loc)
            guard len > 0 else { return nil }
            let range = NSRange(location: loc, length: len)
            return SpeakabilityDiagnostic(
                id: "\(SpeakabilityDiagnosticKind.tongueTwister.rawValue):\(range.location):\(range.length)",
                kind: .tongueTwister,
                severity: .advisory,
                utf16Range: range,
                headline: "Tongue-twister (\(label))",
                explanation: "Tricky consonant run (\(label)) — consider swapping a synonym or slowing down",
                suggestion: "Swap a synonym or slow down here",
                spokenWordCount: endPos - startPos + 1,
                estimatedLineCount: nil,
                suggestedSplitUTF16Offset: nil
            )
        }
    }

    private static let confusablePairs: [(UInt8, UInt8, String)] = [
        (OnsetFamily.s.rawValue, OnsetFamily.sh.rawValue, "s/sh"),
        (OnsetFamily.s.rawValue, OnsetFamily.th.rawValue, "s/th"),
        (OnsetFamily.sh.rawValue, OnsetFamily.ch.rawValue, "sh/ch"),
        (OnsetFamily.f.rawValue, OnsetFamily.th.rawValue, "f/th"),
        (OnsetFamily.r.rawValue, OnsetFamily.l.rawValue, "r/l")
    ]

    private static func checkConfusablePairWindow(
        tokens: ContiguousArray<RawToken>,
        latinIndices: [Int],
        start: Int,
        end: Int
    ) -> (Int, Int, String)? {
        // Immediate adjacent internal s↔sh/ch sibilant shift check (e.g., "sells seashells")
        for p in start..<end {
            let a = tokens[latinIndices[p]]
            let b = tokens[latinIndices[p + 1]]
            guard (a.phoneticFlags & PhoneticFlag.isStopWord) == 0,
                  (b.phoneticFlags & PhoneticFlag.isStopWord) == 0 else { continue }
            let aShift = (a.phoneticFlags & PhoneticFlag.internalSibilantShift) != 0
            let bShift = (b.phoneticFlags & PhoneticFlag.internalSibilantShift) != 0
            if aShift || bShift {
                let aSib = aShift || a.onsetFamily == OnsetFamily.s.rawValue || a.onsetFamily == OnsetFamily.sh.rawValue
                let bSib = bShift || b.onsetFamily == OnsetFamily.s.rawValue || b.onsetFamily == OnsetFamily.sh.rawValue
                if aSib && bSib && a.packedASCII8 != b.packedASCII8 {
                    let spanEnd = (p + 2 <= end
                        && (tokens[latinIndices[p + 2]].phoneticFlags & PhoneticFlag.isStopWord) == 0
                        && (tokens[latinIndices[p + 2]].onsetFamily == OnsetFamily.s.rawValue
                            || tokens[latinIndices[p + 2]].onsetFamily == OnsetFamily.sh.rawValue
                            || (tokens[latinIndices[p + 2]].phoneticFlags & PhoneticFlag.internalSibilantShift) != 0)) ? p + 2 : p + 1
                    return (p, spanEnd, "s/sh")
                }
            }
        }

        for (famA, famB, label) in confusablePairs {
            var countA = 0
            var countB = 0
            var firstHit = -1
            var lastHit = -1
            for p in start...end {
                let tok = tokens[latinIndices[p]]
                guard (tok.phoneticFlags & PhoneticFlag.isStopWord) == 0 else { continue }
                let isA = tok.onsetFamily == famA
                let isB = tok.onsetFamily == famB
                if isA || isB {
                    if isA { countA += 1 }
                    if isB { countB += 1 }
                    if firstHit < 0 { firstHit = p }
                    lastHit = p
                }
            }
            if countA >= 1 && countB >= 1 && (countA + countB) >= 3 && lastHit > firstHit {
                return (firstHit, lastHit, label)
            }
        }
        return nil
    }

    private static func checkAlliterationWindow(
        tokens: ContiguousArray<RawToken>,
        latinIndices: [Int],
        start: Int,
        end: Int
    ) -> (Int, Int, String)? {
        guard end - start >= 2 else { return nil }
        for pivot in start...end {
            let pTok = tokens[latinIndices[pivot]]
            guard pTok.onset != 0, (pTok.phoneticFlags & PhoneticFlag.isStopWord) == 0 else { continue }
            let isHeavyCluster = (pTok.phoneticFlags & PhoneticFlag.isHeavyOnsetCluster) != 0
            let neededDistinct = isHeavyCluster ? 3 : 4

            var distinctCount = 0
            var seen0: UInt64 = 0
            var seen1: UInt64 = 0
            var seen2: UInt64 = 0
            var seen3: UInt64 = 0
            var firstHit = -1
            var lastHit = -1

            for p in start...end {
                let tok = tokens[latinIndices[p]]
                guard tok.onset == pTok.onset, (tok.phoneticFlags & PhoneticFlag.isStopWord) == 0 else { continue }
                let key = (tok.packedASCII8 << 4) ^ UInt64(tok.letterCount)
                let alreadySeen = (distinctCount >= 1 && seen0 == key)
                    || (distinctCount >= 2 && seen1 == key)
                    || (distinctCount >= 3 && seen2 == key)
                    || (distinctCount >= 4 && seen3 == key)
                if !alreadySeen {
                    switch distinctCount {
                    case 0: seen0 = key
                    case 1: seen1 = key
                    case 2: seen2 = key
                    default: seen3 = key
                    }
                    distinctCount += 1
                }
                if firstHit < 0 { firstHit = p }
                lastHit = p
            }

            if distinctCount >= neededDistinct && lastHit > firstHit {
                return (firstHit, lastHit, isHeavyCluster ? "repeated cluster" : "alliteration")
            }
        }
        return nil
    }

    // MARK: Zero-Allocation Phonetics & Helpers

    private struct LatinPhonetics {
        let onset: UInt8
        let family: UInt8
        let flags: UInt8
    }

    private static func extractLatinPhonetics(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        packedASCII8: UInt64,
        letterCount: UInt8
    ) -> LatinPhonetics {
        // Extract up to 16 pure lowercased ASCII letters into stack-friendly buffer (stripping possessive `'s`)
        var letters = (
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0)
        )
        return withUnsafeMutableBytes(of: &letters) { raw in
            var len = 0
            var i = start
            while i < end && len < 16 {
                let b = buf[i]
                // Strip possessive 's at end of word (`sheik's` -> `sheik`)
                if (b == 0x27) || (b == 0xE2 && i + 2 < end && buf[i + 1] == 0x80 && buf[i + 2] == 0x99) {
                    let nextIdx = b == 0x27 ? i + 1 : i + 3
                    if nextIdx < end && (buf[nextIdx] | 0x20) == 0x73 {
                        var afterS = nextIdx + 1
                        var moreLetters = false
                        while afterS < end {
                            let ab = buf[afterS]
                            if (ab >= 0x41 && ab <= 0x5A) || (ab >= 0x61 && ab <= 0x7A) {
                                moreLetters = true
                                break
                            }
                            afterS += 1
                        }
                        if !moreLetters { break }
                    }
                }
                if (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) {
                    raw[len] = b | 0x20
                    len += 1
                }
                i += 1
            }
            guard len >= 2 else {
                return LatinPhonetics(onset: 0, family: 0, flags: PhoneticFlag.isStopWord)
            }

            var flags: UInt8 = 0
            if isTongueTwisterStopWord(letterCount: letterCount, packedASCII8: packedASCII8) {
                flags |= PhoneticFlag.isStopWord
            }

            let c0 = raw[0]
            let c1 = raw[1]
            let c2: UInt8 = len >= 3 ? raw[2] : 0

            // Onset + family classification
            var onset: UInt8 = 0
            var family: UInt8 = 0

            // 3-letter heavy clusters
            if len >= 3 {
                if c0 == 0x73 && c1 == 0x74 && c2 == 0x72 { onset = 40; family = OnsetFamily.s.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // str
                else if c0 == 0x73 && c1 == 0x63 && c2 == 0x72 { onset = 41; family = OnsetFamily.s.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // scr
                else if c0 == 0x73 && c1 == 0x70 && c2 == 0x72 { onset = 42; family = OnsetFamily.s.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // spr
                else if c0 == 0x73 && c1 == 0x70 && c2 == 0x6C { onset = 43; family = OnsetFamily.s.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // spl
                else if c0 == 0x74 && c1 == 0x68 && c2 == 0x72 { onset = 44; family = OnsetFamily.th.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // thr
                else if c0 == 0x73 && c1 == 0x68 && c2 == 0x72 { onset = 45; family = OnsetFamily.sh.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // shr
            }

            // 2-letter digraphs & heavy clusters
            if onset == 0 {
                if c0 == 0x73 && c1 == 0x68 { onset = 20; family = OnsetFamily.sh.rawValue } // sh
                else if c0 == 0x63 && c1 == 0x68 { onset = 21; family = OnsetFamily.ch.rawValue } // ch
                else if c0 == 0x74 && c1 == 0x68 { onset = 22; family = OnsetFamily.th.rawValue } // th
                else if c0 == 0x70 && c1 == 0x68 { onset = 5; family = OnsetFamily.f.rawValue } // ph -> f
                else if c0 == 0x6B && c1 == 0x6E { onset = 15; family = OnsetFamily.n.rawValue } // kn -> n
                else if c0 == 0x77 && c1 == 0x72 { onset = 6; family = OnsetFamily.r.rawValue } // wr -> r
                else if c0 == 0x77 && c1 == 0x68 { onset = 16; family = OnsetFamily.w.rawValue } // wh -> w
                else if c0 == 0x71 && c1 == 0x75 { onset = 23; family = OnsetFamily.k.rawValue } // qu
                else if c0 == 0x74 && c1 == 0x72 { onset = 50; family = OnsetFamily.t.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // tr
                else if c0 == 0x64 && c1 == 0x72 { onset = 51; family = OnsetFamily.d.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // dr
                else if c0 == 0x63 && c1 == 0x72 { onset = 52; family = OnsetFamily.k.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // cr
                else if c0 == 0x67 && c1 == 0x72 { onset = 53; family = OnsetFamily.g.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // gr
                else if c0 == 0x70 && c1 == 0x72 { onset = 54; family = OnsetFamily.p.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // pr
                else if c0 == 0x62 && c1 == 0x72 { onset = 55; family = OnsetFamily.b.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // br
                else if c0 == 0x66 && c1 == 0x72 { onset = 56; family = OnsetFamily.f.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // fr
                else if c0 == 0x70 && c1 == 0x6C { onset = 57; family = OnsetFamily.p.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // pl
                else if c0 == 0x63 && c1 == 0x6C { onset = 58; family = OnsetFamily.k.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // cl
                else if c0 == 0x67 && c1 == 0x6C { onset = 59; family = OnsetFamily.g.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // gl
                else if c0 == 0x62 && c1 == 0x6C { onset = 60; family = OnsetFamily.b.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // bl
                else if c0 == 0x66 && c1 == 0x6C { onset = 61; family = OnsetFamily.f.rawValue; flags |= PhoneticFlag.isHeavyOnsetCluster } // fl
                // Distinct s-cluster onset IDs prevent collapsing "studio" (st-) with plain "same/setup/sound" (s-)
                else if c0 == 0x73 && c1 == 0x74 { onset = 30; family = OnsetFamily.s.rawValue } // st
                else if c0 == 0x73 && c1 == 0x70 { onset = 31; family = OnsetFamily.s.rawValue } // sp
                else if c0 == 0x73 && c1 == 0x6B { onset = 32; family = OnsetFamily.s.rawValue } // sk
                else if c0 == 0x73 && c1 == 0x6C { onset = 33; family = OnsetFamily.s.rawValue } // sl
                else if c0 == 0x73 && c1 == 0x6D { onset = 34; family = OnsetFamily.s.rawValue } // sm
                else if c0 == 0x73 && c1 == 0x6E { onset = 35; family = OnsetFamily.s.rawValue } // sn
                else if c0 == 0x73 && c1 == 0x77 { onset = 36; family = OnsetFamily.s.rawValue } // sw
            }

            // Single-letter onset
            if onset == 0 {
                switch c0 {
                case 0x73: onset = 1; family = OnsetFamily.s.rawValue
                case 0x63:
                    if c1 == 0x65 || c1 == 0x69 || c1 == 0x79 { onset = 1; family = OnsetFamily.s.rawValue }
                    else { onset = 12; family = OnsetFamily.k.rawValue }
                case 0x66: onset = 5; family = OnsetFamily.f.rawValue
                case 0x72: onset = 6; family = OnsetFamily.r.rawValue
                case 0x6C: onset = 7; family = OnsetFamily.l.rawValue
                case 0x70: onset = 8; family = OnsetFamily.p.rawValue
                case 0x62: onset = 9; family = OnsetFamily.b.rawValue
                case 0x74: onset = 10; family = OnsetFamily.t.rawValue
                case 0x64: onset = 11; family = OnsetFamily.d.rawValue
                case 0x6B: onset = 12; family = OnsetFamily.k.rawValue
                case 0x67: onset = 13; family = OnsetFamily.g.rawValue
                case 0x6D: onset = 14; family = OnsetFamily.m.rawValue
                case 0x6E: onset = 15; family = OnsetFamily.n.rawValue
                case 0x77: onset = 16; family = OnsetFamily.w.rawValue
                case 0x68: onset = 17; family = OnsetFamily.h.rawValue
                case 0x6A: onset = 18; family = OnsetFamily.j.rawValue
                case 0x76: onset = 19; family = OnsetFamily.v.rawValue
                case 0x7A: onset = 20; family = OnsetFamily.z.rawValue
                case 0x79: onset = 21; family = OnsetFamily.y.rawValue
                default: break
                }
            }

            // Scan internal phonetic traps in O(len <= 16)
            var hasS = false
            var hasShCh = false
            var liquidCount = 0
            var lastLiquid: UInt8 = 0
            var liquidAlternations = 0

            for idx in 0..<len {
                let ch = raw[idx]
                let next: UInt8 = idx + 1 < len ? raw[idx + 1] : 0
                let next2: UInt8 = idx + 2 < len ? raw[idx + 2] : 0

                // True sibilant shifts (s ↔ sh / ch / tio / cia) — excludes ordinary `th` words like "something" / "this".
                if ch == 0x73 && next == 0x68 { hasShCh = true } // sh
                else if ch == 0x63 && next == 0x68 { hasShCh = true } // ch
                else if ch == 0x74 && next == 0x69 && next2 == 0x6F { hasShCh = true } // tio(n)
                else if ch == 0x63 && next == 0x69 && next2 == 0x61 { hasShCh = true } // cia(l)
                else if ch == 0x73 || ch == 0x78 || ch == 0x7A || (ch == 0x63 && (next == 0x65 || next == 0x69 || next == 0x79)) {
                    hasS = true
                }

                // Heavy clusters: xth, sts, sks, sps, ths, stst, tist (statistics), cifi (specifically)
                if (ch == 0x78 && next == 0x74 && next2 == 0x68) // xth (sixth)
                    || (ch == 0x73 && (next == 0x74 || next == 0x6B || next == 0x70) && next2 == 0x73) // sts/sks/sps
                    || (ch == 0x74 && next == 0x68 && next2 == 0x73) // ths
                    || (idx + 3 < len && ch == 0x73 && next == 0x74 && next2 == 0x73 && raw[idx + 3] == 0x74) // stst
                    || (idx + 3 < len && ch == 0x74 && next == 0x69 && next2 == 0x73 && raw[idx + 3] == 0x74) // tist (statistics)
                    || (idx + 3 < len && ch == 0x63 && next == 0x69 && next2 == 0x66 && raw[idx + 3] == 0x69) { // cifi (specifically)
                    flags |= PhoneticFlag.heavyCluster
                }

                if ch == 0x72 || ch == 0x6C { // r or l
                    liquidCount += 1
                    if lastLiquid != 0 && lastLiquid != ch {
                        liquidAlternations += 1
                    }
                    lastLiquid = ch
                }
            }

            if hasS && hasShCh {
                flags |= PhoneticFlag.internalSibilantShift
            }
            // Require >= 3 liquids with both r and l (catches rural/rurally/regularly/literally, avoids world/early/already).
            if liquidCount >= 3 && liquidAlternations >= 1 {
                flags |= PhoneticFlag.internalLiquidTrap
            }

            return LatinPhonetics(onset: onset, family: family, flags: flags)
        }
    }

    private static let tongueTwisterStopWordKeys: Set<UInt64> = [
        packedKey("a"), packedKey("i"),
        packedKey("an"), packedKey("or"), packedKey("of"),
        packedKey("to"), packedKey("in"), packedKey("on"),
        packedKey("at"), packedKey("by"), packedKey("is"),
        packedKey("be"), packedKey("it"), packedKey("he"),
        packedKey("we"), packedKey("my"), packedKey("as"),
        packedKey("if"), packedKey("so"),
        packedKey("the"), packedKey("and"), packedKey("for"),
        packedKey("are"), packedKey("was"), packedKey("you"),
        packedKey("our"), packedKey("his"), packedKey("her"),
        packedKey("not"), packedKey("but"), packedKey("had"),
        packedKey("has"),
        packedKey("with"), packedKey("were"), packedKey("your"),
        packedKey("have"), packedKey("from")
    ]

    private static func isTongueTwisterStopWord(letterCount: UInt8, packedASCII8: UInt64) -> Bool {
        guard letterCount >= 1 && letterCount <= 4 else { return false }
        let key = (UInt64(letterCount) << 56) | packedASCII8
        return tongueTwisterStopWordKeys.contains(key)
    }

    private static let coordinatingConjunctionMap: [UInt64: String] = [
        packedKey("so"): "so",
        packedKey("or"): "or",
        packedKey("and"): "and",
        packedKey("but"): "but",
        packedKey("yet"): "yet",
        packedKey("when"): "when",
        packedKey("which"): "which",
        packedKey("while"): "while",
        packedKey("where"): "where",
        packedKey("because"): "because",
        packedKey("whereas"): "whereas"
    ]

    private static let packedAlthough = packASCII("although")

    fileprivate static func coordinatingConjunctionLabel(_ tok: RawToken) -> String? {
        if tok.letterCount == 8 {
            return tok.packedASCII8 == packedAlthough ? "although" : nil
        }
        guard tok.letterCount >= 2 && tok.letterCount <= 7 else { return nil }
        return coordinatingConjunctionMap[(UInt64(tok.letterCount) << 56) | tok.packedASCII8]
    }

    private static let nameOrCompanySuffixKeys: Set<UInt64> = [
        packedKey("jr"), packedKey("sr"), packedKey("ii"),
        packedKey("iv"), packedKey("md"),
        packedKey("iii"), packedKey("phd"), packedKey("esq"),
        packedKey("inc"), packedKey("llc"), packedKey("ltd"),
        packedKey("corp")
    ]

    fileprivate static func isNameOrCompanySuffix(_ tok: RawToken) -> Bool {
        guard tok.letterCount >= 2 && tok.letterCount <= 4 else { return false }
        return nameOrCompanySuffixKeys.contains((UInt64(tok.letterCount) << 56) | tok.packedASCII8)
    }

    private struct TrailingPunctInfo {
        let hasTerminal: Bool
        let isSingleDot: Bool
        let isEllipsis: Bool
        let hasTrailingComma: Bool
        let hasTrailingSemi: Bool
        let isDoubleHyphen: Bool
    }

    private static func classifyTrailingPunctuation(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> TrailingPunctInfo {
        if end - start == 2 && buf[start] == 0x2D && buf[start + 1] == 0x2D {
            return TrailingPunctInfo(hasTerminal: false, isSingleDot: false, isEllipsis: false, hasTrailingComma: false, hasTrailingSemi: false, isDoubleHyphen: true)
        }

        // Walk backward past closing quotes/brackets and **bold** emphasis delimiters
        var cursor = end
        while cursor > start {
            if buf[cursor - 1] < 0x80 {
                let b = buf[cursor - 1]
                if b == 0x22 || b == 0x27 || b == 0x29 || b == 0x5D || b == 0x2A { // " ' ) ] *
                    cursor -= 1
                    continue
                }
                break
            } else {
                let prevStart = previousUTF8ScalarStart(buf, before: cursor, floor: start)
                let (scalar, _, _) = decodeUTF8Scalar(buf, at: prevStart)
                if isCloserScalar(scalar) {
                    cursor = prevStart
                    continue
                }
                break
            }
        }

        guard cursor > start else {
            return TrailingPunctInfo(hasTerminal: false, isSingleDot: false, isEllipsis: false, hasTrailingComma: false, hasTrailingSemi: false, isDoubleHyphen: false)
        }

        let lastByte = buf[cursor - 1]
        if lastByte < 0x80 {
            if lastByte == 0x2E { // '.'
                let isEllipsis = cursor - 2 >= start && buf[cursor - 2] == 0x2E
                return TrailingPunctInfo(hasTerminal: !isEllipsis, isSingleDot: !isEllipsis, isEllipsis: isEllipsis, hasTrailingComma: false, hasTrailingSemi: false, isDoubleHyphen: false)
            }
            if lastByte == 0x21 || lastByte == 0x3F { // '!' or '?'
                return TrailingPunctInfo(hasTerminal: true, isSingleDot: false, isEllipsis: false, hasTrailingComma: false, hasTrailingSemi: false, isDoubleHyphen: false)
            }
            if lastByte == 0x2C { // ','
                return TrailingPunctInfo(hasTerminal: false, isSingleDot: false, isEllipsis: false, hasTrailingComma: true, hasTrailingSemi: false, isDoubleHyphen: false)
            }
            if lastByte == 0x3B { // ';'
                return TrailingPunctInfo(hasTerminal: false, isSingleDot: false, isEllipsis: false, hasTrailingComma: false, hasTrailingSemi: true, isDoubleHyphen: false)
            }
            return TrailingPunctInfo(hasTerminal: false, isSingleDot: false, isEllipsis: false, hasTrailingComma: false, hasTrailingSemi: false, isDoubleHyphen: false)
        } else {
            let prevStart = previousUTF8ScalarStart(buf, before: cursor, floor: start)
            let (scalar, _, _) = decodeUTF8Scalar(buf, at: prevStart)
            if scalar == 0x2026 { // '…'
                return TrailingPunctInfo(hasTerminal: false, isSingleDot: false, isEllipsis: true, hasTrailingComma: false, hasTrailingSemi: false, isDoubleHyphen: false)
            }
            if isCJKSentenceTerminal(scalar) || scalar == 0x061F || scalar == 0x06D4 { // '。' '！' '？' '؟' '۔'
                return TrailingPunctInfo(hasTerminal: true, isSingleDot: false, isEllipsis: false, hasTrailingComma: false, hasTrailingSemi: false, isDoubleHyphen: false)
            }
            if scalar == 0xFF0C || scalar == 0x3001 || scalar == 0x060C { // '，' '、' '،'
                return TrailingPunctInfo(hasTerminal: false, isSingleDot: false, isEllipsis: false, hasTrailingComma: true, hasTrailingSemi: false, isDoubleHyphen: false)
            }
            if scalar == 0xFF1B || scalar == 0x061B { // '；' '؛'
                return TrailingPunctInfo(hasTerminal: false, isSingleDot: false, isEllipsis: false, hasTrailingComma: false, hasTrailingSemi: true, isDoubleHyphen: false)
            }
            return TrailingPunctInfo(hasTerminal: false, isSingleDot: false, isEllipsis: false, hasTrailingComma: false, hasTrailingSemi: false, isDoubleHyphen: false)
        }
    }

    private static func isMarkdownBulletToken(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        let len = end - start
        if len == 1 {
            let b = buf[start]
            return b == 0x2D || b == 0x2A || b == 0x23 // '-' '*' '#'
        }
        if len <= 6 && buf[start] == 0x23 { // '##' ... '######'
            for p in start..<end where buf[p] != 0x23 { return false }
            return true
        }
        if len == 3 && buf[start] == 0xE2 && buf[start + 1] == 0x80 && buf[start + 2] == 0xA2 { // '•'
            return true
        }
        return false
    }

    /// Word-boundary, negation-safe pause cue detection (`[pause]`, `[breath]`, `[beat 2s]`,
    /// rejecting `[upbeat]`, `[heartbreaking]`, `[no pause]`, `[don't pause]`).
    fileprivate static func isPauseCueBytes(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        let len = end - start
        guard len >= 4, len <= 256 else { return false }

        var prevWasNegation = false
        var i = start
        while i < end {
            // Skip non-ASCII letters
            while i < end && !isASCIILetter(buf[i]) { i += 1 }
            let wordStart = i
            var packed: UInt64 = 0
            var letterLen: UInt8 = 0
            while i < end && (isASCIILetter(buf[i]) || buf[i] == 0x27) {
                let b = buf[i]
                if isASCIILetter(b) {
                    if letterLen < 8 {
                        packed = (packed << 8) | UInt64(b | 0x20)
                    }
                    if letterLen < 255 { letterLen += 1 }
                }
                i += 1
            }
            guard i > wordStart else { break }

            let isNeg = (letterLen == 2 && packed == packASCII("no"))
                || (letterLen == 4 && packed == packASCII("dont"))
                || (letterLen == 7 && packed == packASCII("without"))

            let isPauseKeyword: Bool
            switch (letterLen, packed) {
            case (4, packASCII("beat")),
                 (5, packASCII("pause")), (5, packASCII("break")),
                 (6, packASCII("breath")), (6, packASCII("inhale")), (6, packASCII("exhale")),
                 (7, packASCII("breathe")), (7, packASCII("silence")):
                isPauseKeyword = true
            default:
                isPauseKeyword = false
            }

            if isPauseKeyword && !prevWasNegation {
                return true
            }
            prevWasNegation = isNeg
        }
        return false
    }

    // MARK: Low-Level UTF-8 & Unicode Scalar Utilities

    @inline(__always)
    fileprivate static func packASCII(_ literal: StaticString) -> UInt64 {
        literal.withUTF8Buffer { buf in
            var value: UInt64 = 0
            let limit = min(8, buf.count)
            for idx in 0..<limit {
                value = (value << 8) | UInt64(buf[idx] | 0x20)
            }
            return value
        }
    }

    @inline(__always)
    fileprivate static func isASCIILetter(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    @inline(__always)
    fileprivate static func utf8LeadStep(_ lead: UInt8) -> (utf8Bytes: Int, utf16Units: Int) {
        if lead < 0x80 { return (1, 1) }
        if (lead & 0xE0) == 0xC0 { return (2, 1) }
        if (lead & 0xF0) == 0xE0 { return (3, 1) }
        if (lead & 0xF8) == 0xF0 { return (4, 2) }
        return (1, 1)
    }

    @inline(__always)
    fileprivate static func decodeUTF8Scalar(_ buf: UnsafeBufferPointer<UInt8>, at index: Int) -> (scalar: UInt32, utf8Bytes: Int, utf16Units: Int) {
        let count = buf.count
        let b0 = buf[index]
        if b0 < 0x80 { return (UInt32(b0), 1, 1) }
        if (b0 & 0xE0) == 0xC0 && index + 1 < count {
            let s = (UInt32(b0 & 0x1F) << 6) | UInt32(buf[index + 1] & 0x3F)
            return (s, 2, 1)
        }
        if (b0 & 0xF0) == 0xE0 && index + 2 < count {
            let s = (UInt32(b0 & 0x0F) << 12) | (UInt32(buf[index + 1] & 0x3F) << 6) | UInt32(buf[index + 2] & 0x3F)
            return (s, 3, 1)
        }
        if (b0 & 0xF8) == 0xF0 && index + 3 < count {
            let s = (UInt32(b0 & 0x07) << 18) | (UInt32(buf[index + 1] & 0x3F) << 12) | (UInt32(buf[index + 2] & 0x3F) << 6) | UInt32(buf[index + 3] & 0x3F)
            return (s, 4, 2)
        }
        return (UInt32(b0), 1, 1)
    }

    @inline(__always)
    private static func previousUTF8ScalarStart(_ buf: UnsafeBufferPointer<UInt8>, before end: Int, floor: Int) -> Int {
        var idx = end - 1
        while idx > floor && (buf[idx] & 0xC0) == 0x80 {
            idx -= 1
        }
        return idx
    }

    @inline(__always)
    fileprivate static func isCJKScalar(_ v: UInt32) -> Bool {
        (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0x20000 && v <= 0x2A6DF)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0x3040 && v <= 0x309F)
            || (v >= 0x30A0 && v <= 0x30FF)
    }

    @inline(__always)
    private static func isCJKSentenceTerminal(_ v: UInt32) -> Bool {
        v == 0x3002 || v == 0xFF01 || v == 0xFF1F // 。 ！ ？
    }

    @inline(__always)
    private static func isCloserScalar(_ v: UInt32) -> Bool {
        v == 0x201D || v == 0x2019 || v == 0x00BB // ” ’ »
            || v == 0x300D || v == 0x300F || v == 0x3011 || v == 0x300B || v == 0xFF09 // 」 』 】 》 ）
    }

    @inline(__always)
    private static func isUnicodeHorizontalSpace(_ v: UInt32) -> Bool {
        v == 0x00A0 || (v >= 0x2000 && v <= 0x200A) || v == 0x202F || v == 0x205F || v == 0x3000
    }

    @inline(__always)
    private static func isIgnoredControlScalar(_ v: UInt32) -> Bool {
        v == 0x200B || v == 0xFEFF // ZWSP, BOM
            || (v >= 0x0080 && v <= 0x009F && v != 0x0085) // C1 controls
            || v == 0x200E || v == 0x200F // LRM, RLM
            || (v >= 0x202A && v <= 0x202E) // Bidi overrides/embeddings
            || (v >= 0x2066 && v <= 0x2069) // Bidi isolates
    }

    @inline(__always)
    private static func isCombiningOrZeroWidthAttach(_ v: UInt32) -> Bool {
        (v >= 0x0300 && v <= 0x036F) // Combining diacritical marks
            || (v >= 0x0591 && v <= 0x05C7) // Hebrew points
            || (v >= 0x064B && v <= 0x065F) || v == 0x0670 // Arabic harakat
            || (v >= 0xFE00 && v <= 0xFE0F) // Variation selectors
            || v == 0x200D // ZWJ
            || (v >= 0x1F3FB && v <= 0x1F3FF) // Emoji skin tone modifiers
    }
}

// MARK: - Deterministic, Idempotent 5-Stage Spoken-Line Formatter

nonisolated enum SpokenLineFormatter {
    static let maxFormattableUTF16Length = 200_000
    static let maxPronunciationHints = 500

    static func format(
        _ text: String,
        selectedUTF16Range: NSRange? = nil,
        configuration: SpeakabilityConfiguration = .default
    ) -> SpokenLineFormatResult {
        let config = configuration.sanitized
        let nsText = text as NSString
        let fullUTF16Length = nsText.length

        guard fullUTF16Length > 0 else {
            return SpokenLineFormatResult(
                targetUTF16Range: NSRange(location: 0, length: 0),
                replacementText: "",
                didChange: false,
                sentencesSplit: 0,
                paragraphBreaksAdded: 0,
                pronunciationHintsAdded: 0,
                wasSkippedDueToSizeLimit: false
            )
        }

        // Validate optional selection range (fail closed on invalid non-nil NSRange).
        let targetRange: NSRange
        if let requested = selectedUTF16Range {
            guard SpeakabilityUTF16Range.isValid(requested, withinUTF16Length: fullUTF16Length) else {
                return SpokenLineFormatResult(
                    targetUTF16Range: NSRange(location: 0, length: 0),
                    replacementText: "",
                    didChange: false,
                    sentencesSplit: 0,
                    paragraphBreaksAdded: 0,
                    pronunciationHintsAdded: 0,
                    wasSkippedDueToSizeLimit: false
                )
            }
            if requested.length == 0 {
                targetRange = NSRange(location: 0, length: fullUTF16Length)
            } else {
                targetRange = snapSelectionRange(requested, in: text, nsText: nsText)
            }
        } else {
            targetRange = NSRange(location: 0, length: fullUTF16Length)
        }

        // Size ceiling check (protects main thread & NSUndoManager snapshot memory)
        if targetRange.length > maxFormattableUTF16Length {
            return SpokenLineFormatResult(
                targetUTF16Range: targetRange,
                replacementText: "",
                didChange: false,
                sentencesSplit: 0,
                paragraphBreaksAdded: 0,
                pronunciationHintsAdded: 0,
                wasSkippedDueToSizeLimit: true
            )
        }

        // Stage 1: Slice and preserve outer whitespace (e.g., triple-click trailing `\n`)
        let rawSlice = nsText.substring(with: targetRange)
        let (leadingWS, innerBody, trailingWS) = splitOuterWhitespace(rawSlice)
        guard !innerBody.isEmpty else {
            return SpokenLineFormatResult(
                targetUTF16Range: targetRange,
                replacementText: rawSlice,
                didChange: false,
                sentencesSplit: 0,
                paragraphBreaksAdded: 0,
                pronunciationHintsAdded: 0,
                wasSkippedDueToSizeLimit: false
            )
        }

        // Stage 2: Normalize line endings (\r\n / \r -> \n) & collapse \n{3,} -> \n\n outside `[stage cues]`
        let normalized = normalizeOutsideCues(innerBody)

        // Stage 3: Unlimited safe breath-run splitting (\n) for any breath run > maxWordsPerSentence
        let (splitText, sentencesSplit) = splitLongBreathRuns(normalized, configuration: config)

        // Stage 4: Wall-of-text paragraph breakup (\n\n) at sentence boundaries (keeping trailing same-line cues attached)
        let (paragraphedText, paragraphBreaksAdded) = breakDenseParagraphs(splitText, configuration: config)

        // Stage 5: Optional pronunciation hints (strictly last, Smart-Follow safe, ASCII-only grammar)
        let finalBody: String
        let hintsAdded: Int
        if config.includePronunciationHints {
            // Check global unclosed `[` before targetRange so hints never close an earlier `[` and silence prose in Smart Follow.
            let unclosedBracketOffset = SpeakabilityAnalyzer.firstUnclosedOpeningBracketUTF16Offset(in: text)
            let blockedByPriorUnclosedBracket = unclosedBracketOffset.map { $0 < targetRange.location } ?? false
            if blockedByPriorUnclosedBracket {
                finalBody = paragraphedText
                hintsAdded = 0
            } else {
                let (hinted, added) = appendPronunciationHints(paragraphedText)
                finalBody = hinted
                hintsAdded = added
            }
        } else {
            finalBody = paragraphedText
            hintsAdded = 0
        }

        let replacement = leadingWS + finalBody + trailingWS
        let didChange = replacement != rawSlice
        return SpokenLineFormatResult(
            targetUTF16Range: targetRange,
            replacementText: replacement,
            didChange: didChange,
            sentencesSplit: didChange ? sentencesSplit : 0,
            paragraphBreaksAdded: didChange ? paragraphBreaksAdded : 0,
            pronunciationHintsAdded: didChange ? hintsAdded : 0,
            wasSkippedDueToSizeLimit: false
        )
    }

    // MARK: Stage 1 — Selection Snapping & Outer Whitespace Preservation

    private static func snapSelectionRange(_ requested: NSRange, in text: String, nsText: NSString) -> NSRange {
        let fullLen = nsText.length
        var snapped = nsText.rangeOfComposedCharacterSequences(for: requested)
        var loc = snapped.location
        var end = snapped.location + snapped.length

        let cueRanges = SpeakabilityAnalyzer.balancedBracketCueRanges(in: text)
        func expandPastCues() {
            for cue in cueRanges {
                let cueStart = cue.location
                let cueEnd = cue.location + cue.length
                if loc > cueStart && loc < cueEnd { loc = cueStart }
                if end > cueStart && end < cueEnd { end = cueEnd }
            }
        }

        // First expand if selection lands inside a balanced `[stage cue]`
        expandPastCues()

        // Expand outward past mid-token splits (so `$|1,200` or `"$1,200"` before `.` stays intact)
        func isBoundaryUnit(_ u: unichar) -> Bool {
            u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0D || u == 0x00A0 || u == 0x3000
        }

        // Only expand loc backward if the character at loc is non-whitespace and the character before it is non-whitespace
        if loc > 0 && loc < fullLen && !isBoundaryUnit(nsText.character(at: loc)) && !isBoundaryUnit(nsText.character(at: loc - 1)) {
            while loc > 0 && !isBoundaryUnit(nsText.character(at: loc - 1)) {
                loc -= 1
            }
        }
        // Only expand end forward if the character before end is non-whitespace and the character at end is non-whitespace
        if end > loc && end < fullLen && !isBoundaryUnit(nsText.character(at: end - 1)) && !isBoundaryUnit(nsText.character(at: end)) {
            while end < fullLen && !isBoundaryUnit(nsText.character(at: end)) {
                end += 1
            }
        }

        // Re-expand past balanced cues in case token expansion walked into `word[pause with spaces]` or `[my cue]world`
        expandPastCues()

        // Re-align composed sequences after token expansion
        snapped = nsText.rangeOfComposedCharacterSequences(for: NSRange(location: loc, length: max(0, end - loc)))
        return SpeakabilityUTF16Range.clamped(snapped, withinUTF16Length: fullLen)
    }

    private static func splitOuterWhitespace(_ text: String) -> (leading: String, body: String, trailing: String) {
        var start = text.startIndex
        while start < text.endIndex && text[start].isWhitespace {
            start = text.index(after: start)
        }
        if start == text.endIndex {
            return (text, "", "")
        }
        var end = text.endIndex
        while end > start {
            let prev = text.index(before: end)
            if text[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return (String(text[..<start]), String(text[start..<end]), String(text[end...]))
    }

    // MARK: Stage 2 — Normalization Outside `[stage cues]`

    private static func normalizeOutsideCues(_ text: String) -> String {
        let cues = SpeakabilityAnalyzer.balancedBracketCueRanges(in: text)
        let nsText = text as NSString
        let fullLen = nsText.length
        var out = ""
        out.reserveCapacity(text.count)

        var cursor = 0
        var cueIndex = 0
        var consecutiveNewlines = 0
        var atLineStart = true

        func isListPrefix(in chars: [Character], from index: Int) -> Bool {
            guard index < chars.count else { return false }
            let ch = chars[index]
            if ch == "-" || ch == "*" || ch == "+" || ch == "•" {
                let next = index + 1
                return next < chars.count && (chars[next] == " " || chars[next] == "\t")
            }
            if ch.isASCII && ch.isNumber {
                var j = index
                while j < chars.count && chars[j].isASCII && chars[j].isNumber {
                    j += 1
                }
                if j < chars.count && (chars[j] == "." || chars[j] == ")") {
                    let afterDelim = j + 1
                    return afterDelim < chars.count && (chars[afterDelim] == " " || chars[afterDelim] == "\t")
                }
            }
            return false
        }

        func emitPlainSegment(_ segment: String) {
            let normalizedCRLF = segment
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\u{2028}", with: "\n")
                .replacingOccurrences(of: "\u{2029}", with: "\n\n")

            let chars = Array(normalizedCRLF)
            var pendingHorizontalSpaces = ""
            var pendingLeadingIndent = ""

            for idx in chars.indices {
                let ch = chars[idx]
                if ch == "\n" {
                    // Drop trailing horizontal spaces and blank-line-only indent before '\n'
                    pendingHorizontalSpaces.removeAll(keepingCapacity: true)
                    pendingLeadingIndent.removeAll(keepingCapacity: true)
                    if consecutiveNewlines < 2 {
                        out.append("\n")
                        consecutiveNewlines += 1
                    }
                    atLineStart = true
                } else if ch == " " || ch == "\t" {
                    if atLineStart {
                        pendingLeadingIndent.append(ch)
                    } else if consecutiveNewlines == 0 {
                        pendingHorizontalSpaces.append(ch)
                    }
                } else {
                    if atLineStart {
                        if !pendingLeadingIndent.isEmpty && isListPrefix(in: chars, from: idx) {
                            out.append(pendingLeadingIndent)
                        }
                        pendingLeadingIndent.removeAll(keepingCapacity: true)
                        atLineStart = false
                    }
                    if !pendingHorizontalSpaces.isEmpty {
                        out.append(pendingHorizontalSpaces)
                        pendingHorizontalSpaces.removeAll(keepingCapacity: true)
                    }
                    out.append(ch)
                    consecutiveNewlines = 0
                }
            }
            if !pendingHorizontalSpaces.isEmpty {
                out.append(pendingHorizontalSpaces)
            }
        }

        while cursor < fullLen {
            if cueIndex < cues.count && cues[cueIndex].location == cursor {
                let cueStr = nsText.substring(with: cues[cueIndex])
                out.append(cueStr)
                consecutiveNewlines = 0
                atLineStart = false
                cursor += cues[cueIndex].length
                cueIndex += 1
            } else {
                let nextCueLoc = cueIndex < cues.count ? cues[cueIndex].location : fullLen
                let seg = nsText.substring(with: NSRange(location: cursor, length: nextCueLoc - cursor))
                emitPlainSegment(seg)
                cursor = nextCueLoc
            }
        }
        return out
    }

    // MARK: Stage 3 — Unlimited Safe Breath-Run Splitting

    private struct Piece {
        let text: String
        let isCue: Bool
        let isPauseCue: Bool
        let isSpoken: Bool
        let isCJK: Bool
        let effectiveWeight: Double
        let hasLeadingSpace: Bool
    }

    private static func splitLongBreathRuns(
        _ text: String,
        configuration config: SpeakabilityConfiguration
    ) -> (String, Int) {
        // Process each existing line independently while preserving blank lines (`\n\n`).
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var outputLines: [String] = []
        outputLines.reserveCapacity(lines.count + 8)
        var splitCount = 0

        for lineSub in lines {
            let line = String(lineSub)
            if line.isEmpty || isATXHeadingLine(line) || isMarkdownListItemLine(line) {
                outputLines.append(line)
                continue
            }
            let (formattedLine, lineSplits) = splitLineIntoBreathRuns(line, configuration: config)
            outputLines.append(formattedLine)
            splitCount += lineSplits
        }
        return (outputLines.joined(separator: "\n"), splitCount)
    }

    private static func splitLineIntoBreathRuns(
        _ line: String,
        configuration config: SpeakabilityConfiguration
    ) -> (String, Int) {
        let pieces = tokenizeLineForFormatting(line)
        guard !pieces.isEmpty else { return (line, 0) }

        // Partition line into segments separated by sentence-ending tokens or pause cues.
        var segments: [[Piece]] = []
        var current: [Piece] = []
        for idx in 0..<pieces.count {
            let piece = pieces[idx]
            current.append(piece)
            let closesRun = piece.isPauseCue || pieceEndsSentence(pieces, index: idx)
            if closesRun {
                segments.append(current)
                current = []
            }
        }
        if !current.isEmpty {
            segments.append(current)
        }

        // Format each breath segment iteratively until every sub-segment is <= maxWordsPerSentence.
        var result = ""
        result.reserveCapacity(line.count + 16)
        var totalSplits = 0

        for (segIdx, seg) in segments.enumerated() {
            let (subLines, splits) = recursivelySplitBreathSegment(seg, configuration: config)
            totalSplits += splits
            for (subIdx, sub) in subLines.enumerated() {
                let rendered = renderPieces(sub)
                if subIdx > 0 {
                    result.append("\n")
                } else if segIdx > 0 && !result.isEmpty && !result.hasSuffix("\n") {
                    if sub.first?.hasLeadingSpace == true {
                        result.append(" ")
                    }
                }
                result.append(rendered)
            }
        }
        return (result, totalSplits)
    }

    private static func recursivelySplitBreathSegment(
        _ segment: [Piece],
        configuration config: SpeakabilityConfiguration
    ) -> ([[Piece]], Int) {
        var stack: [[Piece]] = [segment]
        var finished: [[Piece]] = []
        var splits = 0

        while let current = stack.popLast() {
            let totalEffective = current.reduce(0.0) { $0 + $1.effectiveWeight }
            if totalEffective <= Double(config.maxWordsPerSentence) || current.count < 2 {
                finished.append(current)
                continue
            }

            guard let splitIdx = bestFormatSplitIndex(in: current, totalEffective: totalEffective, configuration: config),
                  splitIdx > 0 && splitIdx < current.count else {
                finished.append(current)
                continue
            }

            let left = Array(current[..<splitIdx])
            let right = Array(current[splitIdx...])
            splits += 1
            // Push right then left onto LIFO stack so left is popped first in O(1)
            stack.append(right)
            stack.append(left)
        }

        return (finished, splits)
    }

    /// Returns the piece index `k` (`0 < k < pieces.count`) where a `\n` should be inserted BEFORE `pieces[k]`.
    private static func bestFormatSplitIndex(
        in pieces: [Piece],
        totalEffective: Double,
        configuration config: SpeakabilityConfiguration
    ) -> Int? {
        let minSide = max(3.0, min(5.0, Double(config.maxWordsPerSentence) / 4.0))
        let targetMid = totalEffective / 2.0

        var bestPriority = Int.max
        var bestDistance = Double.greatestFiniteMagnitude
        var bestIdx: Int?

        func consider(priority: Int, idx: Int, leftWeight: Double, rightWeight: Double) {
            guard idx > 0 && idx < pieces.count else { return }
            guard leftWeight >= minSide && rightWeight >= minSide else { return }
            let dist = abs(leftWeight - targetMid)
            if priority < bestPriority || (priority == bestPriority && dist < bestDistance) {
                bestPriority = priority
                bestDistance = dist
                bestIdx = idx
            }
        }

        var leftWeight = 0.0
        for idx in 0..<pieces.count {
            let p = pieces[idx]
            let rightIncludingCurrent = totalEffective - leftWeight

            // Priority 4: bare conjunction BEFORE current piece
            if idx > 0 && p.isSpoken && !p.isCue {
                if isFormattingConjunction(p.text) {
                    consider(priority: 4, idx: idx, leftWeight: leftWeight, rightWeight: rightIncludingCurrent)
                }
            }

            leftWeight += p.effectiveWeight
            let rightAfterCurrent = totalEffective - leftWeight
            guard idx + 1 < pieces.count else { continue }
            let next = pieces[idx + 1]

            // Never break right before a CJK/quote closer-only token or immediately before a cue if splitting breaks cue attachment
            if !p.isCue {
                let stripped = strippingTrailingClosers(p.text)
                if stripped.hasSuffix(";") || stripped.hasSuffix("；") || stripped.hasSuffix("؛")
                    || stripped.hasSuffix("—") || stripped.hasSuffix("——") || p.text == "--" {
                    consider(priority: 1, idx: idx + 1, leftWeight: leftWeight, rightWeight: rightAfterCurrent)
                } else if stripped.hasSuffix(",") || stripped.hasSuffix("，") || stripped.hasSuffix("、") || stripped.hasSuffix("،") {
                    if !isSuffixToken(next.text) {
                        let nextIsConj = isFormattingConjunction(next.text)
                        let isOxfordList = nextIsConj && looksLikeOxfordListItem(pieces, commaIndex: idx)
                        let priority = nextIsConj ? (isOxfordList ? 4 : 2) : 3
                        consider(priority: priority, idx: idx + 1, leftWeight: leftWeight, rightWeight: rightAfterCurrent)
                    }
                }
            }

            // Priority 5: clean midpoint fallback (between words or CJK tokens)
            consider(priority: 5, idx: idx + 1, leftWeight: leftWeight, rightWeight: rightAfterCurrent)
        }

        if let bestIdx {
            return bestIdx
        }

        // Ultra-short minSide fallback (e.g., 2 giant tokens or tight threshold): split strictly at midpoint
        guard pieces.count >= 2 else { return nil }
        return max(1, min(pieces.count - 1, pieces.count / 2))
    }

    private static func looksLikeOxfordListItem(_ pieces: [Piece], commaIndex: Int) -> Bool {
        // Check if 1-2 spoken words earlier there was another comma-terminated token (`one, two, and three`)
        let lookbackStart = max(0, commaIndex - 2)
        for i in lookbackStart..<commaIndex {
            let s = strippingTrailingClosers(pieces[i].text)
            if s.hasSuffix(",") || s.hasSuffix("，") || s.hasSuffix("、") {
                return true
            }
        }
        return false
    }

    // MARK: Stage 4 — Wall-of-Text Paragraph Breakup (`\n\n`)

    private static func breakDenseParagraphs(
        _ text: String,
        configuration config: SpeakabilityConfiguration
    ) -> (String, Int) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var outLines: [String] = []
        outLines.reserveCapacity(lines.count + 8)
        var breaksAdded = 0

        for lineSub in lines {
            let line = String(lineSub)
            if line.isEmpty || isATXHeadingLine(line) || isMarkdownListItemLine(line) {
                outLines.append(line)
                continue
            }
            let (broken, added) = breakSingleDenseLineAtSentences(line, configuration: config)
            outLines.append(broken)
            breaksAdded += added
        }

        return (outLines.joined(separator: "\n"), breaksAdded)
    }

    private static func breakSingleDenseLineAtSentences(
        _ line: String,
        configuration config: SpeakabilityConfiguration
    ) -> (String, Int) {
        let pieces = tokenizeLineForFormatting(line)
        guard !pieces.isEmpty else { return (line, 0) }

        // Group into sentence chunks, keeping any immediately trailing same-line `[cue]` attached to the ending sentence.
        var sentences: [[Piece]] = []
        var current: [Piece] = []
        var idx = 0
        while idx < pieces.count {
            let p = pieces[idx]
            current.append(p)
            if pieceEndsSentence(pieces, index: idx) {
                // Keep trailing same-line `[cue]` attached to this sentence (e.g., `"audience. [smile]"`)
                while idx + 1 < pieces.count && pieces[idx + 1].isCue {
                    idx += 1
                    current.append(pieces[idx])
                }
                sentences.append(current)
                current = []
            }
            idx += 1
        }
        if !current.isEmpty {
            sentences.append(current)
        }
        guard sentences.count > 1 else { return (line, 0) }

        // Check if uninterrupted runs between pause cues exceed maxLinesPerParagraph using exact Analyzer visual-line formula.
        func pieceVisualColumns(_ piece: Piece) -> Int {
            guard !piece.isCue else { return 0 }
            var cols = 0
            for scalar in piece.text.unicodeScalars {
                let v = scalar.value
                if (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF)
                    || (v >= 0x3040 && v <= 0x30FF) || (v >= 0xAC00 && v <= 0xD7AF)
                    || (v >= 0x20000 && v <= 0x2FA1F) {
                    cols += 2
                } else {
                    cols += 1
                }
            }
            return cols
        }

        // First verify the line actually has a dense run > maxLinesPerParagraph without a pause cue
        var maxRunLines = 0
        var probeWords = 0.0
        var probeCols = 0
        for p in pieces {
            if p.isPauseCue {
                let lines = SpeakabilityAnalyzer.estimateVisualLines(
                    effectiveWords: probeWords,
                    visualColumns: probeCols,
                    wordsPerVisualLine: config.wordsPerVisualLine
                )
                maxRunLines = max(maxRunLines, lines)
                probeWords = 0
                probeCols = 0
            } else if !p.isCue {
                probeWords += p.effectiveWeight
                probeCols += pieceVisualColumns(p)
            }
        }
        maxRunLines = max(
            maxRunLines,
            SpeakabilityAnalyzer.estimateVisualLines(
                effectiveWords: probeWords,
                visualColumns: probeCols,
                wordsPerVisualLine: config.wordsPerVisualLine
            )
        )
        guard maxRunLines > config.maxLinesPerParagraph else { return (line, 0) }

        var result = ""
        result.reserveCapacity(line.count + 16)
        var runWords = 0.0
        var runCols = 0
        var breaksAdded = 0

        for (sIdx, sentence) in sentences.enumerated() {
            let sWords = sentence.reduce(0.0) { $0 + ($1.isCue ? 0.0 : $1.effectiveWeight) }
            let sCols = sentence.reduce(0) { $0 + pieceVisualColumns($1) }
            let sContainsPause = sentence.contains(where: \.isPauseCue)

            if sIdx > 0 {
                let combinedLines = SpeakabilityAnalyzer.estimateVisualLines(
                    effectiveWords: runWords + sWords,
                    visualColumns: runCols + sCols,
                    wordsPerVisualLine: config.wordsPerVisualLine
                )
                if runWords > 0 && combinedLines > config.maxLinesPerParagraph {
                    result.append("\n\n")
                    breaksAdded += 1
                    runWords = 0
                    runCols = 0
                } else if sentence.first?.hasLeadingSpace == true {
                    result.append(" ")
                }
            }
            result.append(renderPieces(sentence))
            if sContainsPause {
                // Only count words/columns after the last pause cue in this sentence
                var tailWords = 0.0
                var tailCols = 0
                for p in sentence.reversed() {
                    if p.isPauseCue { break }
                    if !p.isCue {
                        tailWords += p.effectiveWeight
                        tailCols += pieceVisualColumns(p)
                    }
                }
                runWords = tailWords
                runCols = tailCols
            } else {
                runWords += sWords
                runCols += sCols
            }
        }
        return (result, breaksAdded)
    }

    // MARK: Stage 5 — Optional Smart-Follow-Safe Pronunciation Hints (ASCII-Only Grammar)

    private static func appendPronunciationHints(_ text: String) -> (String, Int) {
        let cues = SpeakabilityAnalyzer.balancedBracketCueRanges(in: text)
        let nsText = text as NSString
        let fullLen = nsText.length
        guard fullLen > 0 else { return (text, 0) }

        var result = ""
        result.reserveCapacity(text.count + 64)
        var cursor = 0
        var cueIdx = 0
        var hintsAdded = 0
        var encounteredUnclosedBracket = false

        while cursor < fullLen {
            // Preserve balanced `[stage cues]` verbatim
            if cueIdx < cues.count && cues[cueIdx].location == cursor {
                result.append(nsText.substring(with: cues[cueIdx]))
                cursor += cues[cueIdx].length
                cueIdx += 1
                continue
            }

            let nextCueStart = cueIdx < cues.count ? cues[cueIdx].location : fullLen
            let seg = nsText.substring(with: NSRange(location: cursor, length: nextCueStart - cursor))
            if encounteredUnclosedBracket {
                result.append(seg)
            } else {
                let startsAtLineStart = cursor == 0 || nsText.character(at: cursor - 1) == 0x0A || nsText.character(at: cursor - 1) == 0x0D
                let followedDirectlyByCue = nextCueStart < fullLen
                let (processed, added, sawUnclosed) = annotateNumbersPreservingATXHeadings(
                    seg,
                    startsAtLineStart: startsAtLineStart,
                    followedDirectlyByCue: followedDirectlyByCue,
                    remainingBudget: max(0, maxPronunciationHints - hintsAdded)
                )
                result.append(processed)
                hintsAdded += added
                if sawUnclosed {
                    encounteredUnclosedBracket = true
                }
            }
            cursor = nextCueStart
        }

        return (result, hintsAdded)
    }

    private static func annotateNumbersPreservingATXHeadings(
        _ segment: String,
        startsAtLineStart: Bool,
        followedDirectlyByCue: Bool,
        remainingBudget: Int
    ) -> (String, Int, Bool) {
        guard !segment.isEmpty else { return (segment, 0, false) }
        let lines = segment.split(separator: "\n", omittingEmptySubsequences: false)
        var out = ""
        out.reserveCapacity(segment.count + 32)
        var totalAdded = 0
        var sawUnclosed = false

        for (idx, lineSub) in lines.enumerated() {
            if idx > 0 { out.append("\n") }
            let line = String(lineSub)
            if sawUnclosed {
                out.append(line)
                continue
            }
            let atLineStart = (idx > 0) || startsAtLineStart
            if atLineStart && isATXHeadingLine(line) {
                out.append(line)
                if line.contains("[") { sawUnclosed = true }
                continue
            }
            let isLastLine = (idx == lines.count - 1)
            let (processed, added, lineSawUnclosed) = annotateNumbersInPlainSegment(
                line,
                followedDirectlyByCue: isLastLine && followedDirectlyByCue,
                remainingBudget: max(0, remainingBudget - totalAdded)
            )
            out.append(processed)
            totalAdded += added
            if lineSawUnclosed { sawUnclosed = true }
        }
        return (out, totalAdded, sawUnclosed)
    }

    private static func annotateNumbersInPlainSegment(
        _ segment: String,
        followedDirectlyByCue: Bool,
        remainingBudget: Int
    ) -> (String, Int, Bool) {
        guard remainingBudget > 0, !segment.isEmpty else {
            return (segment, 0, segment.contains("["))
        }

        var out = ""
        out.reserveCapacity(segment.count + 32)
        var added = 0
        var sawUnclosedBracket = false
        let chars = Array(segment)
        let n = chars.count
        var i = 0

        while i < n {
            if chars[i].isWhitespace {
                out.append(chars[i])
                i += 1
                continue
            }

            let tokStart = i
            while i < n && !chars[i].isWhitespace {
                if chars[i] == "[" {
                    // Balanced `[...]` cues were already sliced out, so any `[` in a plain segment is unclosed.
                    sawUnclosedBracket = true
                }
                i += 1
            }
            let rawToken = String(chars[tokStart..<i])
            out.append(rawToken)

            // Never emit hints once an unclosed `[` appears, or Smart Follow would treat prose up to `]` as a cue.
            if sawUnclosedBracket || added >= remainingBudget { continue }

            // Check if token is already followed on the same line by `[` (idempotency guard!)
            var look = i
            while look < n && (chars[look] == " " || chars[look] == "\t") {
                look += 1
            }
            let alreadyFollowedByCue = (look < n && chars[look] == "[")
                || (look == n && followedDirectlyByCue)
            if alreadyFollowedByCue { continue }

            if let hint = spokenPronunciationHint(forToken: rawToken) {
                out.append(" [")
                out.append(hint)
                out.append("]")
                added += 1
            }
        }
        return (out, added, sawUnclosedBracket)
    }

    /// Strict ASCII-only parser generating Smart-Follow-aligned lowercase ASCII spoken phrasing
    /// for currency (`$1,200`, `$1,200.50`, `-$50`, `$4.5M`, `€250`, `£99`), percentages (`42.5%`),
    /// and strict comma-grouped bare numbers (`2,500`, `1,000,000`). Excludes `4K`, `8K`, `100m`,
    /// `2026`, `16:9`, `24/7`, `60fps`, `1st`, `v1.12.0`, URLs, timecodes, dates, and non-ASCII digits.
    static func spokenPronunciationHint(forToken rawToken: String) -> String? {
        // Strip outer brackets/quotes/trailing punctuation for parsing (original token + punctuation stay intact!)
        var core = rawToken
        while let first = core.first, first == "(" || first == "\"" || first == "'" || first == "“" || first == "‘" {
            core.removeFirst()
        }
        while let last = core.last,
              last == "." || last == "," || last == ";" || last == ":" || last == "!" || last == "?"
              || last == ")" || last == "\"" || last == "'" || last == "”" || last == "’" {
            core.removeLast()
        }
        guard !core.isEmpty, core.count <= 24 else { return nil }
        // Reject URLs, ratios, dates, timecodes, slashes, hashtags, version prefixes
        if core.contains("/") || core.contains(":") || core.contains("@") || core.contains("#") || core.contains("_") {
            return nil
        }

        // Optional leading minus sign (`-` or Unicode minus `−` U+2212)
        var isNegative = false
        if core.hasPrefix("-") {
            isNegative = true
            core.removeFirst()
        } else if core.hasPrefix("\u{2212}") {
            isNegative = true
            core.removeFirst()
        }
        guard !core.isEmpty else { return nil }

        // Optional currency prefix (`$`, `€`, `£`, `¥`)
        let currencySingular: String?
        let currencyPlural: String?
        let subunitSingular: String?
        let subunitPlural: String?
        switch core.first {
        case "$":
            currencySingular = "dollar"; currencyPlural = "dollars"
            subunitSingular = "cent"; subunitPlural = "cents"
            core.removeFirst()
        case "€":
            currencySingular = "euro"; currencyPlural = "euros"
            subunitSingular = "cent"; subunitPlural = "cents"
            core.removeFirst()
        case "£":
            currencySingular = "pound"; currencyPlural = "pounds"
            subunitSingular = "penny"; subunitPlural = "pence"
            core.removeFirst()
        case "¥":
            currencySingular = "yen"; currencyPlural = "yen"
            subunitSingular = nil; subunitPlural = nil
            core.removeFirst()
        default:
            currencySingular = nil; currencyPlural = nil
            subunitSingular = nil; subunitPlural = nil
        }

        // Reject `$-5` or double sign
        if core.hasPrefix("-") || core.hasPrefix("+") || core.isEmpty { return nil }

        // Check percentage suffix (only when not currency)
        let isPercent: Bool
        if currencySingular == nil && core.hasSuffix("%") {
            isPercent = true
            core.removeLast()
        } else {
            isPercent = false
        }
        guard !core.isEmpty else { return nil }

        // Optional scale suffix ONLY when currency is present (prevents false positives on `4K`, `8K`, `100m`!)
        var scaleWord: String? = nil
        if currencySingular != nil {
            let lower = core.lowercased()
            if lower.hasSuffix("bn") && core.count > 2 {
                scaleWord = "billion"
                core.removeLast(2)
            } else if let last = lower.last, core.count > 1 {
                switch last {
                case "k": scaleWord = "thousand"; core.removeLast()
                case "m": scaleWord = "million"; core.removeLast()
                case "b": scaleWord = "billion"; core.removeLast()
                case "t": scaleWord = "trillion"; core.removeLast()
                default: break
                }
            }
        }
        guard !core.isEmpty else { return nil }

        // Split integer & optional decimal part strictly on ASCII `.`
        let dotParts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard dotParts.count == 1 || dotParts.count == 2 else { return nil }
        let intPartStr = String(dotParts[0])
        let fracPartStr: String? = dotParts.count == 2 ? String(dotParts[1]) : nil

        // Strictly require ASCII digits (`0`...`9`) + valid comma grouping
        let hasComma = intPartStr.contains(",")
        if hasComma {
            guard isValidCommaGroupedASCIIInteger(intPartStr) else { return nil }
        } else {
            guard isPureASCIIDigits(intPartStr) else { return nil }
            // Reject leading multi-zeros like `007` (allow `"0"`)
            if intPartStr.count > 1 && intPartStr.hasPrefix("0") { return nil }
        }

        // Bare numbers (no currency, no `%`) MUST have valid comma grouping (`2,500`, `1,000,000`)
        // so years (`2026`), models (`4090`), and small standalone numbers are never annotated.
        if currencySingular == nil && !isPercent {
            guard hasComma, fracPartStr == nil else { return nil }
        }

        let digitsOnly = hasComma ? intPartStr.replacingOccurrences(of: ",", with: "") : intPartStr
        guard !digitsOnly.isEmpty, digitsOnly.count <= 12, let intValue = Int(digitsOnly), intValue >= 0, intValue <= 999_999_999_999 else {
            return nil
        }

        if let frac = fracPartStr {
            guard !frac.isEmpty, frac.count <= 2, isPureASCIIDigits(frac) else { return nil }
        }

        var words: [String] = []
        if isNegative { words.append("minus") }

        let mainNumberWords = spellNonNegativeInteger(intValue)
        if let scaleWord {
            // e.g. `$4.5M` -> `four point five million dollars`
            words.append(mainNumberWords)
            if let frac = fracPartStr {
                words.append("point")
                for d in frac {
                    words.append(spellDigitChar(d))
                }
            }
            words.append(scaleWord)
            if let plural = currencyPlural { words.append(plural) }
        } else if let singular = currencySingular, let plural = currencyPlural {
            // Currency without scale suffix: handle cents cleanly (`$1,200.50`, `$1.00`, `$0.00`)
            if let frac = fracPartStr, frac.count == 2, let cents = Int(frac), cents > 0,
               let subS = subunitSingular, let subP = subunitPlural {
                if intValue > 0 {
                    words.append(mainNumberWords)
                    words.append(intValue == 1 ? singular : plural)
                    words.append("and")
                }
                words.append(spellNonNegativeInteger(cents))
                words.append(cents == 1 ? subS : subP)
            } else if let frac = fracPartStr, frac.count == 1, let tenths = Int(frac), tenths > 0,
                      let subS = subunitSingular, let subP = subunitPlural {
                let cents = tenths * 10
                if intValue > 0 {
                    words.append(mainNumberWords)
                    words.append(intValue == 1 ? singular : plural)
                    words.append("and")
                }
                words.append(spellNonNegativeInteger(cents))
                words.append(cents == 1 ? subS : subP)
            } else {
                words.append(mainNumberWords)
                words.append(intValue == 1 ? singular : plural)
            }
        } else if isPercent {
            words.append(mainNumberWords)
            if let frac = fracPartStr {
                words.append("point")
                for d in frac {
                    words.append(spellDigitChar(d))
                }
            }
            words.append("percent")
        } else {
            words.append(mainNumberWords)
        }

        return words.joined(separator: " ")
    }

    private static func isPureASCIIDigits(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        for b in s.utf8 {
            if b < 0x30 || b > 0x39 { return false }
        }
        return true
    }

    private static func isValidCommaGroupedASCIIInteger(_ s: String) -> Bool {
        let groups = s.split(separator: ",", omittingEmptySubsequences: false)
        guard groups.count >= 2 else { return false }
        let first = String(groups[0])
        guard (1...3).contains(first.count), isPureASCIIDigits(first), !first.hasPrefix("0") else { return false }
        for g in groups.dropFirst() {
            let gs = String(g)
            guard gs.count == 3, isPureASCIIDigits(gs) else { return false }
        }
        return true
    }

    private static let smallNumbers = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
        "seventeen", "eighteen", "nineteen"
    ]
    private static let tensWords = [
        "", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"
    ]

    private static func spellDigitChar(_ ch: Character) -> String {
        guard let ascii = ch.asciiValue, ascii >= 0x30 && ascii <= 0x39 else { return "zero" }
        return smallNumbers[Int(ascii - 0x30)]
    }

    private static func spellNonNegativeInteger(_ value: Int) -> String {
        guard value >= 0 else { return "zero" }
        if value < 20 { return smallNumbers[value] }
        if value < 100 {
            let t = tensWords[value / 10]
            let r = value % 10
            return r == 0 ? t : "\(t)-\(smallNumbers[r])"
        }
        if value < 1_000 {
            let h = "\(smallNumbers[value / 100]) hundred"
            let r = value % 100
            return r == 0 ? h : "\(h) \(spellNonNegativeInteger(r))"
        }
        let scales: [(Int, String)] = [
            (1_000_000_000, "billion"),
            (1_000_000, "million"),
            (1_000, "thousand")
        ]
        var remaining = value
        var parts: [String] = []
        for (unit, name) in scales where remaining >= unit {
            parts.append("\(spellNonNegativeInteger(remaining / unit)) \(name)")
            remaining %= unit
        }
        if remaining > 0 {
            parts.append(spellNonNegativeInteger(remaining))
        }
        return parts.joined(separator: " ")
    }

    // MARK: Formatter Tokenization & Helpers

    private static func tokenizeLineForFormatting(_ line: String) -> [Piece] {
        let cues = SpeakabilityAnalyzer.balancedBracketCueRanges(in: line)
        let nsLine = line as NSString
        let fullLen = nsLine.length
        var pieces: [Piece] = []
        var cursor = 0
        var cueIdx = 0

        while cursor < fullLen {
            var hadSpace = false
            while cursor < fullLen {
                let u = nsLine.character(at: cursor)
                if u == 0x20 || u == 0x09 || u == 0x00A0 || u == 0x3000 {
                    hadSpace = true
                    cursor += 1
                } else {
                    break
                }
            }
            guard cursor < fullLen else { break }

            if cueIdx < cues.count && cues[cueIdx].location == cursor {
                let cueStr = nsLine.substring(with: cues[cueIdx])
                let bytes = Array(cueStr.utf8)
                let isPause = bytes.withUnsafeBufferPointer { buf in
                    buf.count >= 2 && SpeakabilityAnalyzer.isPauseCueBytes(buf, start: 1, end: buf.count - 1)
                }
                pieces.append(Piece(
                    text: cueStr,
                    isCue: true,
                    isPauseCue: isPause,
                    isSpoken: false,
                    isCJK: false,
                    effectiveWeight: 0,
                    hasLeadingSpace: hadSpace
                ))
                cursor += cues[cueIdx].length
                cueIdx += 1
                continue
            }

            let nextCueLoc = cueIdx < cues.count ? cues[cueIdx].location : fullLen
            let segStart = cursor
            while cursor < nextCueLoc {
                let u = nsLine.character(at: cursor)
                if u == 0x20 || u == 0x09 || u == 0x00A0 || u == 0x3000 { break }
                cursor += 1
            }
            let rawWord = nsLine.substring(with: NSRange(location: segStart, length: cursor - segStart))
            if rawWord.unicodeScalars.contains(where: { SpeakabilityAnalyzer.isCJKScalar($0.value) }) {
                var isFirstInCluster = true
                var pending = ""
                for ch in rawWord {
                    let isCJKChar = ch.unicodeScalars.first.map { SpeakabilityAnalyzer.isCJKScalar($0.value) } ?? false
                    if isCJKChar {
                        if !pending.isEmpty {
                            let spoken = pending.contains { $0.isLetter || $0.isNumber }
                            pieces.append(Piece(
                                text: pending,
                                isCue: false,
                                isPauseCue: false,
                                isSpoken: spoken,
                                isCJK: false,
                                effectiveWeight: spoken ? 1.0 : 0.0,
                                hasLeadingSpace: isFirstInCluster && hadSpace
                            ))
                            pending = ""
                            isFirstInCluster = false
                        }
                        pieces.append(Piece(
                            text: String(ch),
                            isCue: false,
                            isPauseCue: false,
                            isSpoken: true,
                            isCJK: true,
                            effectiveWeight: 0.55,
                            hasLeadingSpace: isFirstInCluster && hadSpace
                        ))
                        isFirstInCluster = false
                    } else if let last = pieces.last, last.isCJK && !ch.isLetter && !ch.isNumber {
                        // Attach trailing CJK/ASCII punctuation to preceding CJK scalar piece
                        let merged = Piece(
                            text: last.text + String(ch),
                            isCue: false,
                            isPauseCue: false,
                            isSpoken: true,
                            isCJK: true,
                            effectiveWeight: last.effectiveWeight,
                            hasLeadingSpace: last.hasLeadingSpace
                        )
                        pieces[pieces.count - 1] = merged
                    } else {
                        pending.append(ch)
                    }
                }
                if !pending.isEmpty {
                    let spoken = pending.contains { $0.isLetter || $0.isNumber }
                    pieces.append(Piece(
                        text: pending,
                        isCue: false,
                        isPauseCue: false,
                        isSpoken: spoken,
                        isCJK: false,
                        effectiveWeight: spoken ? 1.0 : 0.0,
                        hasLeadingSpace: isFirstInCluster && hadSpace
                    ))
                }
            } else {
                let spoken = rawWord.contains { $0.isLetter || $0.isNumber }
                pieces.append(Piece(
                    text: rawWord,
                    isCue: false,
                    isPauseCue: false,
                    isSpoken: spoken,
                    isCJK: false,
                    effectiveWeight: spoken ? 1.0 : 0.0,
                    hasLeadingSpace: hadSpace
                ))
            }
        }
        return pieces
    }

    private static func renderPieces(_ pieces: [Piece]) -> String {
        var out = ""
        for (idx, p) in pieces.enumerated() {
            if idx > 0 && p.hasLeadingSpace {
                out.append(" ")
            }
            out.append(p.text)
        }
        return out
    }

    private static func pieceEndsSentence(_ pieces: [Piece], index: Int) -> Bool {
        let p = pieces[index]
        guard !p.isCue else { return false }
        let stripped = strippingTrailingClosers(p.text)
        guard let last = stripped.last else { return false }
        if last == "!" || last == "?" || last == "。" || last == "！" || last == "？" || last == "؟" || last == "۔" {
            // Mid-sentence parenthetical like "(really!) she said" does not end the sentence.
            if p.text.hasSuffix(")"), let next = nextSpokenPiece(in: pieces, after: index),
               let firstLetter = next.text.first(where: \.isLetter), firstLetter.isLowercase {
                return false
            }
            return true
        }
        guard last == "." else { return false }
        // Reject ellipses (`...`) and numbered lists (`1.`)
        if stripped.hasSuffix("..") { return false }
        let bare = String(stripped.dropLast()).lowercased()
        if !bare.isEmpty && bare.allSatisfy({ $0.isASCII && $0.isNumber }) && bare.count <= 3 && index == 0 {
            return false
        }
        // Tier A: pre-nominal abbreviations, months, and street suffixes
        let tierA: Set<String> = [
            "dr", "mr", "mrs", "ms", "prof", "rev", "sen", "rep", "gov", "gen",
            "col", "capt", "lt", "sgt", "st", "mt", "ft", "no", "fig", "vol",
            "ch", "vs", "v", "e.g", "i.e", "approx", "est", "dept",
            "ave", "blvd", "rd",
            "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec"
        ]
        if tierA.contains(bare) { return false }
        if bare.count == 1 && p.text.first?.isUppercase == true { return false }

        // Tier B: sentence-final-capable abbreviations (only end sentence at line end or before capitalized starter)
        let tierB: Set<String> = [
            "etc", "inc", "co", "corp", "ltd", "llc", "jr", "sr",
            "ph.d", "a.m", "p.m", "u.s", "u.k", "u.s.a", "a.i"
        ]
        if tierB.contains(bare) {
            guard let next = nextSpokenPiece(in: pieces, after: index) else { return true }
            if let firstLetter = next.text.first(where: \.isLetter) {
                return firstLetter.isUppercase
            }
            return false
        }
        return true
    }

    private static func nextSpokenPiece(in pieces: [Piece], after index: Int) -> Piece? {
        var j = index + 1
        while j < pieces.count {
            if !pieces[j].isCue { return pieces[j] }
            j += 1
        }
        return nil
    }

    private static func isATXHeadingLine(_ line: String) -> Bool {
        let bytes = Array(line.utf8)
        let n = bytes.count
        var i = 0
        var leadingSpaces = 0
        while i < n && bytes[i] == 0x20 && leadingSpaces < 4 {
            i += 1
            leadingSpaces += 1
        }
        guard leadingSpaces <= 3 else { return false }
        var hashes = 0
        while i < n && bytes[i] == 0x23 && hashes < 7 {
            i += 1
            hashes += 1
        }
        guard (1...6).contains(hashes), i < n, (bytes[i] == 0x20 || bytes[i] == 0x09) else {
            return false
        }
        var titleStart = i
        while titleStart < n && (bytes[titleStart] == 0x20 || bytes[titleStart] == 0x09) {
            titleStart += 1
        }
        var titleEnd = n
        while titleEnd > titleStart && (bytes[titleEnd - 1] == 0x20 || bytes[titleEnd - 1] == 0x09) {
            titleEnd -= 1
        }
        if titleEnd > titleStart && bytes[titleEnd - 1] == 0x23 {
            var closeScan = titleEnd
            while closeScan > titleStart && bytes[closeScan - 1] == 0x23 {
                closeScan -= 1
            }
            if closeScan == titleStart || bytes[closeScan - 1] == 0x20 || bytes[closeScan - 1] == 0x09 {
                while closeScan > titleStart && (bytes[closeScan - 1] == 0x20 || bytes[closeScan - 1] == 0x09) {
                    closeScan -= 1
                }
                titleEnd = closeScan
            }
        }
        return titleEnd > titleStart
    }

    private static func isMarkdownListItemLine(_ line: String) -> Bool {
        var idx = line.startIndex
        let end = line.endIndex
        while idx < end && (line[idx] == " " || line[idx] == "\t") {
            idx = line.index(after: idx)
        }
        guard idx < end else { return false }
        let ch = line[idx]
        if ch == "-" || ch == "*" || ch == "+" || ch == "•" {
            let next = line.index(after: idx)
            return next < end && (line[next] == " " || line[next] == "\t")
        }
        if ch.isASCII && ch.isNumber {
            var j = idx
            while j < end && line[j].isASCII && line[j].isNumber {
                j = line.index(after: j)
            }
            if j < end && (line[j] == "." || line[j] == ")") {
                let afterDelim = line.index(after: j)
                return afterDelim < end && (line[afterDelim] == " " || line[afterDelim] == "\t")
            }
        }
        return false
    }

    private static func strippingTrailingClosers(_ s: String) -> String {
        var result = s
        while let last = result.last,
              last == "\"" || last == "'" || last == "”" || last == "’" || last == ")" || last == "»"
              || last == "」" || last == "』" || last == "】" || last == "》" || last == "）" || last == "*" {
            result.removeLast()
        }
        return result
    }

    private static func isFormattingConjunction(_ word: String) -> Bool {
        let cleaned = word.lowercased().filter { $0.isASCII && $0.isLetter }
        switch cleaned {
        case "and", "but", "so", "yet", "or", "because", "which", "while", "although", "whereas", "where", "when":
            return true
        default:
            return false
        }
    }

    private static func isSuffixToken(_ word: String) -> Bool {
        let cleaned = word.lowercased().filter { $0.isASCII && $0.isLetter }
        switch cleaned {
        case "jr", "sr", "ii", "iii", "iv", "phd", "md", "esq", "inc", "llc", "ltd", "corp":
            return true
        default:
            return false
        }
    }
}

// MARK: - Pillar 06 Pronunciation & OOV Audit API

extension SpeakabilityAnalyzer {
    private nonisolated static let knownCommonAcronyms: Set<String> = [
        "AI", "API", "APP", "CPU", "CSS", "DIY", "DNS", "FAQ", "FPS", "GPU",
        "HD", "HTML", "HTTP", "HTTPS", "ID", "IO", "IP", "JSON", "LAN", "LED",
        "MAC", "MB", "MP3", "MP4", "OS", "PC", "PDF", "PRO", "RAM", "RGB",
        "SDK", "SEO", "SQL", "SSD", "TV", "UI", "URL", "USA", "USB", "UX",
        "VPN", "WAV", "WIFI", "XML",
    ]

    private nonisolated static let ambiguousAbbreviations: Set<String> = [
        "dr.", "st.", "mr.", "mrs.", "ms.", "vs.", "etc.", "e.g.", "i.e.", "approx.",
    ]

    private nonisolated static let auditTrimCharacterSet = CharacterSet(charactersIn: "\"'“”‘’(),;:!?")
    private nonisolated static let auditPeriodCharacterSet = CharacterSet(charactersIn: ".")
    private nonisolated static let auditSentenceClosers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "»", "*"]

    /// Runs a deterministic, zero-inference pronunciation/OOV speakability audit in `< 5 ms` even on 5,000+ word scripts.
    nonisolated static func analyze(
        rawText: String,
        dictionary: PronunciationDictionary = PronunciationDictionary(),
        scriptID: UUID? = nil,
        localeIdentifier: String = "en-US",
        longSentenceWordThreshold: Int = 28
    ) -> SpeakabilityReport {
        let start = CFAbsoluteTimeGetCurrent()
        let prompt = PromptScript(rawText)
        let configuredTerms = Set(
            dictionary
                .resolvedEntries(for: scriptID, localeIdentifier: localeIdentifier)
                .map(\.normalizedTermKey)
        )

        var issues: [SpeakabilityIssue] = []
        var seenPronunciationTerms = Set<String>()
        var unconfiguredTerms: [String] = []
        var totalSpokenWords = 0
        var longSentenceCount = 0

        var sentenceWords = 0
        var sentenceStartUTF16: Int?
        var sentenceEndUTF16 = 0

        func flushSentenceIfLong() {
            if sentenceWords > longSentenceWordThreshold, let startLoc = sentenceStartUTF16 {
                longSentenceCount += 1
                let len = max(0, sentenceEndUTF16 - startLoc)
                issues.append(SpeakabilityIssue(
                    id: "long-\(startLoc)-\(sentenceWords)",
                    kind: .longBreathSentence,
                    term: "\(sentenceWords) words",
                    rawUTF16Location: startLoc,
                    rawUTF16Length: len,
                    suggestion: "Consider inserting a natural breath or [pause 1s] cue (\(sentenceWords) words without punctuation)."
                ))
            }
            sentenceWords = 0
            sentenceStartUTF16 = nil
        }

        for word in prompt.words {
            if word.isAnnotation {
                continue
            }
            totalSpokenWords += 1
            if sentenceStartUTF16 == nil {
                sentenceStartUTF16 = word.rawUTF16Location
            }
            sentenceWords += 1
            sentenceEndUTF16 = word.rawUTF16Location + word.rawUTF16Length

            let strippedRaw = word.text.trimmingCharacters(in: auditTrimCharacterSet)
            let lowerRaw = strippedRaw.lowercased()
            let stripped: String
            if ambiguousAbbreviations.contains(lowerRaw) {
                stripped = strippedRaw
            } else {
                stripped = strippedRaw.trimmingCharacters(in: auditPeriodCharacterSet)
            }
            let lower = stripped.lowercased()

            if !stripped.isEmpty && !configuredTerms.contains(lower) {
                if ambiguousAbbreviations.contains(lower) {
                    if seenPronunciationTerms.insert("abbr:\(lower)").inserted {
                        issues.append(SpeakabilityIssue(
                            id: "abbr-\(word.rawUTF16Location)",
                            kind: .ambiguousAbbreviation,
                            term: stripped,
                            rawUTF16Location: word.rawUTF16Location,
                            rawUTF16Length: word.rawUTF16Length,
                            suggestion: "Verify spoken expansion for \"\(stripped)\" or add a pronunciation override."
                        ))
                    }
                } else if isLikelyUnknownAcronymOrTechToken(stripped) {
                    if seenPronunciationTerms.insert("oov:\(lower)").inserted {
                        unconfiguredTerms.append(stripped)
                        issues.append(SpeakabilityIssue(
                            id: "oov-\(word.rawUTF16Location)",
                            kind: .unknownAcronymOrOOV,
                            term: stripped,
                            rawUTF16Location: word.rawUTF16Location,
                            rawUTF16Length: word.rawUTF16Length,
                            suggestion: "Add pronunciation & audition (⇧⌘P) so \"\(stripped)\" is spoken and recognized accurately."
                        ))
                    }
                } else if isDenseNumericOrSymbolToken(stripped) {
                    if seenPronunciationTerms.insert("num:\(lower)").inserted {
                        unconfiguredTerms.append(stripped)
                        issues.append(SpeakabilityIssue(
                            id: "num-\(word.rawUTF16Location)",
                            kind: .denseNumericOrSymbol,
                            term: stripped,
                            rawUTF16Location: word.rawUTF16Location,
                            rawUTF16Length: word.rawUTF16Length,
                            suggestion: "Confirm spoken phrasing for \"\(stripped)\" or add a custom spoken alias."
                        ))
                    }
                }
            }

            if endsSentenceToken(word.text) {
                flushSentenceIfLong()
            }
        }
        flushSentenceIfLong()

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return SpeakabilityReport(
            issues: issues,
            totalSpokenWords: totalSpokenWords,
            longSentenceCount: longSentenceCount,
            unconfiguredPronunciationTerms: unconfiguredTerms,
            elapsedMilliseconds: elapsedMs
        )
    }

    private nonisolated static func isLikelyUnknownAcronymOrTechToken(_ token: String) -> Bool {
        let lettersOnly = token.filter(\.isLetter)
        if lettersOnly.count >= 2, lettersOnly.count <= 8,
           token.allSatisfy({ $0.isUppercase || $0.isNumber || $0 == "-" || $0 == "+" }),
           !knownCommonAcronyms.contains(token.uppercased()) {
            return true
        }
        if token.contains("++") || token.contains("#") || (token.contains(".") && lettersOnly.count >= 2 && !token.hasSuffix(".")) {
            return true
        }
        var hasLower = false
        var hasInternalUpper = false
        for (idx, ch) in token.enumerated() {
            if ch.isLowercase { hasLower = true }
            if idx > 0 && ch.isUppercase && hasLower {
                hasInternalUpper = true
                break
            }
        }
        return hasInternalUpper
    }

    private nonisolated static func isDenseNumericOrSymbolToken(_ token: String) -> Bool {
        let digits = token.filter(\.isNumber).count
        let symbols = token.filter { !$0.isLetter && !$0.isNumber }.count
        return (digits >= 2 && symbols >= 2) || (digits >= 1 && token.contains("/"))
    }

    private nonisolated static func endsSentenceToken(_ token: String) -> Bool {
        var t = token
        while let last = t.last, auditSentenceClosers.contains(last) { t.removeLast() }
        guard let last = t.last else { return false }
        return last == "." || last == "!" || last == "?" || last == "。" || last == "！" || last == "？"
    }
}
