//
//  URLArticleScriptConverter.swift
//  Dante for Creators
//
//  Deterministic dual-mode converter (Clean Full Text & Talking Points Cue Cards)
//  plus cached, Swift 6-safe `@Observable @MainActor URLScriptImportViewModel`
//  shared across macOS and iOS/iPadOS (Issue #40).
//

import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif
import Observation
import os

// MARK: - Import Mode & Options

nonisolated enum URLScriptImportMode: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case cleanFullText
    case talkingPoints

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cleanFullText: return "Clean Full Text"
        case .talkingPoints: return "Talking Points"
        }
    }

    var subtitle: String {
        switch self {
        case .cleanFullText: return "Readable script where headings become pages"
        case .talkingPoints: return "Concise bullet cue cards per section"
        }
    }

    var systemImage: String {
        switch self {
        case .cleanFullText: return "doc.text"
        case .talkingPoints: return "rectangle.stack"
        }
    }
}

nonisolated enum WebHeadingSplitLevel: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case h1AndH2
    case h1ThroughH3

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .h1AndH2:     return "Sections (H1 & H2)"
        case .h1ThroughH3: return "Subsections (H1–H3)"
        }
    }

    var shortLabel: String {
        switch self {
        case .h1AndH2:     return "H1 & H2"
        case .h1ThroughH3: return "H1–H3"
        }
    }

    var maxHeadingLevel: Int {
        switch self {
        case .h1AndH2:     return 2
        case .h1ThroughH3: return 3
        }
    }
}

nonisolated struct URLScriptImportOptions: Equatable, Hashable, Sendable {
    var mode: URLScriptImportMode
    var splitOnHeadings: Bool
    var headingSplitLevel: WebHeadingSplitLevel
    var preserveBoldEmphasis: Bool
    var targetWPM: Int

    init(
        mode: URLScriptImportMode = .cleanFullText,
        splitOnHeadings: Bool = true,
        headingSplitLevel: WebHeadingSplitLevel = .h1AndH2,
        preserveBoldEmphasis: Bool = true,
        targetWPM: Int = ScriptMetrics.defaultWPM
    ) {
        self.mode = mode
        self.splitOnHeadings = splitOnHeadings
        self.headingSplitLevel = headingSplitLevel
        self.preserveBoldEmphasis = preserveBoldEmphasis
        self.targetWPM = ScriptMetrics.clampedWPM(targetWPM)
    }
}

nonisolated struct URLImportedScriptResult: Equatable, Sendable {
    let title: String
    let pages: [String]
    let pageTitles: [String]
    let mode: URLScriptImportMode
    let detectedHeadingCount: Int
    let talkingPointCardCount: Int?
    let metrics: ScriptMetrics
    let sourceHost: String
    let languageHint: String?
    let isLikelyTruncatedByPaywall: Bool
    let wasTruncatedForSizeLimit: Bool

    var suggestedDisplayMode: PrompterDisplayMode {
        mode == .talkingPoints ? .talkingPoints : .teleprompter
    }

    func withTitle(_ customTitle: String) -> URLImportedScriptResult {
        let safe = WebTextSanitizer.sanitizeSingleLine(
            customTitle,
            maxCharacters: URLArticleScriptConverter.maxTitleCharacters,
            maxUTF8Bytes: URLArticleScriptConverter.maxTitleUTF8Bytes
        )
        let resolved = safe.isEmpty ? title : safe
        return URLImportedScriptResult(
            title: resolved,
            pages: pages,
            pageTitles: pageTitles,
            mode: mode,
            detectedHeadingCount: detectedHeadingCount,
            talkingPointCardCount: talkingPointCardCount,
            metrics: metrics,
            sourceHost: sourceHost,
            languageHint: languageHint,
            isLikelyTruncatedByPaywall: isLikelyTruncatedByPaywall,
            wasTruncatedForSizeLimit: wasTruncatedForSizeLimit
        )
    }
}

// MARK: - Dual-Mode Article -> Script Converter

