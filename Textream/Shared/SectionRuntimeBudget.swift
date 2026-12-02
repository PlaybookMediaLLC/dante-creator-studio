//
//  SectionRuntimeBudget.swift
//  Dante for Creators
//
//  Pure, Foundation-only single-pass spoken-word scanner, per-section runtime
//  breakdown (`SectionDurationBreakdown`), incremental per-page cache, bar layout
//  geometry solver, and focus target resolver for Issue #41.
//
//  Coordinate-space invariant:
//  All public jump ranges (`SectionDurationSegment.utf16Range` and
//  `ResolvedFocusTarget.*Range`) are expressed strictly in UTF-16 code units
//  (`NSRange`) relative to their owning page's raw `String`.
//

import Foundation

// MARK: - Spoken Word Stats

nonisolated struct SpokenWordStats: Equatable, Sendable {
    let spokenWordCount: Int
    let effectiveWordEquivalents: Double
    let characterCount: Int

    nonisolated static let zero = SpokenWordStats(spokenWordCount: 0, effectiveWordEquivalents: 0, characterCount: 0)

    nonisolated init(spokenWordCount: Int, effectiveWordEquivalents: Double, characterCount: Int = 0) {
        self.spokenWordCount = spokenWordCount
        self.effectiveWordEquivalents = effectiveWordEquivalents
        self.characterCount = characterCount
    }
}

// MARK: - Parsed Page Cache Models

nonisolated struct ParsedSectionSlice: Equatable, Hashable, Sendable {
    let sectionIndexInPage: Int
    let title: String
    let isExplicitHeading: Bool
    /// UTF-16 `NSRange` within the owning page's raw text (heading line for ATX
    /// headings, first non-whitespace line for preambles/headingless pages, or
    /// `NSRange(location: 0, length: 0)` for empty pages).
    let utf16Range: NSRange
    let spokenWordCount: Int
    let effectiveWordEquivalents: Double

    nonisolated init(
        sectionIndexInPage: Int,
        title: String,
        isExplicitHeading: Bool,
        utf16Range: NSRange,
        spokenWordCount: Int,
        effectiveWordEquivalents: Double
    ) {
        self.sectionIndexInPage = sectionIndexInPage
        self.title = title
        self.isExplicitHeading = isExplicitHeading
        self.utf16Range = utf16Range
        self.spokenWordCount = spokenWordCount
        self.effectiveWordEquivalents = effectiveWordEquivalents
    }
}

nonisolated struct ParsedPageSections: Equatable, Sendable {
    let pageText: String
    let pageTitle: String
    let characterCount: Int
    let totalSpokenWordCount: Int
    let totalEffectiveWordEquivalents: Double
    let slices: [ParsedSectionSlice]
    let hasExplicitHeading: Bool

    nonisolated init(
        pageText: String,
        pageTitle: String,
        characterCount: Int,
        totalSpokenWordCount: Int,
        totalEffectiveWordEquivalents: Double,
        slices: [ParsedSectionSlice],
        hasExplicitHeading: Bool
    ) {
        self.pageText = pageText
        self.pageTitle = pageTitle
        self.characterCount = characterCount
        self.totalSpokenWordCount = totalSpokenWordCount
        self.totalEffectiveWordEquivalents = totalEffectiveWordEquivalents
        self.slices = slices
        self.hasExplicitHeading = hasExplicitHeading
    }
}

// MARK: - Public Breakdown Models

nonisolated struct SectionDurationSegment: Identifiable, Equatable, Hashable, Sendable {
    /// Stable structural identity (`"\(pageIndex)-\(sectionIndexInPage)"`) so typing
    /// inside an earlier section never recreates downstream SwiftUI views.
    let id: String
    let pageIndex: Int
    let sectionIndexInPage: Int
    let title: String
    let isExplicitHeading: Bool
    /// UTF-16 `NSRange` within `pages[pageIndex]` for editor scroll/caret jumping.
    let utf16Range: NSRange
    let spokenWordCount: Int
    let effectiveWordEquivalents: Double
    let exactSeconds: Double
    let estimatedSeconds: Int
    let cumulativeEndSeconds: Int
    let exceedsBudget: Bool
    let overBudgetSeconds: Int
    let fractionOfTotal: Double

    nonisolated init(
        id: String,
        pageIndex: Int,
        sectionIndexInPage: Int,
        title: String,
        isExplicitHeading: Bool,
        utf16Range: NSRange,
        spokenWordCount: Int,
        effectiveWordEquivalents: Double,
        exactSeconds: Double,
        estimatedSeconds: Int,
        cumulativeEndSeconds: Int,
        exceedsBudget: Bool,
        overBudgetSeconds: Int,
        fractionOfTotal: Double
    ) {
        self.id = id
        self.pageIndex = pageIndex
        self.sectionIndexInPage = sectionIndexInPage
        self.title = title
        self.isExplicitHeading = isExplicitHeading
        self.utf16Range = utf16Range
        self.spokenWordCount = spokenWordCount
        self.effectiveWordEquivalents = effectiveWordEquivalents
        self.exactSeconds = exactSeconds
        self.estimatedSeconds = estimatedSeconds
        self.cumulativeEndSeconds = cumulativeEndSeconds
        self.exceedsBudget = exceedsBudget
        self.overBudgetSeconds = overBudgetSeconds
        self.fractionOfTotal = fractionOfTotal
    }

    nonisolated var formattedDuration: String {
        ScriptMetrics.formattedDuration(seconds: estimatedSeconds)
    }

    nonisolated var spokenAccessibilityDuration: String {
        SectionRuntimeFormatting.spokenDuration(seconds: estimatedSeconds)
    }

    nonisolated func chipTitle(isMultiPage: Bool) -> String {
        if isMultiPage && isExplicitHeading {
            return "P\(pageIndex + 1) · \(title)"
        }
        return title
    }

    nonisolated func accessibilityLabel(isMultiPage: Bool, targetDurationSeconds: Int?) -> String {
        let baseTitle = isMultiPage
            ? "\(title), page \(pageIndex + 1)"
            : title
        let wordsLabel = spokenWordCount == 1 ? "1 word" : "\(spokenWordCount) words"
        var parts = [baseTitle, spokenAccessibilityDuration, wordsLabel]
        if exceedsBudget, let target = targetDurationSeconds {
            let overSpoken = SectionRuntimeFormatting.spokenDuration(seconds: overBudgetSeconds)
            let targetSpoken = SectionRuntimeFormatting.spokenDuration(seconds: target)
            parts.append("exceeds \(targetSpoken) cap by \(overSpoken)")
        }
        return parts.joined(separator: ", ")
    }

    nonisolated func tooltipText(isMultiPage: Bool, targetDurationSeconds: Int?) -> String {
        let header = isMultiPage ? "Page \(pageIndex + 1) · \(title)" : title
        let wordsLabel = spokenWordCount == 1 ? "1 word" : "\(spokenWordCount) words"
        let pct = Int((fractionOfTotal * 100.0).rounded())
        var line = "\(header) — \(formattedDuration) (\(wordsLabel)"
        if fractionOfTotal > 0 {
            line += ", \(pct)%"
        }
        line += ")"
        if exceedsBudget, let target = targetDurationSeconds {
            line += " · +\(overBudgetSeconds)s over \(ScriptMetrics.formattedDuration(seconds: target)) cap"
        }
        return line
    }
}

nonisolated struct SectionDurationBreakdown: Equatable, Sendable {
    let segments: [SectionDurationSegment]
    let totalSpokenWordCount: Int
    let totalEffectiveWordEquivalents: Double
    let totalCharacterCount: Int
    let totalExactSeconds: Double
    let totalEstimatedSeconds: Int
    let targetWPM: Int
    let targetDurationSeconds: Int?
    let pageCount: Int
    let hasExplicitHeading: Bool

    nonisolated static let empty = SectionDurationBreakdown(
        segments: [],
        totalSpokenWordCount: 0,
        totalEffectiveWordEquivalents: 0,
        totalCharacterCount: 0,
        totalExactSeconds: 0,
        totalEstimatedSeconds: 0,
        targetWPM: ScriptMetrics.defaultWPM,
        targetDurationSeconds: nil,
        pageCount: 0,
        hasExplicitHeading: false
    )

    nonisolated init(
        segments: [SectionDurationSegment],
        totalSpokenWordCount: Int,
        totalEffectiveWordEquivalents: Double,
        totalCharacterCount: Int,
        totalExactSeconds: Double,
        totalEstimatedSeconds: Int,
        targetWPM: Int,
        targetDurationSeconds: Int?,
        pageCount: Int,
        hasExplicitHeading: Bool
    ) {
        self.segments = segments
        self.totalSpokenWordCount = totalSpokenWordCount
        self.totalEffectiveWordEquivalents = totalEffectiveWordEquivalents
        self.totalCharacterCount = totalCharacterCount
        self.totalExactSeconds = totalExactSeconds
        self.totalEstimatedSeconds = totalEstimatedSeconds
        self.targetWPM = targetWPM
        self.targetDurationSeconds = targetDurationSeconds
        self.pageCount = pageCount
        self.hasExplicitHeading = hasExplicitHeading
    }

    nonisolated var isOverBudget: Bool {
        guard let target = targetDurationSeconds, target > 0 else { return false }
        return totalEstimatedSeconds > target
    }

    nonisolated var overBudgetSeconds: Int {
        guard let target = targetDurationSeconds, target > 0 else { return 0 }
        return max(0, totalEstimatedSeconds - target)
    }

    nonisolated var overBudgetSegmentCount: Int {
        segments.reduce(0) { $0 + ($1.exceedsBudget ? 1 : 0) }
    }

    /// Fraction of the total bar representing `targetDurationSeconds` ONLY when over budget.
    /// Returns `nil` when within budget (including exact/rounded boundary like 60.4s -> 60s)
    /// or when total duration is 0 so no false overrun line or NaN/Infinity is produced.
    nonisolated var budgetCapFraction: Double? {
        guard isOverBudget,
              let target = targetDurationSeconds,
              target > 0,
              totalExactSeconds > 0,
              totalExactSeconds.isFinite else {
            return nil
        }
        let ratio = Double(target) / totalExactSeconds
        guard ratio.isFinite else { return nil }
        return min(max(ratio, 0.0), 1.0)
    }

    nonisolated var shouldDisplayBar: Bool {
        segments.count >= 2
            || hasExplicitHeading
            || (targetDurationSeconds != nil && totalSpokenWordCount > 0)
    }

    nonisolated var formattedTotalDuration: String {
        ScriptMetrics.formattedDuration(seconds: totalEstimatedSeconds)
    }

    nonisolated var aggregateMetrics: ScriptMetrics {
        ScriptMetrics(
            spokenWordCount: totalSpokenWordCount,
            characterCount: totalCharacterCount,
            estimatedSeconds: totalEstimatedSeconds,
            targetWPM: targetWPM
        )
    }

    nonisolated var overBudgetBadgeText: String? {
        guard isOverBudget, let target = targetDurationSeconds else { return nil }
        return "+\(overBudgetSeconds)s over \(ScriptMetrics.formattedDuration(seconds: target))"
    }

    nonisolated var overBudgetAccessibilityLabel: String? {
        guard isOverBudget, let target = targetDurationSeconds else { return nil }
        let overSpoken = SectionRuntimeFormatting.spokenDuration(seconds: overBudgetSeconds)
        let targetSpoken = SectionRuntimeFormatting.spokenDuration(seconds: target)
        return "Over preset cap by \(overSpoken), \(targetSpoken) target"
    }

    nonisolated var summaryAccessibilityLabel: String {
        let sectionWord = segments.count == 1 ? "section" : "sections"
        let totalSpoken = SectionRuntimeFormatting.spokenDuration(seconds: totalEstimatedSeconds)
        var parts = [
            "Section runtime budget",
            "\(segments.count) \(sectionWord)",
            "\(totalSpoken) total"
        ]
        if let target = targetDurationSeconds {
            let targetSpoken = SectionRuntimeFormatting.spokenDuration(seconds: target)
            if isOverBudget {
                let overSpoken = SectionRuntimeFormatting.spokenDuration(seconds: overBudgetSeconds)
                parts.append("\(overSpoken) over \(targetSpoken) cap")
            } else {
                parts.append("within \(targetSpoken) cap")
            }
        }
        return parts.joined(separator: ", ")
    }

    /// Resolves which segment owns the editor caret on `pageIndex`, falling back to
    /// the first segment on `pageIndex` when `caretUTF16Offset` is `nil`.
    nonisolated func activeSegmentID(pageIndex: Int, caretUTF16Offset: Int?) -> String? {
        let pageSegments = segments.filter { $0.pageIndex == pageIndex }
        guard !pageSegments.isEmpty else { return nil }
        guard let caret = caretUTF16Offset, caret >= 0 else {
            return pageSegments.first?.id
        }
        var active = pageSegments[0]
        for segment in pageSegments {
            if segment.utf16Range.location <= caret {
                active = segment
            } else {
                break
            }
        }
        return active.id
    }
}

// MARK: - Formatting Helpers