nonisolated enum URLArticleScriptConverter {
    static let maxTitleCharacters = 200
    static let maxTitleUTF8Bytes = 240               // Well below StudioBonjour.maxTitleBytes (512)
    static let maxPageTitleCharacters = 120
    static let maxPageTitleUTF8Bytes = 160
    static let maxPages = StudioBonjour.maxPagesPerScript // 200
    static let maxCombinedUTF8Bytes = 400 * 1024     // Safely below StudioBonjour.maxSingleScriptBytes (512 KiB)

    static let maxTalkingPointCards = 24
    static let maxSentencesScoredPerSection = 80
    static let maxSentencesScoredTotal = 300
    static let maxBulletEffectiveWords = 28.0

    static func convert(
        _ article: ExtractedArticle,
        options: URLScriptImportOptions = URLScriptImportOptions()
    ) throws -> URLImportedScriptResult {
        let safeTitle = WebTextSanitizer.sanitizeSingleLine(
            article.title,
            maxCharacters: maxTitleCharacters,
            maxUTF8Bytes: maxTitleUTF8Bytes
        )
        let resolvedTitle = safeTitle.isEmpty ? article.sourceHost : safeTitle

        let rawPages: [String]
        let rawPageTitles: [String]
        let headingCount: Int

        switch options.mode {
        case .cleanFullText:
            let assembled = try convertCleanFullText(article, title: resolvedTitle, options: options)
            rawPages = assembled.pages
            rawPageTitles = assembled.pageTitles
            headingCount = assembled.detectedHeadingCount
        case .talkingPoints:
            let outlined = try convertTalkingPointsOutline(article, title: resolvedTitle, options: options)
            rawPages = outlined.pages
            rawPageTitles = outlined.pageTitles
            headingCount = outlined.detectedHeadingCount
        }

        let bounded = enforceSyncSizeGuardrails(
            title: resolvedTitle,
            pages: rawPages,
            pageTitles: rawPageTitles
        )
        guard !bounded.pages.isEmpty else {
            throw URLImportError.noReadableContent
        }

        let metrics = ScriptMetrics.measure(pages: bounded.pages, wordsPerMinute: options.targetWPM)
        let cardCount: Int? = options.mode == .talkingPoints
            ? TalkingPointsParser.parse(pages: bounded.pages, targetWPM: options.targetWPM).cards.count
            : nil

        return URLImportedScriptResult(
            title: resolvedTitle,
            pages: bounded.pages,
            pageTitles: bounded.pageTitles,
            mode: options.mode,
            detectedHeadingCount: headingCount,
            talkingPointCardCount: cardCount,
            metrics: metrics,
            sourceHost: article.sourceHost,
            languageHint: article.languageHint,
            isLikelyTruncatedByPaywall: article.isLikelyTruncatedByPaywall,
            wasTruncatedForSizeLimit: bounded.wasTruncated
        )
    }

    // MARK: - Mode 1: Clean Full Text

    private static func convertCleanFullText(
        _ article: ExtractedArticle,
        title: String,
        options: URLScriptImportOptions
    ) throws -> AssembledScriptPages {
        var importedBlocks: [ImportedBlock] = []
        importedBlocks.reserveCapacity(article.blocks.count)

        for block in article.blocks {
            switch block {
            case .heading(let level, let rawTitle):
                let cleanHeading = sanitizeWebHeadingForDante(rawTitle)
                if !cleanHeading.isEmpty {
                    importedBlocks.append(.heading(level: level, title: cleanHeading))
                }
            case .paragraph(let segments):
                let safeSegments = segments.map { seg in
                    StyledTextSegment(
                        text: sanitizeWebProseForDante(seg.text, neutralizeLiteralBoldStars: !seg.isBold),
                        isBold: seg.isBold
                    )
                }
                var formatted = ScriptImporter.formatCoalescedParagraph(
                    from: safeSegments,
                    preserveBold: options.preserveBoldEmphasis
                )
                formatted = neutralizeLeadingMarkdownHeadingPrefix(in: formatted)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !formatted.isEmpty {
                    importedBlocks.append(.paragraph(formatted))
                }
            case .bulletList(let items):
                let cleanItems = items
                    .map { item -> String in
                        let safe = sanitizeWebProseForDante(item, neutralizeLiteralBoldStars: true)
                            .replacingOccurrences(of: "\n", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let stripped = stripLeadingMarkdownBlockPrefix(safe)
                        return stripped.isEmpty ? "" : "- \(stripped)"
                    }
                    .filter { !$0.isEmpty }
                if !cleanItems.isEmpty {
                    importedBlocks.append(.paragraph(cleanItems.joined(separator: "\n")))
                }
            case .quote(let text):
                let safe = neutralizeLeadingMarkdownHeadingPrefix(
                    in: sanitizeWebProseForDante(text, neutralizeLiteralBoldStars: true)
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                if !safe.isEmpty {
                    importedBlocks.append(.paragraph("\"\(safe)\""))
                }
            }
        }

        do {
            return try ScriptImporter.assemblePages(
                from: importedBlocks,
                fallbackTitle: title,
                splitHeadings: options.splitOnHeadings,
                maxHeadingLevel: options.headingSplitLevel.maxHeadingLevel,
                skipEmptyHeadingWrappers: true
            )
        } catch {
            throw URLImportError.noReadableContent
        }
    }

    // MARK: - Mode 2: Talking Points (Cue Cards Outline)

    private nonisolated struct OutlineSection {
        var title: String
        var bulletItems: [String]
        var proseParagraphs: [String]
    }

    private nonisolated struct ScoredSentence {
        let originalIndex: Int
        let text: String
        let score: Double
        let tokenSet: Set<String>
    }

    private nonisolated struct OutlineCard {
        let headline: String
        let subBullets: [String]
    }

    private static func convertTalkingPointsOutline(
        _ article: ExtractedArticle,
        title: String,
        options: URLScriptImportOptions
    ) throws -> AssembledScriptPages {
        let maxHeadingLevel = options.headingSplitLevel.maxHeadingLevel
        var sections: [OutlineSection] = []
        var currentSection = OutlineSection(title: title, bulletItems: [], proseParagraphs: [])
        var qualifyingHeadings = 0

        func flushSection() {
            if !currentSection.bulletItems.isEmpty || !currentSection.proseParagraphs.isEmpty {
                sections.append(currentSection)
            }
        }

        for block in article.blocks {
            switch block {
            case .heading(let level, let rawHeading):
                let cleanHeading = sanitizeWebHeadingForDante(rawHeading)
                guard !cleanHeading.isEmpty else { continue }
                if level <= maxHeadingLevel {
                    qualifyingHeadings += 1
                    flushSection()
                    currentSection = OutlineSection(title: cleanHeading, bulletItems: [], proseParagraphs: [])
                } else {
                    currentSection.proseParagraphs.append(cleanHeading)
                }
            case .paragraph(let segments):
                let joined = segments.map(\.text).joined()
                let clean = sanitizeWebProseForDante(joined, neutralizeLiteralBoldStars: true)
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    currentSection.proseParagraphs.append(clean)
                }
            case .bulletList(let items):
                for item in items {
                    let clean = cleanTalkingPointLine(item)
                    if !clean.isEmpty {
                        currentSection.bulletItems.append(clean)
                    }
                }
            case .quote(let text):
                let clean = cleanTalkingPointLine(text)
                if !clean.isEmpty {
                    currentSection.proseParagraphs.append("\"\(clean)\"")
                }
            }
        }
        flushSection()

        guard !sections.isEmpty else {
            throw URLImportError.noReadableContent
        }

        // Allocate card budget cleanly across sections (`<= maxTalkingPointCards` total).
        let titleKeywords = extractKeywords(from: title)
        let perSectionTarget = max(1, min(4, maxTalkingPointCards / max(1, sections.count)))
        var remainingBudget = maxTalkingPointCards
        var totalSentencesScored = 0
        let perSectionSentenceLimit = min(
            maxSentencesScoredPerSection,
            max(12, maxSentencesScoredTotal / max(1, sections.count))
        )

        var renderedSections: [(title: String, markdown: String)] = []

        for (secIdx, section) in sections.enumerated() {
            guard remainingBudget > 0 else { break }
            let sectionsLeft = max(1, sections.count - secIdx)
            let capForThisSection = min(remainingBudget, max(1, min(4, max(perSectionTarget, remainingBudget / sectionsLeft))))

            let cards = extractCards(
                from: section,
                titleKeywords: titleKeywords,
                languageHint: article.languageHint,
                maxCards: capForThisSection,
                perSectionSentenceLimit: perSectionSentenceLimit,
                totalSentencesScored: &totalSentencesScored
            )
            guard !cards.isEmpty else { continue }
            remainingBudget -= cards.count

            var lines: [String] = []
            // Always keep `# <Section Title>` on line 1 so `TalkingPointsParser.parse(pages:)` preserves
            // `card.sectionTitle` across both single-page and multi-page decks (`COR-1`).
            let safeSecTitle = sanitizeWebHeadingForDante(section.title)
            if !safeSecTitle.isEmpty {
                lines.append("# \(safeSecTitle)")
            }

            for (cardIdx, card) in cards.enumerated() {
                if cardIdx > 0 {
                    lines.append("") // Blank line ONLY between distinct cards (`COR-1`)
                }
                lines.append("- \(card.headline)")
                for sub in card.subBullets {
                    lines.append("  - \(sub)") // 2-space indent, ZERO blank line before sub-bullets
                }
            }

            renderedSections.append((safeSecTitle.isEmpty ? title : safeSecTitle, lines.joined(separator: "\n")))
        }

        guard !renderedSections.isEmpty else {
            throw URLImportError.noReadableContent
        }

        if options.splitOnHeadings && renderedSections.count > 1 && qualifyingHeadings > 0 {
            return AssembledScriptPages(
                pages: renderedSections.map(\.markdown),
                pageTitles: renderedSections.map(\.title),
                detectedHeadingCount: qualifyingHeadings
            )
        } else {
            let combined = renderedSections.map(\.markdown).joined(separator: "\n\n")
            return AssembledScriptPages(
                pages: [combined],
                pageTitles: [title],
                detectedHeadingCount: qualifyingHeadings
            )
        }
    }

    private static func extractCards(
        from section: OutlineSection,
        titleKeywords: Set<String>,
        languageHint: String?,
        maxCards: Int,
        perSectionSentenceLimit: Int,
        totalSentencesScored: inout Int
    ) -> [OutlineCard] {
        guard maxCards > 0 else { return [] }
        let sectionKeywords = titleKeywords.union(extractKeywords(from: section.title))

        // Collect candidate points with strict per-section and global bounds (`SEC-M3`, `M-5`).
        var candidates: [ScoredSentence] = []
        var shortFallbackCandidates: [ScoredSentence] = []
        var orderIndex = 0
        var scoredInSection = 0

        for rawBullet in section.bulletItems {
            guard scoredInSection < perSectionSentenceLimit,
                  totalSentencesScored < maxSentencesScoredTotal else {
                break
            }
            let boundedRaw = rawBullet.count > 1_024 ? String(rawBullet.prefix(1_024)) : rawBullet
            let trimmed = clampBulletLine(cleanTalkingPointLine(boundedRaw))
            guard !trimmed.isEmpty,
                  TalkingPointsParser.effectiveWordCount(for: trimmed) > 0,
                  trimmed.contains(where: { $0.isLetter || $0.isNumber }) else {
                continue
            }
            let tokens = extractKeywords(from: trimmed)
            let score = scorePoint(
                trimmed,
                isLead: orderIndex == 0,
                isAuthorBullet: true,
                keywords: sectionKeywords,
                tokens: tokens
            )
            candidates.append(ScoredSentence(originalIndex: orderIndex, text: trimmed, score: score, tokenSet: tokens))
            orderIndex += 1
            scoredInSection += 1
            totalSentencesScored += 1
        }

        for (paraIdx, paragraph) in section.proseParagraphs.enumerated() {
            guard scoredInSection < perSectionSentenceLimit,
                  totalSentencesScored < maxSentencesScoredTotal else {
                break
            }
            let boundedPara = paragraph.count > 4_096 ? String(paragraph.prefix(4_096)) : paragraph
            let sentences = splitSentences(boundedPara, languageHint: languageHint)
            for (sentIdx, rawSent) in sentences.enumerated() {
                guard scoredInSection < perSectionSentenceLimit,
                      totalSentencesScored < maxSentencesScoredTotal else {
                    break
                }
                let cleaned = clampBulletLine(cleanTalkingPointLine(rawSent))
                guard !cleaned.isEmpty, cleaned.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
                let effWords = TalkingPointsParser.effectiveWordCount(for: cleaned)
                guard effWords >= 1.0 else { continue }

                let tokens = extractKeywords(from: cleaned)
                let score = scorePoint(
                    cleaned,
                    isLead: (paraIdx == 0 && sentIdx == 0) || sentIdx == 0,
                    isAuthorBullet: false,
                    keywords: sectionKeywords,
                    tokens: tokens
                )
                let scored = ScoredSentence(originalIndex: orderIndex, text: cleaned, score: score, tokenSet: tokens)
                if effWords >= 3.0 {
                    candidates.append(scored)
                } else {
                    shortFallbackCandidates.append(scored)
                }
                orderIndex += 1
                scoredInSection += 1
                totalSentencesScored += 1
            }
        }

        if candidates.isEmpty {
            candidates = shortFallbackCandidates
        }
        guard !candidates.isEmpty else { return [] }

        // Select top non-redundant points in O(S * K) where K <= maxTalkingPointCards (`PERF-3`).
        let ranked = candidates.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.originalIndex < rhs.originalIndex
        }

        let totalPickLimit = min(candidates.count, maxCards * 2) // Primary headlines + optional 1 supporting sub-bullet
        var selected: [ScoredSentence] = []
        selected.reserveCapacity(totalPickLimit)

        for candidate in ranked {
            guard selected.count < totalPickLimit else { break }
            let isDuplicate = selected.contains { existing in
                jaccardSimilarity(existing.tokenSet, candidate.tokenSet) > 0.65
            }
            if !isDuplicate {
                selected.append(candidate)
            }
        }

        // Restore original narrative order so the creator reads points in logical sequence.
        selected.sort { $0.originalIndex < $1.originalIndex }

        if selected.count <= maxCards {
            return selected.map { OutlineCard(headline: $0.text, subBullets: []) }
        }

        // Group adjacent supporting points as 1–2 indented sub-bullets under their parent card.
        var cards: [OutlineCard] = []
        var cursor = 0
        while cursor < selected.count && cards.count < maxCards {
            let cardsRemaining = maxCards - cards.count
            let itemsRemaining = selected.count - cursor
            let extrasForThisCard = max(0, min(2, itemsRemaining - cardsRemaining))
            let headline = selected[cursor].text
            cursor += 1
            var subs: [String] = []
            for _ in 0..<extrasForThisCard where cursor < selected.count {
                subs.append(selected[cursor].text)
                cursor += 1
            }
            cards.append(OutlineCard(headline: headline, subBullets: subs))
        }
        return cards
    }

    private static func scorePoint(
        _ text: String,
        isLead: Bool,
        isAuthorBullet: Bool,
        keywords: Set<String>,
        tokens: Set<String>
    ) -> Double {
        var score = 1.0
        if isLead { score += 2.0 }
        if isAuthorBullet { score += 1.6 }

        // Numeric / stat / percentage / currency / quoted claim salience
        if text.contains(where: { $0.isNumber }) { score += 1.0 }
        if text.contains("%") || text.contains("$") || text.contains("€") || text.contains("£") || text.contains("\"") {
            score += 0.7
        }

        // Keyword overlap with article title + section heading
        if !keywords.isEmpty && !tokens.isEmpty {
            let overlap = tokens.intersection(keywords).count
            score += min(2.0, Double(overlap) * 0.65)
        }

        // CJK-safe conciseness sweet spot (8–26 effective words preferred)
        let effWords = TalkingPointsParser.effectiveWordCount(for: text)
        if effWords >= 7.0 && effWords <= 26.0 {
            score += 1.0
        } else if effWords > 38.0 {
            score -= 0.8
        } else if effWords < 5.0 {
            score -= 0.6
        }

        return score
    }

    // MARK: - Sentence Splitting (`NLTokenizer` + Deterministic Fallback, `COR-6`)

    static func splitSentences(_ text: String, languageHint: String? = nil) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        #if canImport(NaturalLanguage)
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = trimmed
        if let languageHint, !languageHint.isEmpty {
            let primary = ScriptLanguageVariants.primaryLanguageCode(languageHint)
            if !primary.isEmpty {
                tokenizer.setLanguage(NLLanguage(rawValue: primary))
            }
        }
        var sentences: [String] = []
        tokenizer.enumerateTokens(in: trimmed.startIndex..<trimmed.endIndex) { range, _ in
            let s = String(trimmed[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty {
                sentences.append(s)
            }
            return sentences.count < maxSentencesScoredPerSection
        }
        if !sentences.isEmpty {
            return sentences
        }
        #endif

        // Deterministic fallback for platforms/locales where NLTokenizer emits nothing
        var out: [String] = []
        var buffer = ""
        for ch in trimmed {
            buffer.append(ch)
            if ch == "." || ch == "!" || ch == "?" || ch == "。" || ch == "！" || ch == "？" {
                let s = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { out.append(s) }
                buffer.removeAll(keepingCapacity: true)
            }
        }
        let remainder = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty { out.append(remainder) }
        return out
    }

    // MARK: - Dante Parser-Safe Sanitization Helpers (`COR-1`, `COR-8`)

    /// Converts literal `[` and `]` into `(` and `)` so web prose (e.g. `[sic]`, `[5m]`, `[30s]`)
    /// is never hijacked as a stage cue, duration timer, or skipped Smart Follow annotation (`COR-1`).
    static func sanitizeWebProseForDante(_ raw: String, neutralizeLiteralBoldStars: Bool) -> String {
        var text = WebTextSanitizer.sanitize(raw)
        if text.contains("[") || text.contains("]") {
            text = text
                .replacingOccurrences(of: "[", with: "(")
                .replacingOccurrences(of: "]", with: ")")
        }
        if neutralizeLiteralBoldStars && text.contains("**") {
            text = text.replacingOccurrences(of: "**", with: "*")
        }
        return text
    }

    static func sanitizeWebHeadingForDante(_ raw: String) -> String {
        var text = WebTextSanitizer.sanitizeSingleLine(raw, maxCharacters: maxPageTitleCharacters, maxUTF8Bytes: maxPageTitleUTF8Bytes)
        text = text
            .replacingOccurrences(of: "[", with: "(")
            .replacingOccurrences(of: "]", with: ")")
            .replacingOccurrences(of: "**", with: "")
        // Strip leading/trailing `#` characters that could confuse ATX heading parsers
        while text.hasPrefix("#") {
            text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        while text.hasSuffix(" #") {
            text = String(text.dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Neutralizes leading `# ` (1–6 hashes + space) at the start of non-heading prose lines
    /// so Clean Full Text paragraphs like `"# 1 priority..."` aren't parsed as unspoken headings (`COR-1`).
    private static func neutralizeLeadingMarkdownHeadingPrefix(in text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var modified = false
        let fixed = lines.map { lineSub -> String in
            let s = String(lineSub)
            let trimmed = s.drop(while: { $0 == " " })
            let hashes = trimmed.prefix(while: { $0 == "#" }).count
            if hashes >= 1 && hashes <= 6 {
                let after = trimmed.dropFirst(hashes)
                if after.first == " " || after.first == "\t" {
                    modified = true
                    return String(after.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
            }
            return s
        }
        return modified ? fixed.joined(separator: "\n") : text
    }

    private static func cleanTalkingPointLine(_ raw: String) -> String {
        var s = sanitizeWebProseForDante(raw, neutralizeLiteralBoldStars: true)
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        s = stripLeadingMarkdownBlockPrefix(s)
        // Collapse repeated spaces
        var out = ""
        out.reserveCapacity(s.count)
        var inSpace = false
        for ch in s {
            if ch.isWhitespace {
                if !inSpace && !out.isEmpty {
                    out.append(" ")
                    inSpace = true
                }
            } else {
                out.append(ch)
                inSpace = false
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    private static func stripLeadingMarkdownBlockPrefix(_ raw: String) -> String {
        // Zero-copy Substring slicing guarantees strict O(n) complexity on repeated `> ` prefixes (`SEC-B4`).
        var s: Substring = raw[...]
        func dropLeadingSpaces() {
            while let first = s.first, first == " " || first == "\t" {
                s = s.dropFirst()
            }
        }
        dropLeadingSpaces()

        while !s.isEmpty {
            if s.hasPrefix("```") || s.hasPrefix("~~~") || s.hasPrefix("---") || s.hasPrefix("***") || s.hasPrefix("___") {
                s = s.dropFirst(3)
                dropLeadingSpaces()
                continue
            }
            if s.hasPrefix("> ") || s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("+ ") || s.hasPrefix("• ") {
                s = s.dropFirst(2)
                dropLeadingSpaces()
                continue
            }
            if s.hasPrefix("#") {
                let hashes = s.prefix(while: { $0 == "#" }).count
                if hashes <= 6 {
                    let after = s.dropFirst(hashes)
                    if after.first == " " || after.first == "\t" {
                        s = after
                        dropLeadingSpaces()
                        continue
                    }
                }
            }
            let digits = s.prefix(while: { $0.isNumber })
            if !digits.isEmpty && digits.count <= 4 {
                let rest = s.dropFirst(digits.count)
                if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
                    s = rest.dropFirst(2)
                    dropLeadingSpaces()
                    continue
                }
            }
            break
        }
        return String(s).trimmingCharacters(in: .whitespaces)
    }

    private static func clampBulletLine(_ line: String) -> String {
        let bounded = line.count > 1_024 ? String(line.prefix(1_024)) : line
        let effWords = TalkingPointsParser.effectiveWordCount(for: bounded)
        guard effWords > maxBulletEffectiveWords else { return bounded }

        // Clamp cleanly on word/character boundary without breaking CJK or mid-word Latin.
        let words = bounded.split(whereSeparator: \.isWhitespace)
        if words.count > 1 {
            var kept: [Substring] = []
            var running = 0.0
            for w in words {
                let wCount = max(1.0, TalkingPointsParser.effectiveWordCount(for: String(w)))
                if !kept.isEmpty && running + wCount > maxBulletEffectiveWords {
                    break
                }
                kept.append(w)
                running += wCount
            }
            let joined = kept.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ",;:—–- "))
            return joined.isEmpty ? bounded : "\(joined)…"
        } else {
            // Unspaced CJK / Thai sentence
            let maxChars = Int(maxBulletEffectiveWords * 2.2)
            guard bounded.count > maxChars else { return bounded }
            return String(bounded.prefix(maxChars)) + "…"
        }
    }

    private static let stopWords: Set<String> = [
        "the", "and", "for", "that", "this", "with", "from", "have", "were", "been",
        "will", "would", "could", "should", "into", "about", "their", "there", "which",
        "when", "what", "where", "they", "them", "these", "those", "your", "more", "than",
        "also", "just", "over", "such", "only", "very", "some", "most", "other", "after",
    ]

    private static func extractKeywords(from text: String) -> Set<String> {
        let tokens = PromptScript.splitWords(text.lowercased())
        var result = Set<String>()
        for token in tokens {
            let stripped = token.trimmingCharacters(in: .punctuationCharacters)
            guard !stripped.isEmpty else { continue }
            let isCJKToken = stripped.unicodeScalars.first?.isPromptCJK == true
            guard (isCJKToken || stripped.count >= 2), !stopWords.contains(stripped) else { continue }
            result.insert(stripped)
        }
        return result
    }

    private static func jaccardSimilarity(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty && !b.isEmpty else { return 0.0 }
        let intersection = a.intersection(b).count
        guard intersection > 0 else { return 0.0 }
        let union = a.count + b.count - intersection
        return union > 0 ? Double(intersection) / Double(union) : 0.0
    }

    // MARK: - Sync-Safe Size Guardrails (`API-2`, `COR-7`)

    private static func enforceSyncSizeGuardrails(
        title: String,
        pages: [String],
        pageTitles: [String]
    ) -> (pages: [String], pageTitles: [String], wasTruncated: Bool) {
        var wasTruncated = false
        var remainingBytes = max(1_024, maxCombinedUTF8Bytes - title.utf8.count)
        var finalPages: [String] = []
        var finalTitles: [String] = []

        let count = min(pages.count, maxPages)
        if pages.count > maxPages {
            wasTruncated = true
        }

        for idx in 0..<count {
            let rawTitle = idx < pageTitles.count ? pageTitles[idx] : "Page \(idx + 1)"
            let safeTitle = WebTextSanitizer.sanitizeSingleLine(
                rawTitle,
                maxCharacters: maxPageTitleCharacters,
                maxUTF8Bytes: maxPageTitleUTF8Bytes
            )
            let resolvedTitle = safeTitle.isEmpty ? "Page \(idx + 1)" : safeTitle
            let titleBytes = resolvedTitle.utf8.count

            guard remainingBytes > titleBytes + 32 else {
                wasTruncated = true
                break
            }

            let rawPage = pages[idx]
            let pageBytes = rawPage.utf8.count
            if titleBytes + pageBytes <= remainingBytes {
                finalPages.append(rawPage)
                finalTitles.append(resolvedTitle)
                remainingBytes -= (titleBytes + pageBytes)
            } else {
                let allowedBodyBytes = remainingBytes - titleBytes
                var truncated = truncateCleanly(rawPage, maxUTF8Bytes: allowedBodyBytes)
                truncated = balanceBoldMarkersIfNeeded(truncated)
                if !truncated.isEmpty {
                    finalPages.append(truncated)
                    finalTitles.append(resolvedTitle)
                }
                wasTruncated = true
                break
            }
        }

        return (finalPages, finalTitles, wasTruncated)
    }

    private static func truncateCleanly(_ text: String, maxUTF8Bytes: Int) -> String {
        guard text.utf8.count > maxUTF8Bytes else { return text }
        let hardCut = WebTextSanitizer.truncateToUTF8Bytes(text, maxBytes: maxUTF8Bytes)
        if let lastPara = hardCut.range(of: "\n\n", options: .backwards),
           hardCut.distance(from: hardCut.startIndex, to: lastPara.lowerBound) > hardCut.count / 2 {
            return String(hardCut[..<lastPara.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let lastLine = hardCut.lastIndex(of: "\n"),
           hardCut.distance(from: hardCut.startIndex, to: lastLine) > hardCut.count / 2 {
            return String(hardCut[..<lastLine]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return hardCut
    }

    private static func balanceBoldMarkersIfNeeded(_ text: String) -> String {
        // Count `**` occurrences; if odd after truncation, strip the dangling trailing `**`.
        var count = 0
        var lastRange: Range<String.Index>? = nil
        var cursor = text.startIndex
        while let r = text.range(of: "**", range: cursor..<text.endIndex) {
            count += 1
            lastRange = r
            cursor = r.upperBound
        }
        if !count.isMultiple(of: 2), let lastRange {
            var copy = text
            copy.removeSubrange(lastRange)
            return copy.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }
}

// MARK: - Shared @Observable @MainActor ViewModel (`PERF-1`, `FM-5`, `SIMP-2`)

nonisolated enum URLScriptImportPhase: Equatable, Sendable {
    case idle
    case fetching(host: String)
    case preview(ExtractedArticle)
    case error(URLImportError)
}

@Observable
@MainActor
final class URLScriptImportViewModel {
    static let maxRenderedPreviewCharacters = 12_000

    var urlInput: String
    var editableTitle: String = ""
    var selectedFolderID: UUID?
    var switchToTalkingPointsMode: Bool = false
    var selectedPreviewPageIndex: Int = 0

    private(set) var phase: URLScriptImportPhase = .idle
    /// Cached conversion result recomputed ONLY when `(article, mode, splitHeadings, headingSplitLevel, preserveBoldEmphasis)` changes (`PERF-1`).
    private(set) var previewResult: URLImportedScriptResult?
    private(set) var hasCommitted: Bool = false

    var mode: URLScriptImportMode {
        didSet {
            guard mode != oldValue else { return }
            if mode != .talkingPoints {
                switchToTalkingPointsMode = false
            }
            recomputePreview()
        }
    }

    var splitHeadings: Bool {
        didSet {
            guard splitHeadings != oldValue else { return }
            recomputePreview()
        }
    }

    var headingSplitLevel: WebHeadingSplitLevel {
        didSet {
            guard headingSplitLevel != oldValue else { return }
            recomputePreview()
        }
    }

    let preserveBoldEmphasis: Bool
    let targetWPM: Int

    @ObservationIgnored private let fetcher: any WebArticleFetching
    @ObservationIgnored nonisolated private let fetchTaskBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private var requestGeneration: UInt64 = 0

    init(
        initialURLString: String = "",
        initialFolderID: UUID? = nil,
        defaultSplitHeadings: Bool = true,
        defaultPreserveBold: Bool = true,
        targetWPM: Int = ScriptMetrics.defaultWPM,
        fetcher: any WebArticleFetching = URLSessionWebArticleFetcher()
    ) {
        self.urlInput = initialURLString
        self.selectedFolderID = initialFolderID
        self.mode = .cleanFullText
        self.splitHeadings = defaultSplitHeadings
        self.headingSplitLevel = .h1AndH2
        self.preserveBoldEmphasis = defaultPreserveBold
        self.targetWPM = ScriptMetrics.clampedWPM(targetWPM)
        self.fetcher = fetcher
    }

    deinit {
        let task = fetchTaskBox.withLock { slot -> Task<Void, Never>? in
            let existing = slot
            slot = nil
            return existing
        }
        task?.cancel()
    }

    var isFetching: Bool {
        if case .fetching = phase { return true }
        return false
    }

    var extractedArticle: ExtractedArticle? {
        if case .preview(let article) = phase { return article }
        return nil
    }

    var currentError: URLImportError? {
        if case .error(let err) = phase { return err }
        return nil
    }

    var canFetch: Bool {
        !isFetching && !urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canCommitImport: Bool {
        !hasCommitted && previewResult != nil && !isFetching
    }

    /// Bounded preview text for the currently selected preview page (`<= 12,000` chars) so CoreText never stalls (`PERF-1`).
    var activePreviewPageText: String {
        guard let result = previewResult, !result.pages.isEmpty else { return "" }
        let safeIndex = max(0, min(selectedPreviewPageIndex, result.pages.count - 1))
        let pageText = result.pages[safeIndex]
        if pageText.count <= Self.maxRenderedPreviewCharacters {
            return pageText
        }
        return String(pageText.prefix(Self.maxRenderedPreviewCharacters)) + "\n\n… (preview truncated — full page will be imported)"
    }

    var activePreviewPageTitle: String {
        guard let result = previewResult, !result.pageTitles.isEmpty else { return "" }
        let safeIndex = max(0, min(selectedPreviewPageIndex, result.pageTitles.count - 1))
        return result.pageTitles[safeIndex]
    }

    func fetch() {
        cancelFetch()
        let rawInput = urlInput

        let validated: ValidatedWebURL
        switch WebURLValidator.validate(rawInput) {
        case .success(let ok):
            validated = ok
        case .failure(let error):
            previewResult = nil
            phase = .error(error)
            return
        }

        requestGeneration &+= 1
        let generation = requestGeneration
        phase = .fetching(host: validated.displayHost)
        previewResult = nil
        selectedPreviewPageIndex = 0
        hasCommitted = false

        let fetcherRef = self.fetcher
        let initialMode = self.mode
        let initialSplit = self.splitHeadings
        let initialPreserveBold = self.preserveBoldEmphasis
        let wpm = self.targetWPM
        let targetURLString = validated.url.absoluteString

        // Perform network fetch, HTML extraction, and initial conversion off `@MainActor` (`PERF-1`)
        // while forwarding outer Task cancellation immediately into the detached worker.
        let task = Task { [weak self] in
            do {
                let detached = Task.detached(priority: .userInitiated) { () async throws -> (ExtractedArticle, WebHeadingSplitLevel, URLImportedScriptResult) in
                    let fetched = try await fetcherRef.fetch(urlString: targetURLString)
                    try Task.checkCancellation()
                    let article = try HTMLReadabilityExtractor.extract(from: fetched)
                    try Task.checkCancellation()
                    let resolvedLevel: WebHeadingSplitLevel =
                        (article.headingCounts.h1AndH2 == 0 && article.headingCounts.h3 >= 1)
                        ? .h1ThroughH3
                        : .h1AndH2
                    let opts = URLScriptImportOptions(
                        mode: initialMode,
                        splitOnHeadings: initialSplit && article.headingCounts.hasSplitCapableHeadings,
                        headingSplitLevel: resolvedLevel,
                        preserveBoldEmphasis: initialPreserveBold,
                        targetWPM: wpm
                    )
                    let converted = try URLArticleScriptConverter.convert(article, options: opts)
                    return (article, resolvedLevel, converted)
                }
                let outcome = try await withTaskCancellationHandler {
                    try await detached.value
                } onCancel: {
                    detached.cancel()
                }

                guard let self, self.requestGeneration == generation, !Task.isCancelled else { return }
                self.clearTaskBoxIfMatching(generation: generation)
                let (article, resolvedLevel, converted) = outcome
                self.headingSplitLevel = resolvedLevel
                self.editableTitle = converted.title
                self.phase = .preview(article)
                self.previewResult = converted
                self.selectedPreviewPageIndex = 0
            } catch is CancellationError {
                guard let self, self.requestGeneration == generation else { return }
                self.clearTaskBoxIfMatching(generation: generation)
                if case .fetching = self.phase {
                    self.phase = .idle
                }
            } catch let importError as URLImportError {
                guard let self, self.requestGeneration == generation else { return }
                self.clearTaskBoxIfMatching(generation: generation)
                self.previewResult = nil
                self.phase = .error(importError)
            } catch {
                guard let self, self.requestGeneration == generation else { return }
                self.clearTaskBoxIfMatching(generation: generation)
                self.previewResult = nil
                self.phase = .error(.networkFailure("Could not fetch this webpage. Please try again."))
            }
        }

        fetchTaskBox.withLock { slot in
            slot?.cancel()
            slot = task
        }
    }

    func cancelFetch() {
        requestGeneration &+= 1
        let existing = fetchTaskBox.withLock { slot -> Task<Void, Never>? in
            let current = slot
            slot = nil
            return current
        }
        existing?.cancel()
        if case .fetching = phase {
            phase = .idle
        }
    }

    func applySuggestedHTTPSAndFetch() {
        guard case .error(.insecureScheme(let suggested?)) = phase else { return }
        urlInput = suggested
        fetch()
    }

    /// Triggers auto-fetch for Quick Composer handoffs: valid `https://` fetches immediately,
    /// while `http://` pre-fills and shows `.insecureScheme(suggestedHTTPS:)` for explicit confirmation (`UX-6`).
    func handleInitialURLOnAppear() {
        let trimmed = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, phase == .idle else { return }
        switch WebURLValidator.validate(trimmed) {
        case .success:
            fetch()
        case .failure(let error):
            phase = .error(error)
        }
    }

    /// Atomically reserves commit so double-clicking/tapping Import cannot create duplicate scripts (`FM-5`).
    func beginCommit() -> URLImportedScriptResult? {
        guard !hasCommitted, let result = previewResult else { return nil }
        hasCommitted = true
        return result.withTitle(editableTitle)
    }

    func rollbackCommitGuard() {
        hasCommitted = false
    }

    func clearSensitiveStateOnDismiss() {
        cancelFetch()
        urlInput = ""
        editableTitle = ""
        previewResult = nil
        phase = .idle
        hasCommitted = false
    }

    private func clearTaskBoxIfMatching(generation: UInt64) {
        guard requestGeneration == generation else { return }
        fetchTaskBox.withLock { $0 = nil }
    }

    private func recomputePreview() {
        guard case .preview(let article) = phase else {
            previewResult = nil
            return
        }
        let opts = URLScriptImportOptions(
            mode: mode,
            splitOnHeadings: splitHeadings && article.headingCounts.hasSplitCapableHeadings,
            headingSplitLevel: headingSplitLevel,
            preserveBoldEmphasis: preserveBoldEmphasis,
            targetWPM: targetWPM
        )
        if let converted = try? URLArticleScriptConverter.convert(article, options: opts) {
            previewResult = converted
            selectedPreviewPageIndex = max(0, min(selectedPreviewPageIndex, max(0, converted.pages.count - 1)))
        } else if mode == .talkingPoints {
            // Preserve the fetched `.preview(article)` instead of discarding it on local mode toggle (`M-5`).
            var fallbackOpts = opts
            fallbackOpts.mode = .cleanFullText
            if let fallback = try? URLArticleScriptConverter.convert(article, options: fallbackOpts) {
                previewResult = fallback
                selectedPreviewPageIndex = max(0, min(selectedPreviewPageIndex, max(0, fallback.pages.count - 1)))
            }
        }
    }
}