nonisolated enum SectionRuntimeFormatting {
    nonisolated static let maxTitleCharacters = 80
    nonisolated static let maxTitleUTF16Units = 128

    /// Strips Unicode Bidi format controls, C0/C1 control characters, and line separators,
    /// collapses whitespace, and bounds length by both `Character` count and UTF-16 code units
    /// to defend against Bidi timestamp spoofing and Zalgo diacritic DoS.
    nonisolated static func sanitizeTitle(_ raw: String) -> String {
        var cleanedScalars: [Unicode.Scalar] = []
        cleanedScalars.reserveCapacity(min(raw.unicodeScalars.count, maxTitleUTF16Units + 4))

        var previousWasSpace = true
        var combiningRunLength = 0
        let maxCombiningPerBase = 2

        for scalar in raw.unicodeScalars {
            let v = scalar.value
            // Strip Bidi controls (LRE/RLE/PDF/LRO/RLO, LRI/RLI/FSI/PDI, ALM, LRM, RLM)
            if (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069)
                || v == 0x061C
                || v == 0x200E
                || v == 0x200F {
                continue
            }
            // Strip line/paragraph separators and control chars (mapping tabs/newlines to space)
            if v == 0x0009 || v == 0x000A || v == 0x000D || v == 0x2028 || v == 0x2029 {
                if !previousWasSpace {
                    cleanedScalars.append(" ")
                    previousWasSpace = true
                }
                combiningRunLength = 0
                continue
            }
            if v < 0x0020 || (v >= 0x007F && v <= 0x009F) {
                continue
            }
            if scalar.properties.isWhitespace {
                if !previousWasSpace {
                    cleanedScalars.append(" ")
                    previousWasSpace = true
                }
                combiningRunLength = 0
                continue
            }
            // Cap stacked combining marks (Zalgo defense)
            if scalar.properties.generalCategory == .nonspacingMark
                || scalar.properties.generalCategory == .enclosingMark {
                if combiningRunLength >= maxCombiningPerBase {
                    continue
                }
                combiningRunLength += 1
            } else {
                combiningRunLength = 0
            }
            cleanedScalars.append(scalar)
            previousWasSpace = false

            // Hard upper bound well past maxTitleUTF16Units so gigantic adversarial titles stay O(1)
            if cleanedScalars.count >= maxTitleUTF16Units * 2 {
                break
            }
        }

        while cleanedScalars.last == " " {
            cleanedScalars.removeLast()
        }

        guard !cleanedScalars.isEmpty else { return "" }
        let cleaned = String(String.UnicodeScalarView(cleanedScalars))
        if cleaned.count <= maxTitleCharacters && cleaned.utf16.count <= maxTitleUTF16Units {
            return cleaned
        }

        var result = ""
        result.reserveCapacity(min(maxTitleUTF16Units, cleaned.utf16.count))
        var charCount = 0
        var utf16Count = 0
        let charLimit = maxTitleCharacters - 1
        let utf16Limit = maxTitleUTF16Units - 1
        for ch in cleaned {
            let chUTF16 = ch.utf16.count
            if charCount + 1 > charLimit || utf16Count + chUTF16 > utf16Limit {
                break
            }
            result.append(ch)
            charCount += 1
            utf16Count += chUTF16
        }
        let trimmed = result.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "…" : "\(trimmed)…"
    }

    nonisolated static func spokenDuration(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let remainder = clamped % 60

        var parts: [String] = []
        if hours > 0 {
            parts.append(hours == 1 ? "1 hour" : "\(hours) hours")
        }
        if minutes > 0 {
            parts.append(minutes == 1 ? "1 minute" : "\(minutes) minutes")
        }
        if remainder > 0 || parts.isEmpty {
            parts.append(remainder == 1 ? "1 second" : "\(remainder) seconds")
        }
        return parts.joined(separator: " ")
    }
}

// MARK: - Single-Pass O(N) Scanner

nonisolated enum SectionRuntimeScanner {
    /// Converts spoken word stats to estimated seconds matching `ScriptMetrics.measure`
    /// with overflow-safe clamping on extreme inputs.
    nonisolated static func estimatedSeconds(
        spokenWordCount: Int,
        effectiveWordEquivalents: Double,
        wordsPerMinute: Int
    ) -> Int {
        guard spokenWordCount > 0, effectiveWordEquivalents > 0, effectiveWordEquivalents.isFinite else {
            return 0
        }
        let safeWPM = ScriptMetrics.clampedWPM(wordsPerMinute)
        let exact = (effectiveWordEquivalents / Double(safeWPM)) * 60.0
        guard exact.isFinite else { return Int.max / 2 }
        let bounded = min(max(exact, 0.0), Double(Int.max / 2))
        return max(1, Int(bounded.rounded()))
    }

    /// Computes exact spoken word count and CJK-weighted word equivalents for raw script text
    /// in strictly O(N) time without `PromptScript`, regexes, or `[Character]` copies.
    nonisolated static func measureSpokenWords(in rawText: String) -> SpokenWordStats {
        guard !rawText.isEmpty else { return .zero }
        let parsed = parsePage(rawText, pageTitle: "", pageIndex: 0, totalPageCount: 1)
        return SpokenWordStats(
            spokenWordCount: parsed.totalSpokenWordCount,
            effectiveWordEquivalents: parsed.totalEffectiveWordEquivalents,
            characterCount: parsed.characterCount
        )
    }

    /// Parses a single page into section slices (ATX `#`–`######` headings + optional
    /// non-empty preamble, or one whole-page slice when no ATX headings exist) in O(N) time.
    nonisolated static func parsePage(
        _ rawText: String,
        pageTitle: String,
        pageIndex: Int,
        totalPageCount: Int
    ) -> ParsedPageSections {
        let sanitizedPageTitle = SectionRuntimeFormatting.sanitizeTitle(pageTitle)
        let fallbackPageLabel = sanitizedPageTitle.isEmpty
            ? (totalPageCount <= 1 ? "Script" : "Page \(pageIndex + 1)")
            : sanitizedPageTitle

        guard !rawText.isEmpty else {
            let emptySlice = ParsedSectionSlice(
                sectionIndexInPage: 0,
                title: fallbackPageLabel,
                isExplicitHeading: false,
                utf16Range: NSRange(location: 0, length: 0),
                spokenWordCount: 0,
                effectiveWordEquivalents: 0
            )
            return ParsedPageSections(
                pageText: rawText,
                pageTitle: sanitizedPageTitle,
                characterCount: 0,
                totalSpokenWordCount: 0,
                totalEffectiveWordEquivalents: 0,
                slices: [emptySlice],
                hasExplicitHeading: false
            )
        }

        // Single linear line scan tracking running UTF-16 offsets and total character count.
        var headings: [(title: String, lineUTF16Range: NSRange, bodyStartIndex: String.Index, lineStartIndex: String.Index)] = []
        var firstNonWhitespaceLineUTF16: NSRange? = nil
        var characterCount = 0
        var utf16Offset = 0
        var idx = rawText.startIndex
        let endIdx = rawText.endIndex

        while idx < endIdx {
            let lineStartIdx = idx
            let lineStartUTF16 = utf16Offset
            var lineHasNonWhitespace = false

            while idx < endIdx {
                let ch = rawText[idx]
                if ch == "\n" || ch == "\r\n" || ch == "\r" {
                    break
                }
                if !lineHasNonWhitespace && !ch.isWhitespace {
                    lineHasNonWhitespace = true
                }
                characterCount += 1
                utf16Offset += ch.utf16.count
                idx = rawText.index(after: idx)
            }

            let lineEndIdx = idx
            let lineEndUTF16 = utf16Offset
            let lineUTF16Range = NSRange(location: lineStartUTF16, length: lineEndUTF16 - lineStartUTF16)

            if idx < endIdx {
                let nl = rawText[idx]
                characterCount += 1
                utf16Offset += nl.utf16.count
                idx = rawText.index(after: idx)
            }
            let nextLineStartIdx = idx

            if firstNonWhitespaceLineUTF16 == nil && lineHasNonWhitespace {
                firstNonWhitespaceLineUTF16 = lineUTF16Range
            }

            if lineHasNonWhitespace, let rawTitle = matchATXHeadingTitle(in: rawText[lineStartIdx..<lineEndIdx]) {
                let cleanTitle = SectionRuntimeFormatting.sanitizeTitle(rawTitle)
                if !cleanTitle.isEmpty {
                    headings.append((
                        title: cleanTitle,
                        lineUTF16Range: lineUTF16Range,
                        bodyStartIndex: nextLineStartIdx,
                        lineStartIndex: lineStartIdx
                    ))
                }
            }
        }

        // Fast path: no ATX headings on this page -> single page segment.
        if headings.isEmpty {
            let stats = countSpokenWords(in: rawText[rawText.startIndex..<endIdx])
            let slice = ParsedSectionSlice(
                sectionIndexInPage: 0,
                title: fallbackPageLabel,
                isExplicitHeading: false,
                utf16Range: firstNonWhitespaceLineUTF16 ?? NSRange(location: 0, length: 0),
                spokenWordCount: stats.spokenWordCount,
                effectiveWordEquivalents: stats.effectiveWordEquivalents
            )
            return ParsedPageSections(
                pageText: rawText,
                pageTitle: sanitizedPageTitle,
                characterCount: characterCount,
                totalSpokenWordCount: stats.spokenWordCount,
                totalEffectiveWordEquivalents: stats.effectiveWordEquivalents,
                slices: [slice],
                hasExplicitHeading: false
            )
        }

        var slices: [ParsedSectionSlice] = []
        slices.reserveCapacity(headings.count + 1)
        var totalWords = 0
        var totalEquiv = 0.0

        // Optional preamble before the first `# Heading` if it contains spoken words.
        let firstHeadingStart = headings[0].lineStartIndex
        if rawText.startIndex < firstHeadingStart {
            let preambleStats = countSpokenWords(in: rawText[rawText.startIndex..<firstHeadingStart])
            if preambleStats.spokenWordCount > 0 {
                let preambleTitle: String
                if !sanitizedPageTitle.isEmpty {
                    preambleTitle = sanitizedPageTitle
                } else {
                    preambleTitle = totalPageCount <= 1 ? "Intro" : "Page \(pageIndex + 1)"
                }
                slices.append(
                    ParsedSectionSlice(
                        sectionIndexInPage: slices.count,
                        title: preambleTitle,
                        isExplicitHeading: false,
                        utf16Range: firstNonWhitespaceLineUTF16 ?? NSRange(location: 0, length: 0),
                        spokenWordCount: preambleStats.spokenWordCount,
                        effectiveWordEquivalents: preambleStats.effectiveWordEquivalents
                    )
                )
                totalWords += preambleStats.spokenWordCount
                totalEquiv += preambleStats.effectiveWordEquivalents
            }
        }

        // Each ATX heading owns the body text up to the next heading (or EOF).
        for (hIndex, heading) in headings.enumerated() {
            let bodyStart = heading.bodyStartIndex
            let bodyEnd = (hIndex + 1 < headings.count) ? headings[hIndex + 1].lineStartIndex : endIdx
            let stats: SpokenWordStats
            if bodyStart < bodyEnd {
                stats = countSpokenWords(in: rawText[bodyStart..<bodyEnd])
            } else {
                stats = .zero
            }
            slices.append(
                ParsedSectionSlice(
                    sectionIndexInPage: slices.count,
                    title: heading.title,
                    isExplicitHeading: true,
                    utf16Range: heading.lineUTF16Range,
                    spokenWordCount: stats.spokenWordCount,
                    effectiveWordEquivalents: stats.effectiveWordEquivalents
                )
            )
            totalWords += stats.spokenWordCount
            totalEquiv += stats.effectiveWordEquivalents
        }

        return ParsedPageSections(
            pageText: rawText,
            pageTitle: sanitizedPageTitle,
            characterCount: characterCount,
            totalSpokenWordCount: totalWords,
            totalEffectiveWordEquivalents: totalEquiv,
            slices: slices,
            hasExplicitHeading: true
        )
    }

    /// CommonMark ATX heading matcher (`0–3` leading spaces, `1–6` `#`, space/tab,
    /// optional closing ` #+` preserving titles like `# Intro to C#`), matching
    /// `PromptMarkupParser.matchATXHeading`.
    nonisolated static func matchATXHeadingTitle(in line: Substring) -> String? {
        var i = line.startIndex
        let end = line.endIndex

        var leadingSpaces = 0
        while i < end && line[i] == " " && leadingSpaces < 4 {
            leadingSpaces += 1
            i = line.index(after: i)
        }
        guard leadingSpaces <= 3 else { return nil }

        var hashCount = 0
        while i < end && line[i] == "#" {
            hashCount += 1
            i = line.index(after: i)
        }
        guard hashCount >= 1 && hashCount <= 6 else { return nil }
        guard i < end && (line[i] == " " || line[i] == "\t") else { return nil }

        while i < end && (line[i] == " " || line[i] == "\t") {
            i = line.index(after: i)
        }
        let titleStart = i
        var titleEnd = end
        while titleEnd > titleStart {
            let prev = line.index(before: titleEnd)
            if line[prev] == " " || line[prev] == "\t" {
                titleEnd = prev
            } else {
                break
            }
        }

        var checkEnd = titleEnd
        while checkEnd > titleStart {
            let prev = line.index(before: checkEnd)
            if line[prev] == "#" {
                checkEnd = prev
            } else {
                break
            }
        }
        if checkEnd < titleEnd {
            if checkEnd == titleStart {
                return nil
            }
            let beforeClosing = line.index(before: checkEnd)
            if line[beforeClosing] == " " || line[beforeClosing] == "\t" {
                var trimmed = checkEnd
                while trimmed > titleStart {
                    let prev = line.index(before: trimmed)
                    if line[prev] == " " || line[prev] == "\t" {
                        trimmed = prev
                    } else {
                        break
                    }
                }
                titleEnd = trimmed
            }
        }

        guard titleStart < titleEnd else { return nil }
        return String(line[titleStart..<titleEnd])
    }

    /// Counts spoken words and CJK word-equivalents in a section body `Substring` in O(N),
    /// excluding balanced `[...]` cues and punctuation/emoji-only tokens (exact parity with
    /// `PromptScript` without allocating words, emphasis ranges, or regexes).
    nonisolated static func countSpokenWords(in slice: Substring) -> SpokenWordStats {
        guard !slice.isEmpty else { return .zero }

        // Pass 1: collect balanced `[...]` spans (exact PromptScript non-nested rule).
        var bracketSpans: [Range<String.Index>] = []
        var openBracket: String.Index? = nil
        var scanIdx = slice.startIndex
        while scanIdx < slice.endIndex {
            let ch = slice[scanIdx]
            if ch == "[", openBracket == nil {
                openBracket = scanIdx
            } else if ch == "]", let open = openBracket {
                let afterClose = slice.index(after: scanIdx)
                bracketSpans.append(open..<afterClose)
                openBracket = nil
            }
            scanIdx = slice.index(after: scanIdx)
        }

        // Pass 2: count spoken tokens skipping matched `[...]` spans (each span is a token boundary).
        var spokenCount = 0
        var wordEquivalents = 0.0
        var inToken = false
        var tokenHasReadable = false
        var spanCursor = 0

        func flushToken() {
            if inToken && tokenHasReadable {
                spokenCount += 1
                wordEquivalents += 1.0
            }
            inToken = false
            tokenHasReadable = false
        }

        var i = slice.startIndex
        while i < slice.endIndex {
            if spanCursor < bracketSpans.count && i == bracketSpans[spanCursor].lowerBound {
                flushToken()
                i = bracketSpans[spanCursor].upperBound
                spanCursor += 1
                continue
            }

            let ch = slice[i]
            if ch == "\n" || ch == "\r\n" || ch == "\r" || ch.isWhitespace {
                flushToken()
            } else if ch.unicodeScalars.first?.isPromptCJK == true {
                flushToken()
                if ch.isLetter || ch.isNumber {
                    spokenCount += 1
                    wordEquivalents += 0.5
                }
            } else {
                inToken = true
                if !tokenHasReadable && (ch.isLetter || ch.isNumber) {
                    tokenHasReadable = true
                }
            }
            i = slice.index(after: i)
        }
        flushToken()

        return SpokenWordStats(
            spokenWordCount: spokenCount,
            effectiveWordEquivalents: wordEquivalents
        )
    }
}

// MARK: - Incremental Per-Page Cache

nonisolated struct SectionBreakdownCache: Equatable, Sendable {
    private var cachedPages: [ParsedPageSections] = []
    private var cachedTotalPageCount: Int = 0

    nonisolated init() {}

    /// Re-parses only pages whose text or title changed (or when `pages.count` changed),
    /// then projects durations at `wordsPerMinute` and `targetDurationSeconds` in O(segments).
    nonisolated mutating func breakdown(
        pages: [String],
        pageTitles: [String] = [],
        wordsPerMinute: Int = ScriptMetrics.defaultWPM,
        targetDurationSeconds: Int? = nil
    ) -> SectionDurationBreakdown {
        guard !pages.isEmpty else {
            cachedPages = []
            cachedTotalPageCount = 0
            return SectionDurationBreakdown(
                segments: [],
                totalSpokenWordCount: 0,
                totalEffectiveWordEquivalents: 0,
                totalCharacterCount: 0,
                totalExactSeconds: 0,
                totalEstimatedSeconds: 0,
                targetWPM: ScriptMetrics.clampedWPM(wordsPerMinute),
                targetDurationSeconds: targetDurationSeconds.flatMap { $0 > 0 ? $0 : nil },
                pageCount: 0,
                hasExplicitHeading: false
            )
        }

        let countChanged = cachedTotalPageCount != pages.count
        var nextCache: [ParsedPageSections] = []
        nextCache.reserveCapacity(pages.count)

        for index in pages.indices {
            let text = pages[index]
            let rawTitle = index < pageTitles.count ? pageTitles[index] : ""
            let sanitizedTitle = SectionRuntimeFormatting.sanitizeTitle(rawTitle)

            if !countChanged,
               index < cachedPages.count,
               cachedPages[index].pageText == text,
               cachedPages[index].pageTitle == sanitizedTitle {
                nextCache.append(cachedPages[index])
            } else {
                nextCache.append(
                    SectionRuntimeScanner.parsePage(
                        text,
                        pageTitle: rawTitle,
                        pageIndex: index,
                        totalPageCount: pages.count
                    )
                )
            }
        }

        cachedPages = nextCache
        cachedTotalPageCount = pages.count

        return ScriptMetrics.projectSectionBreakdown(
            parsedPages: nextCache,
            wordsPerMinute: wordsPerMinute,
            targetDurationSeconds: targetDurationSeconds
        )
    }
}

/// Reference-type `@MainActor` memoization box wrapping `SectionBreakdownCache` for
/// SwiftUI `View.body` reads without triggering `"Modifying state during view update"`.
@MainActor
final class SectionBreakdownCacheBox {
    private var cache = SectionBreakdownCache()
    private var lastPages: [String] = []
    private var lastPageTitles: [String] = []
    private var lastWPM: Int = -1
    private var lastTargetDurationSeconds: Int? = nil
    private var lastBreakdown: SectionDurationBreakdown? = nil

    init() {}

    func breakdown(
        pages: [String],
        pageTitles: [String] = [],
        wordsPerMinute: Int = ScriptMetrics.defaultWPM,
        targetDurationSeconds: Int? = nil
    ) -> SectionDurationBreakdown {
        let safeWPM = ScriptMetrics.clampedWPM(wordsPerMinute)
        let normalizedTarget = targetDurationSeconds.flatMap { $0 > 0 ? $0 : nil }
        if let cached = lastBreakdown,
           lastWPM == safeWPM,
           lastTargetDurationSeconds == normalizedTarget,
           lastPages == pages,
           lastPageTitles == pageTitles {
            return cached
        }
        let computed = cache.breakdown(
            pages: pages,
            pageTitles: pageTitles,
            wordsPerMinute: safeWPM,
            targetDurationSeconds: normalizedTarget
        )
        lastPages = pages
        lastPageTitles = pageTitles
        lastWPM = safeWPM
        lastTargetDurationSeconds = normalizedTarget
        lastBreakdown = computed
        return computed
    }
}

// MARK: - ScriptMetrics Extension

extension ScriptMetrics {
    /// Computes a per-section (`# Heading` or page) spoken duration breakdown across `pages`.
    nonisolated static func sectionBreakdown(
        pages: [String],
        pageTitles: [String] = [],
        wordsPerMinute: Int = defaultWPM,
        targetDurationSeconds: Int? = nil
    ) -> SectionDurationBreakdown {
        let safeWPM = clampedWPM(wordsPerMinute)
        let normalizedTarget = targetDurationSeconds.flatMap { $0 > 0 ? $0 : nil }
        guard !pages.isEmpty else {
            return SectionDurationBreakdown(
                segments: [],
                totalSpokenWordCount: 0,
                totalEffectiveWordEquivalents: 0,
                totalCharacterCount: 0,
                totalExactSeconds: 0,
                totalEstimatedSeconds: 0,
                targetWPM: safeWPM,
                targetDurationSeconds: normalizedTarget,
                pageCount: 0,
                hasExplicitHeading: false
            )
        }

        let parsedPages: [ParsedPageSections] = pages.indices.map { index in
            let title = index < pageTitles.count ? pageTitles[index] : ""
            return SectionRuntimeScanner.parsePage(
                pages[index],
                pageTitle: title,
                pageIndex: index,
                totalPageCount: pages.count
            )
        }

        return projectSectionBreakdown(
            parsedPages: parsedPages,
            wordsPerMinute: safeWPM,
            targetDurationSeconds: normalizedTarget
        )
    }

    /// Convenience single-page overload for `sectionBreakdown(pages:...)`.
    nonisolated static func sectionBreakdown(
        text: String,
        wordsPerMinute: Int = defaultWPM,
        targetDurationSeconds: Int? = nil
    ) -> SectionDurationBreakdown {
        sectionBreakdown(
            pages: [text],
            pageTitles: [],
            wordsPerMinute: wordsPerMinute,
            targetDurationSeconds: targetDurationSeconds
        )
    }

    /// Pure O(segments) projection of pre-parsed page slices onto a target WPM & preset cap.
    nonisolated static func projectSectionBreakdown(
        parsedPages: [ParsedPageSections],
        wordsPerMinute: Int = defaultWPM,
        targetDurationSeconds: Int? = nil
    ) -> SectionDurationBreakdown {
        let safeWPM = clampedWPM(wordsPerMinute)
        let normalizedTarget = targetDurationSeconds.flatMap { $0 > 0 ? $0 : nil }
        let secondsPerWordEquiv = 60.0 / Double(safeWPM)

        var totalWords = 0
        var totalEquiv = 0.0
        var totalChars = 0
        var hasExplicitHeading = false

        for page in parsedPages {
            totalWords += page.totalSpokenWordCount
            totalEquiv += page.totalEffectiveWordEquivalents
            totalChars += page.characterCount
            if page.hasExplicitHeading {
                hasExplicitHeading = true
            }
        }
        if parsedPages.count > 1 {
            // Preserve exact `pages.joined(separator: "\n\n").count` parity with `ScriptMetrics.measure`.
            totalChars += (parsedPages.count - 1) * 2
        }

        let totalExactSeconds = totalEquiv * secondsPerWordEquiv
        let totalEstimatedSeconds = SectionRuntimeScanner.estimatedSeconds(
            spokenWordCount: totalWords,
            effectiveWordEquivalents: totalEquiv,
            wordsPerMinute: safeWPM
        )

        var segments: [SectionDurationSegment] = []
        segments.reserveCapacity(parsedPages.reduce(0) { $0 + $1.slices.count })

        var cumulativeWords = 0
        var cumulativeEquiv = 0.0

        for (pageIndex, page) in parsedPages.enumerated() {
            for slice in page.slices {
                cumulativeWords += slice.spokenWordCount
                cumulativeEquiv += slice.effectiveWordEquivalents

                let segExact = slice.effectiveWordEquivalents * secondsPerWordEquiv
                let segSeconds = SectionRuntimeScanner.estimatedSeconds(
                    spokenWordCount: slice.spokenWordCount,
                    effectiveWordEquivalents: slice.effectiveWordEquivalents,
                    wordsPerMinute: safeWPM
                )
                let cumEndSeconds = SectionRuntimeScanner.estimatedSeconds(
                    spokenWordCount: cumulativeWords,
                    effectiveWordEquivalents: cumulativeEquiv,
                    wordsPerMinute: safeWPM
                )

                let exceedsBudget: Bool
                let overSeconds: Int
                if let target = normalizedTarget,
                   slice.spokenWordCount > 0,
                   cumEndSeconds > target {
                    exceedsBudget = true
                    overSeconds = max(1, cumEndSeconds - target)
                } else {
                    exceedsBudget = false
                    overSeconds = 0
                }

                let fraction: Double
                if totalExactSeconds > 0 && totalExactSeconds.isFinite && segExact.isFinite {
                    fraction = min(max(segExact / totalExactSeconds, 0.0), 1.0)
                } else {
                    fraction = 0.0
                }

                segments.append(
                    SectionDurationSegment(
                        id: "\(pageIndex)-\(slice.sectionIndexInPage)",
                        pageIndex: pageIndex,
                        sectionIndexInPage: slice.sectionIndexInPage,
                        title: slice.title,
                        isExplicitHeading: slice.isExplicitHeading,
                        utf16Range: slice.utf16Range,
                        spokenWordCount: slice.spokenWordCount,
                        effectiveWordEquivalents: slice.effectiveWordEquivalents,
                        exactSeconds: segExact,
                        estimatedSeconds: segSeconds,
                        cumulativeEndSeconds: cumEndSeconds,
                        exceedsBudget: exceedsBudget,
                        overBudgetSeconds: overSeconds,
                        fractionOfTotal: fraction
                    )
                )
            }
        }

        return SectionDurationBreakdown(
            segments: segments,
            totalSpokenWordCount: totalWords,
            totalEffectiveWordEquivalents: totalEquiv,
            totalCharacterCount: totalChars,
            totalExactSeconds: totalExactSeconds,
            totalEstimatedSeconds: totalEstimatedSeconds,
            targetWPM: safeWPM,
            targetDurationSeconds: normalizedTarget,
            pageCount: parsedPages.count,
            hasExplicitHeading: hasExplicitHeading
        )
    }
}

// MARK: - Stacked Bar Geometry Solver (Pure Foundation)

nonisolated struct SectionBarSegmentRect: Equatable, Sendable {
    let segment: SectionDurationSegment
    let x: Double
    let width: Double
    let colorIndex: Int
    let isCoalescedTail: Bool
    let coalescedCount: Int
    let exceedsBudget: Bool
    let exactSecondsWeight: Double

    nonisolated init(
        segment: SectionDurationSegment,
        x: Double,
        width: Double,
        colorIndex: Int,
        isCoalescedTail: Bool,
        coalescedCount: Int,
        exceedsBudget: Bool,
        exactSecondsWeight: Double
    ) {
        self.segment = segment
        self.x = x
        self.width = width
        self.colorIndex = colorIndex
        self.isCoalescedTail = isCoalescedTail
        self.coalescedCount = coalescedCount
        self.exceedsBudget = exceedsBudget
        self.exactSecondsWeight = exactSecondsWeight
    }
}

nonisolated struct SectionBarLayout: Equatable, Sendable {
    let rects: [SectionBarSegmentRect]
    /// Visual X coordinate of the preset budget cap marker, interpolated inside the
    /// exact laid-out rect of the crossing segment so minimum-width clamping never
    /// causes visual drift. `nil` when within budget or no cap is set.
    let capLineX: Double?
    let filledWidth: Double
    let isOutlineOnlyPlaceholder: Bool

    nonisolated static let empty = SectionBarLayout(
        rects: [],
        capLineX: nil,
        filledWidth: 0,
        isOutlineOnlyPlaceholder: false
    )

    nonisolated init(
        rects: [SectionBarSegmentRect],
        capLineX: Double?,
        filledWidth: Double,
        isOutlineOnlyPlaceholder: Bool
    ) {
        self.rects = rects
        self.capLineX = capLineX
        self.filledWidth = filledWidth
        self.isOutlineOnlyPlaceholder = isOutlineOnlyPlaceholder
    }

    /// Resolves the laid-out rect hit by a horizontal coordinate `x`, returning `nil`
    /// when `x` falls in empty remaining-budget headroom outside `[-tolerance, filledWidth + tolerance]`.
    nonisolated func rect(atX x: Double, tolerance: Double = 0.0) -> SectionBarSegmentRect? {
        guard !rects.isEmpty, x.isFinite, tolerance.isFinite else { return nil }
        let safeTolerance = max(0.0, tolerance)
        guard x >= -safeTolerance && x <= filledWidth + safeTolerance else {
            return nil
        }
        for rect in rects {
            if x >= rect.x && x <= rect.x + rect.width {
                return rect
            }
        }
        var nearest = rects[0]
        var bestDistance = Double.greatestFiniteMagnitude
        for rect in rects {
            let center = rect.x + rect.width * 0.5
            let dist = abs(x - center)
            if dist < bestDistance {
                bestDistance = dist
                nearest = rect
            }
        }
        return nearest
    }

    /// Resolves the segment hit by a horizontal coordinate `x` within the filled bar region.
    nonisolated func segment(atX x: Double, tolerance: Double = 0.0) -> SectionDurationSegment? {
        rect(atX: x, tolerance: tolerance)?.segment
    }
}

nonisolated enum SectionBarLayoutSolver {
    /// Caps individual bar segments to prevent SwiftUI/Canvas overload on adversarial
    /// files with thousands of `#` headings. Excess tail segments coalesce cleanly.
    nonisolated static let maxRenderedSegments = 48

    nonisolated static func solve(
        breakdown: SectionDurationBreakdown,
        availableWidth: Double,
        gap: Double = 2.0,
        minSegmentWidth: Double = 6.0
    ) -> SectionBarLayout {
        guard availableWidth > 0, availableWidth.isFinite, !breakdown.segments.isEmpty else {
            return .empty
        }

        let isOutlineOnly = breakdown.totalExactSeconds <= 0 || !breakdown.totalExactSeconds.isFinite
        let activeEntries: [(segment: SectionDurationSegment, colorIndex: Int)]
        if isOutlineOnly {
            activeEntries = breakdown.segments.enumerated().map { ($0.element, $0.offset) }
        } else {
            activeEntries = breakdown.segments.enumerated().compactMap { index, segment in
                segment.exactSeconds > 0 ? (segment, index) : nil
            }
        }
        guard !activeEntries.isEmpty else { return .empty }

        // Coalesce tail when segment count exceeds `maxRenderedSegments`.
        struct Candidate {
            let segment: SectionDurationSegment
            let colorIndex: Int
            let weight: Double
            let isCoalescedTail: Bool
            let coalescedCount: Int
            let exceedsBudget: Bool
        }

        let candidates: [Candidate]
        if activeEntries.count <= maxRenderedSegments {
            candidates = activeEntries.map { entry in
                Candidate(
                    segment: entry.segment,
                    colorIndex: entry.colorIndex,
                    weight: isOutlineOnly ? 1.0 : entry.segment.exactSeconds,
                    isCoalescedTail: false,
                    coalescedCount: 1,
                    exceedsBudget: entry.segment.exceedsBudget
                )
            }
        } else {
            let headCount = maxRenderedSegments - 1
            let head = activeEntries.prefix(headCount).map { entry in
                Candidate(
                    segment: entry.segment,
                    colorIndex: entry.colorIndex,
                    weight: isOutlineOnly ? 1.0 : entry.segment.exactSeconds,
                    isCoalescedTail: false,
                    coalescedCount: 1,
                    exceedsBudget: entry.segment.exceedsBudget
                )
            }
            let tailSlice = activeEntries.dropFirst(headCount)
            let tailWeight = isOutlineOnly
                ? Double(tailSlice.count)
                : tailSlice.reduce(0.0) { $0 + $1.segment.exactSeconds }
            let tailOverBudget = tailSlice.contains { $0.segment.exceedsBudget }
            if let firstTail = tailSlice.first {
                let tailCandidate = Candidate(
                    segment: firstTail.segment,
                    colorIndex: firstTail.colorIndex,
                    weight: tailWeight,
                    isCoalescedTail: true,
                    coalescedCount: tailSlice.count,
                    exceedsBudget: tailOverBudget
                )
                candidates = head + [tailCandidate]
            } else {
                candidates = head
            }
        }

        let totalWeight = candidates.reduce(0.0) { $0 + $1.weight }
        guard totalWeight > 0, totalWeight.isFinite else { return .empty }

        // Under-budget scripts with a preset cap fill proportionally to `total / target`,
        // leaving visible remaining headroom; over-budget or uncapped scripts fill 100%.
        let targetFillFraction: Double
        if !isOutlineOnly,
           let target = breakdown.targetDurationSeconds,
           target > 0,
           !breakdown.isOverBudget {
            targetFillFraction = min(max(breakdown.totalExactSeconds / Double(target), 0.04), 1.0)
        } else {
            targetFillFraction = 1.0
        }

        let desiredFillWidth = availableWidth * targetFillFraction
        let gapCount = max(0, candidates.count - 1)
        let safeGap = gapCount > 0
            ? min(max(0.0, gap), (desiredFillWidth * 0.35) / Double(gapCount))
            : 0.0
        let totalGapWidth = safeGap * Double(gapCount)
        let usableWidth = max(0.0, desiredFillWidth - totalGapWidth)
        guard usableWidth > 0 else { return .empty }

        // Water-filling minimum-width allocation: guarantees sum(widths) == usableWidth,
        // every width >= effectiveMinWidth, and zero overflow even on narrow viewports.
        let effectiveMin = min(max(0.0, minSegmentWidth), usableWidth / Double(candidates.count))
        var widths = Array(repeating: 0.0, count: candidates.count)
        var locked = Array(repeating: false, count: candidates.count)
        var remainingWidth = usableWidth
        var remainingWeight = totalWeight

        while remainingWeight > 0 {
            var newlyLocked = false
            for idx in candidates.indices where !locked[idx] {
                let share = remainingWidth * (candidates[idx].weight / remainingWeight)
                if share < effectiveMin {
                    widths[idx] = effectiveMin
                    locked[idx] = true
                    remainingWidth -= effectiveMin
                    remainingWeight -= candidates[idx].weight
                    newlyLocked = true
                }
            }
            if !newlyLocked {
                for idx in candidates.indices where !locked[idx] {
                    widths[idx] = max(0.0, remainingWidth * (candidates[idx].weight / remainingWeight))
                }
                break
            }
        }

        var rects: [SectionBarSegmentRect] = []
        rects.reserveCapacity(candidates.count)
        var cursorX = 0.0
        for (idx, candidate) in candidates.enumerated() {
            let w = widths[idx].isFinite ? max(0.0, widths[idx]) : 0.0
            rects.append(
                SectionBarSegmentRect(
                    segment: candidate.segment,
                    x: cursorX,
                    width: w,
                    colorIndex: candidate.colorIndex,
                    isCoalescedTail: candidate.isCoalescedTail,
                    coalescedCount: candidate.coalescedCount,
                    exceedsBudget: candidate.exceedsBudget,
                    exactSecondsWeight: candidate.weight
                )
            )
            cursorX += w
            if idx + 1 < candidates.count {
                cursorX += safeGap
            }
        }

        // Interpolate the visual budget cap X coordinate strictly inside the laid-out
        // rect of the exact segment crossing `targetDurationSeconds`.
        var capLineX: Double? = nil
        if !isOutlineOnly,
           breakdown.isOverBudget,
           let target = breakdown.targetDurationSeconds,
           target > 0 {
            let targetDouble = Double(target)
            var cumulative = 0.0
            for rect in rects {
                let nextCumulative = cumulative + rect.exactSecondsWeight
                if targetDouble <= nextCumulative && rect.exactSecondsWeight > 0 {
                    let localFraction = min(max((targetDouble - cumulative) / rect.exactSecondsWeight, 0.0), 1.0)
                    let x = rect.x + rect.width * localFraction
                    capLineX = min(max(x, 0.0), availableWidth)
                    break
                }
                cumulative = nextCumulative
            }
            if capLineX == nil, let rawFrac = breakdown.budgetCapFraction {
                capLineX = min(max(rawFrac * availableWidth, 0.0), availableWidth)
            }
        }

        return SectionBarLayout(
            rects: rects,
            capLineX: capLineX,
            filledWidth: min(cursorX, availableWidth),
            isOutlineOnlyPlaceholder: isOutlineOnly
        )
    }
}

// MARK: - Unified Focus Target Resolver (macOS & iOS)

nonisolated struct ResolvedFocusTarget: Equatable, Sendable {
    let scrollRange: NSRange
    let selectionRange: NSRange
    let indicatorRange: NSRange?
    let hasSelection: Bool

    nonisolated init(
        scrollRange: NSRange,
        selectionRange: NSRange,
        indicatorRange: NSRange?,
        hasSelection: Bool
    ) {
        self.scrollRange = scrollRange
        self.selectionRange = selectionRange
        self.indicatorRange = indicatorRange
        self.hasSelection = hasSelection
    }
}

nonisolated enum SectionFocusTargetResolver {
    /// Resolves a `SpeakabilityFocusRequest`'s UTF-16 range against `textLength` for
    /// both diagnostic range selection (`selectRange == true`) and section caret jumps
    /// (`selectRange == false`), rejecting `NSNotFound` and negative inputs.
    nonisolated static func resolve(
        utf16Range: NSRange,
        textLength: Int,
        selectRange: Bool
    ) -> ResolvedFocusTarget? {
        guard textLength >= 0,
              utf16Range.location != NSNotFound,
              utf16Range.location >= 0,
              utf16Range.length >= 0 else {
            return nil
        }

        if selectRange {
            guard textLength > 0, utf16Range.location < textLength, utf16Range.length > 0 else {
                return nil
            }
            let clampedLength = min(utf16Range.length, textLength - utf16Range.location)
            guard clampedLength > 0 else { return nil }
            let clamped = NSRange(location: utf16Range.location, length: clampedLength)
            return ResolvedFocusTarget(
                scrollRange: clamped,
                selectionRange: clamped,
                indicatorRange: clamped,
                hasSelection: true
            )
        }

        // Caret-only section jump: supports empty pages (`textLength == 0`) and zero-length starts.
        let clampedLocation = min(utf16Range.location, textLength)
        let clampedLength = min(utf16Range.length, max(0, textLength - clampedLocation))
        let scroll = NSRange(location: clampedLocation, length: clampedLength)
        let caret = NSRange(location: clampedLocation, length: 0)
        return ResolvedFocusTarget(
            scrollRange: scroll,
            selectionRange: caret,
            indicatorRange: clampedLength > 0 ? scroll : nil,
            hasSelection: false
        )
    }

    /// Snaps a UTF-16 caret location to a valid composed-character sequence start so
    /// asynchronous focus jumps never split UTF-16 surrogate pairs (e.g., emoji `🎬`).
    nonisolated static func snappedCaretLocation(_ location: Int, in text: NSString) -> Int {
        let length = text.length
        guard length > 0 else { return 0 }
        let clamped = min(max(location, 0), length)
        guard clamped < length else { return length }
        let composed = text.rangeOfComposedCharacterSequence(at: clamped)
        guard composed.location != NSNotFound, composed.location >= 0, composed.location <= length else {
            return clamped
        }
        return composed.location
    }

    /// Snaps a UTF-16 `NSRange` to composed-character sequence boundaries so `ensureLayout`,
    /// `scrollRangeToVisible`, and `showFindIndicator` never split UTF-16 surrogate pairs.
    nonisolated static func snappedRange(_ range: NSRange, in text: NSString) -> NSRange {
        let length = text.length
        guard length > 0, range.location != NSNotFound, range.location >= 0, range.length >= 0 else {
            return NSRange(location: 0, length: 0)
        }
        let loc = min(range.location, length)
        let clampedLen = min(range.length, max(0, length - loc))
        if clampedLen == 0 {
            return NSRange(location: snappedCaretLocation(loc, in: text), length: 0)
        }
        let clamped = NSRange(location: loc, length: clampedLen)
        let snapped = text.rangeOfComposedCharacterSequences(for: clamped)
        guard snapped.location != NSNotFound,
              snapped.location >= 0,
              snapped.length >= 0,
              snapped.location <= length,
              snapped.length <= length - snapped.location else {
            return clamped
        }
        return snapped
    }
}
