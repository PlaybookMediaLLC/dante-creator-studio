//
//  TalkingPointsDeck.swift
//  Dante for Creators
//
//  Pure Foundation-only shared core for Talking Points / Cue Cards mode:
//  Markdown bullet & heading parser, section/card duration budgets,
//  sanitized Smart Follow spoken script mapping, and per-card timer state.
//

import Foundation

nonisolated enum PrompterDisplayMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case teleprompter
    case talkingPoints

    var id: String { rawValue }

    var label: String {
        switch self {
        case .teleprompter:  return "Teleprompter"
        case .talkingPoints: return "Talking Points"
        }
    }

    var shortLabel: String {
        switch self {
        case .teleprompter:  return "Teleprompter"
        case .talkingPoints: return "Cue Cards"
        }
    }

    var systemImage: String {
        switch self {
        case .teleprompter:  return "text.alignleft"
        case .talkingPoints: return "rectangle.stack"
        }
    }
}

nonisolated struct TalkingPointSubBullet: Identifiable, Equatable, Hashable, Codable, Sendable {
    let id: Int
    let rawText: String
    let displayText: String
    let indentLevel: Int                   // 1 or 2
    let promptCharacterRange: Range<Int>   // Swift Character range in spokenPromptScript
}

nonisolated struct TalkingPointCard: Identifiable, Equatable, Hashable, Codable, Sendable {
    let id: Int
    let index: Int
    let sourcePageIndex: Int               // 0 for single-page; exact page index for multi-page decks
    let sectionTitle: String?
    let headline: String
    let subBullets: [TalkingPointSubBullet]
    let stageCues: [String]
    let explicitDurationSeconds: Int?
    let targetDurationSeconds: Int
    let spokenWordCount: Int
    let rawSourceStartOffset: Int          // Swift Character offset in \n-normalized page text
    let rawSourceEndOffset: Int
    let promptCharacterRange: Range<Int>   // Swift Character range in spokenPromptScript
    let completionCharacterOffset: Int     // upperBound of last matchable word in this card
    let isFallbackProse: Bool
    /// Clean spoken text stripped of Markdown syntax, timers, stage cues, and stray brackets.
    let spokenText: String
}

nonisolated struct TalkingPointsDeck: Equatable, Sendable {
    let cards: [TalkingPointCard]
    let totalTargetSeconds: Int
    let hasStructuredBullets: Bool
    let spokenPromptScript: PromptScript

    static let empty = TalkingPointsDeck(
        cards: [],
        totalTargetSeconds: 0,
        hasStructuredBullets: false,
        spokenPromptScript: PromptScript("")
    )

    var formattedTotalDuration: String {
        ScriptMetrics.formattedDuration(seconds: totalTargetSeconds)
    }

    /// Computes the next card index driven by Smart Follow recognition progress.
    /// - Never auto-advances out of cue-only cards (`spokenWordCount == 0`).
    /// - Never auto-advances past the final card (keeps creator in control while ad-libbing).
    /// - Caps single-step voice jumps to at most +1 card unless a further card has >= 2 matched words.
    func nextCardIndex(from currentIndex: Int, recognizedCharacterCount: Int) -> Int {
        guard !cards.isEmpty, cards.indices.contains(currentIndex) else {
            return max(0, min(currentIndex, max(0, cards.count - 1)))
        }
        let current = cards[currentIndex]
        guard current.spokenWordCount > 0 else { return currentIndex }
        guard currentIndex + 1 < cards.count else { return currentIndex }

        let nextIdx = currentIndex + 1
        // Advance to immediate next card once current card is completed or next card's spoken words begin.
        let completedCurrent = recognizedCharacterCount >= current.completionCharacterOffset
        let enteredNext = cards[nextIdx].spokenWordCount > 0
            && recognizedCharacterCount > cards[nextIdx].promptCharacterRange.lowerBound
        guard completedCurrent || enteredNext else { return currentIndex }

        // Check if recognizer jumped deeply into a later card (require >= 2 matchable words inside target card).
        for candidateIdx in stride(from: cards.count - 1, through: nextIdx + 1, by: -1) {
            let card = cards[candidateIdx]
            guard card.spokenWordCount >= 2,
                  recognizedCharacterCount > card.promptCharacterRange.lowerBound else {
                continue
            }
            let matchedInside = spokenPromptScript.words.reduce(0) { count, word in
                guard !word.isAnnotation,
                      word.text.contains(where: { $0.isLetter || $0.isNumber }),
                      word.characterRange.lowerBound >= card.promptCharacterRange.lowerBound,
                      word.characterRange.upperBound <= card.promptCharacterRange.upperBound,
                      word.characterRange.upperBound <= recognizedCharacterCount else {
                    return count
                }
                return count + 1
            }
            if matchedInside >= 2 {
                return candidateIdx
            }
        }

        return nextIdx
    }
}

nonisolated enum TalkingPointsTimerUrgency: Equatable, Sendable {
    case normal
    case warning
    case overtime
}

nonisolated struct TalkingPointsTimerState: Equatable, Sendable {
    let targetDurationSeconds: Int
    let elapsedSeconds: Int

    init(targetDurationSeconds: Int, elapsedSeconds: Int) {
        self.targetDurationSeconds = max(1, targetDurationSeconds)
        self.elapsedSeconds = max(0, elapsedSeconds)
    }

    init(targetDurationSeconds: Int, elapsedSeconds: TimeInterval) {
        let clampedSeconds = elapsedSeconds.isFinite ? Int(max(0, elapsedSeconds).rounded(.down)) : 0
        self.init(targetDurationSeconds: targetDurationSeconds, elapsedSeconds: clampedSeconds)
    }

    /// Signed remaining seconds (negative when overtime).
    var remainingSeconds: Int {
        targetDurationSeconds - elapsedSeconds
    }

    var overtimeSeconds: Int {
        max(0, elapsedSeconds - targetDurationSeconds)
    }

    var isOvertime: Bool {
        elapsedSeconds > targetDurationSeconds
    }

    var progress: Double {
        min(1.0, max(0.0, Double(elapsedSeconds) / Double(targetDurationSeconds)))
    }

    var urgency: TalkingPointsTimerUrgency {
        if isOvertime { return .overtime }
        let remainingRatio = Double(remainingSeconds) / Double(targetDurationSeconds)
        if remainingSeconds <= 5 || remainingRatio <= 0.20 {
            return .warning
        }
        return .normal
    }

    var formattedDisplay: String {
        if isOvertime {
            return "+\(Self.formatMinutesSeconds(overtimeSeconds))"
        }
        return Self.formatMinutesSeconds(max(0, remainingSeconds))
    }

    var formattedRemaining: String {
        formattedDisplay
    }

    var compactWarningBadge: String? {
        switch urgency {
        case .normal:
            return nil
        case .warning:
            return "\(max(0, remainingSeconds))s left"
        case .overtime:
            return formattedDisplay
        }
    }

    var accessibilityValue: String {
        if isOvertime {
            let over = overtimeSeconds
            return over == 1 ? "1 second overtime" : "\(over) seconds overtime"
        }
        let rem = max(0, remainingSeconds)
        return rem == 1 ? "1 second remaining" : "\(rem) seconds remaining"
    }

    static func formatMinutesSeconds(_ totalSeconds: Int) -> String {
        let clamped = max(0, totalSeconds)
        let minutes = clamped / 60
        let seconds = clamped % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

nonisolated enum TalkingPointsParser {
    private struct LineSpan {
        let text: String
        let startOffset: Int
        let endOffset: Int
    }

    private struct DraftSubBullet {
        let rawText: String
        var displayText: String
        let indentLevel: Int
        var spokenText: String
        var explicitDurationSeconds: Int?
        var stageCues: [String]
    }

    private struct DraftCard {
        let sourcePageIndex: Int
        let sectionID: Int
        let sectionTitle: String?
        let sectionBudgetSeconds: Int?
        var headline: String
        var subBullets: [DraftSubBullet]
        var stageCues: [String]
        var explicitDurationSeconds: Int?
        var rawSourceStartOffset: Int
        var rawSourceEndOffset: Int
        var isFallbackProse: Bool
        var spokenHeadline: String
    }

    static func parse(
        _ rawText: String,
        targetWPM: Int = ScriptMetrics.defaultWPM,
        defaultCardSeconds: Int = 20
    ) -> TalkingPointsDeck {
        parse(pages: [rawText], targetWPM: targetWPM, defaultCardSeconds: defaultCardSeconds)
    }

    /// Parses multiple pages independently so every card retains its exact `sourcePageIndex`
    /// and valid `rawSourceStartOffset..<rawSourceEndOffset` inside `\n`-normalized `pages[sourcePageIndex]`.
    static func parse(
        pages: [String],
        targetWPM: Int = ScriptMetrics.defaultWPM,
        defaultCardSeconds: Int = 20
    ) -> TalkingPointsDeck {
        let safeWPM = ScriptMetrics.clampedWPM(targetWPM)
        let safeDefaultSeconds = max(5, min(300, defaultCardSeconds))

        var allDrafts: [DraftCard] = []
        var anyStructuredBullets = false
        var nextSectionID = 1

        for (pageIndex, pageText) in pages.enumerated() {
            let normalized = PromptInlineEditor.normalizeLineEndings(pageText)
            if normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                continue
            }
            let (pageDrafts, structured, updatedSectionID) = parseSinglePage(
                normalized,
                pageIndex: pageIndex,
                startingSectionID: nextSectionID
            )
            nextSectionID = updatedSectionID
            if structured { anyStructuredBullets = true }
            allDrafts.append(contentsOf: pageDrafts)
        }

        guard !allDrafts.isEmpty else { return .empty }

        // Resolve target durations (including section budget distribution with floor 5s and zero NaN).
        let targetDurations = resolveTargetDurations(
            for: allDrafts,
            targetWPM: safeWPM,
            defaultCardSeconds: safeDefaultSeconds
        )

        // Build clean spoken text per card and assemble one unified spokenPromptScript.
        var cardSpokenTexts: [String] = []
        cardSpokenTexts.reserveCapacity(allDrafts.count)
        var cardSpokenTokenCounts: [Int] = []
        cardSpokenTokenCounts.reserveCapacity(allDrafts.count)
        var subBulletTokenCountsByCard: [[Int]] = []
        subBulletTokenCountsByCard.reserveCapacity(allDrafts.count)

        for draft in allDrafts {
            var pieces: [String] = []
            let cleanHeadline = sanitizeForSpeech(draft.spokenHeadline)
            if !cleanHeadline.isEmpty {
                pieces.append(cleanHeadline)
            }
            var subCounts: [Int] = []
            for sub in draft.subBullets {
                let cleanSub = sanitizeForSpeech(sub.spokenText)
                subCounts.append(PromptScript.splitWords(cleanSub).count)
                if !cleanSub.isEmpty {
                    pieces.append(cleanSub)
                }
            }
            let joinedCardSpoken = pieces.joined(separator: " ")
            cardSpokenTexts.append(joinedCardSpoken)
            cardSpokenTokenCounts.append(PromptScript.splitWords(joinedCardSpoken).count)
            subBulletTokenCountsByCard.append(subCounts)
        }

        let joinedDeckSpoken = cardSpokenTexts
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let spokenPrompt = PromptScript(joinedDeckSpoken)

        // Map each card's spoken tokens directly onto `spokenPrompt.words` (exact Character ranges).
        let words = spokenPrompt.words
        var wordCursor = 0
        var builtCards: [TalkingPointCard] = []
        builtCards.reserveCapacity(allDrafts.count)

        for (idx, draft) in allDrafts.enumerated() {
            let cardTokenCount = cardSpokenTokenCounts[idx]
            let startWordIdx = wordCursor
            let endWordIdx = min(words.count, startWordIdx + cardTokenCount)
            wordCursor = endWordIdx

            let cardRange: Range<Int>
            if startWordIdx < endWordIdx {
                let lower = words[startWordIdx].characterRange.lowerBound
                let upper = words[endWordIdx - 1].characterRange.upperBound
                cardRange = lower..<upper
            } else {
                let anchor = startWordIdx < words.count
                    ? words[startWordIdx].characterRange.lowerBound
                    : spokenPrompt.characterCount
                cardRange = anchor..<anchor
            }

            // Derive matchable spoken word count & completion offset strictly from spokenPrompt.words.
            var matchableCount = 0
            var lastMatchableUpper = cardRange.lowerBound
            if startWordIdx < endWordIdx {
                for wIdx in startWordIdx..<endWordIdx {
                    let w = words[wIdx]
                    if !w.isAnnotation && w.text.contains(where: { $0.isLetter || $0.isNumber }) {
                        matchableCount += 1
                        lastMatchableUpper = w.characterRange.upperBound
                    }
                }
            }

            // Build sub-bullet character ranges.
            let headlineCount = PromptScript.splitWords(sanitizeForSpeech(draft.spokenHeadline)).count
            var subCursor = min(endWordIdx, startWordIdx + headlineCount)
            var builtSubs: [TalkingPointSubBullet] = []
            builtSubs.reserveCapacity(draft.subBullets.count)
            for (subIdx, sub) in draft.subBullets.enumerated() {
                let count = subBulletTokenCountsByCard[idx][subIdx]
                let subStart = subCursor
                let subEnd = min(endWordIdx, subStart + count)
                subCursor = subEnd
                let subRange: Range<Int>
                if subStart < subEnd {
                    subRange = words[subStart].characterRange.lowerBound..<words[subEnd - 1].characterRange.upperBound
                } else {
                    subRange = cardRange.lowerBound..<cardRange.lowerBound
                }
                builtSubs.append(
                    TalkingPointSubBullet(
                        id: subIdx,
                        rawText: sub.rawText,
                        displayText: sub.displayText,
                        indentLevel: sub.indentLevel,
                        promptCharacterRange: subRange
                    )
                )
            }

            // Explicit card duration: parent headline duration, else sum of explicit sub-bullet durations.
            let subDurationSum = draft.subBullets.compactMap(\.explicitDurationSeconds).reduce(0, +)
            let resolvedExplicit: Int? = draft.explicitDurationSeconds
                ?? (subDurationSum > 0 ? min(3600, subDurationSum) : nil)

            builtCards.append(
                TalkingPointCard(
                    id: idx,
                    index: idx,
                    sourcePageIndex: draft.sourcePageIndex,
                    sectionTitle: draft.sectionTitle,
                    headline: draft.headline,
                    subBullets: builtSubs,
                    stageCues: draft.stageCues,
                    explicitDurationSeconds: resolvedExplicit,
                    targetDurationSeconds: targetDurations[idx],
                    spokenWordCount: matchableCount,
                    rawSourceStartOffset: draft.rawSourceStartOffset,
                    rawSourceEndOffset: draft.rawSourceEndOffset,
                    promptCharacterRange: cardRange,
                    completionCharacterOffset: lastMatchableUpper,
                    isFallbackProse: draft.isFallbackProse,
                    spokenText: cardSpokenTexts[idx]
                )
            )
        }

        let totalSeconds = builtCards.reduce(0) { $0 + $1.targetDurationSeconds }
        return TalkingPointsDeck(
            cards: builtCards,
            totalTargetSeconds: totalSeconds,
            hasStructuredBullets: anyStructuredBullets,
            spokenPromptScript: spokenPrompt
        )
    }

    // MARK: - Single Page Parsing

    private static func parseSinglePage(
        _ normalized: String,
        pageIndex: Int,
        startingSectionID: Int
    ) -> ([DraftCard], Bool, Int) {
        let lines = splitLinesWithOffsets(normalized)
        var inCodeFence = false
        var fenceChar: Character = "`"
        var hasTopLevelBullets = false

        // First pass: detect if this page has structured bullets outside fenced code blocks.
        for line in lines {
            if let toggled = checkCodeFence(line.text, inFence: inCodeFence, fenceChar: fenceChar) {
                inCodeFence = toggled.inFence
                fenceChar = toggled.fenceChar
                continue
            }
            if inCodeFence { continue }
            if isHorizontalRule(line.text) { continue }
            if parseBulletLine(line.text) != nil {
                hasTopLevelBullets = true
                break
            }
        }

        if hasTopLevelBullets {
            let (cards, nextID) = parseStructuredPage(
                lines: lines,
                pageIndex: pageIndex,
                startingSectionID: startingSectionID
            )
            return (cards, true, nextID)
        } else {
            let (cards, nextID) = parseFallbackProsePage(
                lines: lines,
                pageIndex: pageIndex,
                startingSectionID: startingSectionID
            )
            return (cards, false, nextID)
        }
    }

    private static func parseStructuredPage(
        lines: [LineSpan],
        pageIndex: Int,
        startingSectionID: Int
    ) -> ([DraftCard], Int) {
        var drafts: [DraftCard] = []
        var sectionID = startingSectionID
        var currentSectionTitle: String?
        var currentSectionBudget: Int?
        var pendingOrphanHeading: (title: String, budget: Int?, cues: [String], start: Int, end: Int, secID: Int)?
        var currentCard: DraftCard?
        var inCodeFence = false
        var fenceChar: Character = "`"

        func flushCurrentCard() {
            if let card = currentCard {
                drafts.append(card)
                currentCard = nil
            }
        }

        func flushOrphanHeadingIfUnused() {
            if let orphan = pendingOrphanHeading {
                drafts.append(
                    DraftCard(
                        sourcePageIndex: pageIndex,
                        sectionID: orphan.secID,
                        sectionTitle: nil,
                        sectionBudgetSeconds: nil,
                        headline: orphan.title,
                        subBullets: [],
                        stageCues: orphan.cues,
                        explicitDurationSeconds: orphan.budget,
                        rawSourceStartOffset: orphan.start,
                        rawSourceEndOffset: orphan.end,
                        isFallbackProse: false,
                        spokenHeadline: orphan.title
                    )
                )
                pendingOrphanHeading = nil
            }
        }

        for line in lines {
            if let toggled = checkCodeFence(line.text, inFence: inCodeFence, fenceChar: fenceChar) {
                inCodeFence = toggled.inFence
                fenceChar = toggled.fenceChar
                if var card = currentCard {
                    card.rawSourceEndOffset = line.endOffset
                    currentCard = card
                }
                continue
            }

            if inCodeFence {
                if var card = currentCard {
                    let trimmed = line.text.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty {
                        card.subBullets.append(
                            DraftSubBullet(
                                rawText: line.text,
                                displayText: trimmed,
                                indentLevel: 1,
                                spokenText: trimmed,
                                explicitDurationSeconds: nil,
                                stageCues: []
                            )
                        )
                    }
                    card.rawSourceEndOffset = line.endOffset
                    currentCard = card
                }
                continue
            }

            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushCurrentCard()
                continue
            }

            if isHorizontalRule(line.text) {
                flushCurrentCard()
                continue
            }

            if let heading = parseHeadingLine(line.text) {
                flushCurrentCard()
                flushOrphanHeadingIfUnused()
                sectionID += 1
                let parsed = parseInlineElements(heading)
                currentSectionTitle = parsed.displayText.isEmpty ? nil : parsed.displayText
                currentSectionBudget = parsed.explicitDurationSeconds
                if let title = currentSectionTitle {
                    pendingOrphanHeading = (
                        title: title,
                        budget: parsed.explicitDurationSeconds,
                        cues: parsed.stageCues,
                        start: line.startOffset,
                        end: line.endOffset,
                        secID: sectionID
                    )
                }
                continue
            }

            if let bullet = parseBulletLine(line.text) {
                let parsed = parseInlineElements(bullet.content)
                let indentSpaces = leadingIndentWidth(line.text)

                if indentSpaces >= 2, var active = currentCard {
                    let level = min(2, max(1, indentSpaces / 2))
                    active.subBullets.append(
                        DraftSubBullet(
                            rawText: line.text,
                            displayText: parsed.displayText,
                            indentLevel: level,
                            spokenText: parsed.spokenText,
                            explicitDurationSeconds: parsed.explicitDurationSeconds,
                            stageCues: parsed.stageCues
                        )
                    )
                    active.stageCues.append(contentsOf: parsed.stageCues)
                    active.rawSourceEndOffset = line.endOffset
                    currentCard = active
                } else {
                    flushCurrentCard()
                    pendingOrphanHeading = nil
                    let headlineDisplay = parsed.displayText.isEmpty
                        ? (parsed.stageCues.first ?? trimmed)
                        : parsed.displayText
                    currentCard = DraftCard(
                        sourcePageIndex: pageIndex,
                        sectionID: sectionID,
                        sectionTitle: currentSectionTitle,
                        sectionBudgetSeconds: currentSectionBudget,
                        headline: headlineDisplay,
                        subBullets: [],
                        stageCues: parsed.stageCues,
                        explicitDurationSeconds: parsed.explicitDurationSeconds,
                        rawSourceStartOffset: line.startOffset,
                        rawSourceEndOffset: line.endOffset,
                        isFallbackProse: false,
                        spokenHeadline: parsed.spokenText
                    )
                }
                continue
            }

            // Indented continuation or standalone non-bullet line inside a structured script.
            let strippedQuote = stripBlockquotePrefix(line.text)
            let parsed = parseInlineElements(strippedQuote)
            let indentSpaces = leadingIndentWidth(line.text)

            if indentSpaces >= 2, var active = currentCard {
                if !active.subBullets.isEmpty {
                    let lastIdx = active.subBullets.count - 1
                    if !parsed.displayText.isEmpty {
                        active.subBullets[lastIdx].displayText = joinNonEmpty(active.subBullets[lastIdx].displayText, parsed.displayText)
                    }
                    if !parsed.spokenText.isEmpty {
                        active.subBullets[lastIdx].spokenText = joinNonEmpty(active.subBullets[lastIdx].spokenText, parsed.spokenText)
                    }
                    if active.subBullets[lastIdx].explicitDurationSeconds == nil {
                        active.subBullets[lastIdx].explicitDurationSeconds = parsed.explicitDurationSeconds
                    }
                    active.subBullets[lastIdx].stageCues.append(contentsOf: parsed.stageCues)
                } else {
                    if !parsed.displayText.isEmpty {
                        active.headline = joinNonEmpty(active.headline, parsed.displayText)
                    }
                    if !parsed.spokenText.isEmpty {
                        active.spokenHeadline = joinNonEmpty(active.spokenHeadline, parsed.spokenText)
                    }
                    if active.explicitDurationSeconds == nil {
                        active.explicitDurationSeconds = parsed.explicitDurationSeconds
                    }
                }
                active.stageCues.append(contentsOf: parsed.stageCues)
                active.rawSourceEndOffset = line.endOffset
                currentCard = active
            } else {
                flushCurrentCard()
                pendingOrphanHeading = nil
                let headlineDisplay = parsed.displayText.isEmpty
                    ? (parsed.stageCues.first ?? trimmed)
                    : parsed.displayText
                currentCard = DraftCard(
                    sourcePageIndex: pageIndex,
                    sectionID: sectionID,
                    sectionTitle: currentSectionTitle,
                    sectionBudgetSeconds: currentSectionBudget,
                    headline: headlineDisplay,
                    subBullets: [],
                    stageCues: parsed.stageCues,
                    explicitDurationSeconds: parsed.explicitDurationSeconds,
                    rawSourceStartOffset: line.startOffset,
                    rawSourceEndOffset: line.endOffset,
                    isFallbackProse: false,
                    spokenHeadline: parsed.spokenText
                )
            }
        }

        flushCurrentCard()
        flushOrphanHeadingIfUnused()
        return (drafts, sectionID + 1)
    }

    private static func parseFallbackProsePage(
        lines: [LineSpan],
        pageIndex: Int,
        startingSectionID: Int
    ) -> ([DraftCard], Int) {
        var drafts: [DraftCard] = []
        var sectionID = startingSectionID
        var currentSectionTitle: String?
        var currentSectionBudget: Int?
        var pendingOrphanHeading: (title: String, budget: Int?, cues: [String], start: Int, end: Int, secID: Int)?
        var paragraphLines: [LineSpan] = []
        var inCodeFence = false
        var fenceChar: Character = "`"

        func flushOrphanHeadingIfUnused() {
            if let orphan = pendingOrphanHeading {
                drafts.append(
                    DraftCard(
                        sourcePageIndex: pageIndex,
                        sectionID: orphan.secID,
                        sectionTitle: nil,
                        sectionBudgetSeconds: nil,
                        headline: orphan.title,
                        subBullets: [],
                        stageCues: orphan.cues,
                        explicitDurationSeconds: orphan.budget,
                        rawSourceStartOffset: orphan.start,
                        rawSourceEndOffset: orphan.end,
                        isFallbackProse: true,
                        spokenHeadline: orphan.title
                    )
                )
                pendingOrphanHeading = nil
            }
        }

        func flushParagraph() {
            guard let firstLine = paragraphLines.first, let lastLine = paragraphLines.last else { return }
            let rawStart = firstLine.startOffset
            let rawEnd = lastLine.endOffset
            let rawCombined = paragraphLines
                .map(\.text)
                .joined(separator: "\n")
            let strippedCombined = paragraphLines
                .map { stripBlockquotePrefix($0.text) }
                .joined(separator: "\n")
            paragraphLines.removeAll(keepingCapacity: true)

            pendingOrphanHeading = nil
            let parsed = parseInlineElements(strippedCombined)
            let display = parsed.displayText.isEmpty ? (parsed.stageCues.first ?? "") : parsed.displayText
            guard !display.isEmpty || !parsed.stageCues.isEmpty else { return }

            // Chunk long prose paragraphs into digestible cards (~55 Latin words / ~120 CJK chars).
            let effectiveCount = effectiveWordCount(for: parsed.spokenText)
            if effectiveCount > 55 {
                let chunked = chunkLongProseParagraph(
                    rawParagraph: rawCombined,
                    rawParagraphStart: rawStart,
                    pageIndex: pageIndex,
                    sectionID: sectionID,
                    sectionTitle: currentSectionTitle,
                    sectionBudget: currentSectionBudget
                )
                if !chunked.isEmpty {
                    drafts.append(contentsOf: chunked)
                    return
                }
            }

            drafts.append(
                DraftCard(
                    sourcePageIndex: pageIndex,
                    sectionID: sectionID,
                    sectionTitle: currentSectionTitle,
                    sectionBudgetSeconds: currentSectionBudget,
                    headline: display,
                    subBullets: [],
                    stageCues: parsed.stageCues,
                    explicitDurationSeconds: parsed.explicitDurationSeconds,
                    rawSourceStartOffset: rawStart,
                    rawSourceEndOffset: rawEnd,
                    isFallbackProse: true,
                    spokenHeadline: parsed.spokenText
                )
            )
        }

        for line in lines {
            if let toggled = checkCodeFence(line.text, inFence: inCodeFence, fenceChar: fenceChar) {
                inCodeFence = toggled.inFence
                fenceChar = toggled.fenceChar
                continue
            }
            if inCodeFence {
                paragraphLines.append(line)
                continue
            }

            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || isHorizontalRule(line.text) {
                flushParagraph()
                continue
            }

            if let heading = parseHeadingLine(line.text) {
                flushParagraph()
                flushOrphanHeadingIfUnused()
                sectionID += 1
                let parsed = parseInlineElements(heading)
                currentSectionTitle = parsed.displayText.isEmpty ? nil : parsed.displayText
                currentSectionBudget = parsed.explicitDurationSeconds
                if let title = currentSectionTitle {
                    pendingOrphanHeading = (
                        title: title,
                        budget: parsed.explicitDurationSeconds,
                        cues: parsed.stageCues,
                        start: line.startOffset,
                        end: line.endOffset,
                        secID: sectionID
                    )
                }
                continue
            }

            paragraphLines.append(line)
        }

        flushParagraph()
        flushOrphanHeadingIfUnused()
        return (drafts, sectionID + 1)
    }

    private static func chunkLongProseParagraph(
        rawParagraph: String,
        rawParagraphStart: Int,
        pageIndex: Int,
        sectionID: Int,
        sectionTitle: String?,
        sectionBudget: Int?
    ) -> [DraftCard] {
        let prompt = PromptScript(rawParagraph)
        let rawRanges = PromptInlineEditor.rawWordRanges(in: rawParagraph, prompt: prompt)
        guard prompt.sentenceStartOffsets.count > 1, rawRanges.count == prompt.words.count else {
            return []
        }

        let chars = Array(rawParagraph)
        var sentenceRawSpans: [Range<Int>] = []
        for (i, startOffset) in prompt.sentenceStartOffsets.enumerated() {
            let endOffset = i + 1 < prompt.sentenceStartOffsets.count
                ? prompt.sentenceStartOffsets[i + 1]
                : prompt.characterCount
            var firstWord: Int?
            var lastWord: Int?
            for (wIdx, word) in prompt.words.enumerated() {
                if word.characterRange.lowerBound >= startOffset && word.characterRange.lowerBound < endOffset {
                    if firstWord == nil { firstWord = wIdx }
                    lastWord = wIdx
                }
            }
            if let f = firstWord, let l = lastWord {
                sentenceRawSpans.append(rawRanges[f].lowerBound..<rawRanges[l].upperBound)
            }
        }

        guard sentenceRawSpans.count > 1 else { return [] }

        var cards: [DraftCard] = []
        var bucketStart = sentenceRawSpans[0].lowerBound
        var bucketEnd = sentenceRawSpans[0].upperBound
        var bucketWords: Double = 0

        func flushBucket() {
            let slice = String(chars[bucketStart..<bucketEnd])
            let displaySlice = slice
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { stripBlockquotePrefix(String($0)) }
                .joined(separator: "\n")
            let parsed = parseInlineElements(displaySlice)
            let display = parsed.displayText.isEmpty ? (parsed.stageCues.first ?? displaySlice) : parsed.displayText
            cards.append(
                DraftCard(
                    sourcePageIndex: pageIndex,
                    sectionID: sectionID,
                    sectionTitle: sectionTitle,
                    sectionBudgetSeconds: sectionBudget,
                    headline: display,
                    subBullets: [],
                    stageCues: parsed.stageCues,
                    explicitDurationSeconds: parsed.explicitDurationSeconds,
                    rawSourceStartOffset: rawParagraphStart + bucketStart,
                    rawSourceEndOffset: rawParagraphStart + bucketEnd,
                    isFallbackProse: true,
                    spokenHeadline: parsed.spokenText
                )
            )
        }

        for (i, span) in sentenceRawSpans.enumerated() {
            let slice = String(chars[span])
            let wordsCount = effectiveWordCount(for: slice)
            if i == 0 {
                bucketStart = span.lowerBound
                bucketEnd = span.upperBound
                bucketWords = wordsCount
            } else if bucketWords + wordsCount > 45 && bucketWords >= 12 {
                flushBucket()
                bucketStart = span.lowerBound
                bucketEnd = span.upperBound
                bucketWords = wordsCount
            } else {
                bucketEnd = span.upperBound
                bucketWords += wordsCount
            }
        }
        flushBucket()
        return cards
    }

    // MARK: - Duration Budget Resolution

    private static func resolveTargetDurations(
        for drafts: [DraftCard],
        targetWPM: Int,
        defaultCardSeconds: Int
    ) -> [Int] {
        var resolved = Array(repeating: defaultCardSeconds, count: drafts.count)

        // Group card indices by sectionID to distribute section budgets cleanly.
        var indicesBySection: [Int: [Int]] = [:]
        for (idx, draft) in drafts.enumerated() {
            indicesBySection[draft.sectionID, default: []].append(idx)
        }

        for (_, indices) in indicesBySection {
            let sectionBudget = drafts[indices[0]].sectionBudgetSeconds
            var explicitSum = 0
            var untimedIndices: [Int] = []

            for idx in indices {
                let draft = drafts[idx]
                let subSum = draft.subBullets.compactMap(\.explicitDurationSeconds).reduce(0, +)
                if let explicit = draft.explicitDurationSeconds ?? (subSum > 0 ? min(3600, subSum) : nil) {
                    let clamped = max(1, min(3600, explicit))
                    resolved[idx] = clamped
                    explicitSum += clamped
                } else {
                    untimedIndices.append(idx)
                }
            }

            if let budget = sectionBudget, budget > 0, !untimedIndices.isEmpty {
                let remaining = max(0, budget - explicitSum)
                if remaining > 0 {
                    let weights = untimedIndices.map { idx -> Double in
                        let combined = ([drafts[idx].spokenHeadline] + drafts[idx].subBullets.map(\.spokenText))
                            .joined(separator: " ")
                        return max(1.0, effectiveWordCount(for: combined))
                    }
                    let totalWeight = max(1.0, weights.reduce(0, +))
                    for (pos, idx) in untimedIndices.enumerated() {
                        let share = Int((Double(remaining) * (weights[pos] / totalWeight)).rounded())
                        resolved[idx] = max(5, min(3600, share))
                    }
                } else {
                    for idx in untimedIndices {
                        resolved[idx] = max(5, defaultCardSeconds)
                    }
                }
            } else {
                for idx in untimedIndices {
                    let combined = ([drafts[idx].spokenHeadline] + drafts[idx].subBullets.map(\.spokenText))
                        .joined(separator: " ")
                    let effWords = effectiveWordCount(for: combined)
                    let estimated = effWords > 0
                        ? Int(ceil(effWords / (Double(targetWPM) / 60.0)))
                        : 0
                    resolved[idx] = max(5, min(3600, max(defaultCardSeconds, estimated)))
                }
            }
        }

        return resolved
    }

    // MARK: - Inline Markdown, Links, Timers & Speech Sanitization

    private struct InlineParseResult {
        let displayText: String
        let spokenText: String
        let explicitDurationSeconds: Int?
        let stageCues: [String]
    }

    private static func parseInlineElements(_ raw: String) -> InlineParseResult {
        // 1. Protect inline code spans (`...`) using sentinel tokens so `[0]` inside code is never parsed as a cue.
        var protectedCode: [String] = []
        var working = replaceInlineCodeSpans(in: raw) { codeBody in
            let token = "\u{E000}CODE\(protectedCode.count)\u{E001}"
            protectedCode.append(codeBody)
            return token
        }

        // 2. Strip Markdown images `![alt](url)` -> "" and convert links `[label](url)` -> `label`.
        working = stripMarkdownImagesAndLinks(working)

        // 2b. Unwrap balanced `[LOCKED: ...]` delimiters so locked sponsor copy remains visible and spoken.
        working = unwrapLockedBlockDelimiters(in: working)

        // 3. Extract `[duration]` tags and `[stage cues]`.
        var explicitDuration: Int?
        var stageCues: [String] = []
        var displayChars: [Character] = []
        let chars = Array(working)
        var i = 0

        while i < chars.count {
            if chars[i] == "[" {
                if let closeIdx = chars[(i + 1)...].firstIndex(of: "]") {
                    let inner = String(chars[(i + 1)..<closeIdx])
                    let fullTag = String(chars[i...closeIdx])
                    if let seconds = parseDurationTag(inner) {
                        if explicitDuration == nil {
                            explicitDuration = seconds
                        }
                    } else {
                        let trimmedInner = inner.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedInner.isEmpty {
                            stageCues.append(fullTag)
                        }
                    }
                    i = closeIdx + 1
                    continue
                }
            }
            displayChars.append(chars[i])
            i += 1
        }

        var cleaned = String(displayChars)

        // 4. Strip inline Markdown emphasis (`**bold**`, `__bold__`, `*italic*`, `_italic_`, `~~strike~~`).
        cleaned = stripInlineMarkdown(cleaned)

        // 5. Restore protected inline code bodies cleanly (without backticks).
        for (idx, body) in protectedCode.enumerated() {
            cleaned = cleaned.replacingOccurrences(of: "\u{E000}CODE\(idx)\u{E001}", with: body)
        }

        let displayText = collapseSpaces(cleaned)
        let spokenText = sanitizeForSpeech(displayText)

        return InlineParseResult(
            displayText: displayText,
            spokenText: spokenText,
            explicitDurationSeconds: explicitDuration,
            stageCues: stageCues
        )
    }

    /// Replaces balanced `[LOCKED:` / `]` delimiters with spaces so inner sponsor copy
    /// stays visible and spoken while nested `[stage cues]` remain intact for downstream extraction.
    private static func unwrapLockedBlockDelimiters(in text: String) -> String {
        guard StageCueParser.containsLockedPrefix(in: text) else { return text }
        let scan = StageCueParser.scanBracketStructure(in: text)
        guard !scan.lockedBlocks.isEmpty else { return text }
        let ns = text as NSString
        var output = ""
        output.reserveCapacity(text.count)
        var cursor = 0
        for block in scan.lockedBlocks {
            let openLoc = block.openUTF16Range.location
            if openLoc > cursor {
                output.append(ns.substring(with: NSRange(location: cursor, length: openLoc - cursor)))
            }
            output.append(" ")
            if block.innerUTF16Range.length > 0 {
                output.append(ns.substring(with: block.innerUTF16Range))
            }
            output.append(" ")
            cursor = block.closeUTF16Range.location + block.closeUTF16Range.length
        }
        if cursor < ns.length {
            output.append(ns.substring(from: cursor))
        }
        return output
    }

    private static let durationClockRegex = try? NSRegularExpression(
        pattern: #"^(\d{1,2}):(\d{2})$"#
    )
    private static let durationSecondsRegex = try? NSRegularExpression(
        pattern: #"^(\d+)\s*s(?:ec(?:s)?)?$"#,
        options: [.caseInsensitive]
    )
    private static let durationMinutesRegex = try? NSRegularExpression(
        pattern: #"^(\d+)\s*m(?:in(?:s)?)?(?:\s*(\d+)\s*s(?:ec(?:s)?)?)?$"#,
        options: [.caseInsensitive]
    )
    private static let markdownImageRegex = try? NSRegularExpression(pattern: #"!\[[^\]]*\]\([^\)]*\)"#)
    private static let markdownLinkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^\)]+\)"#)
    private static let inlineMarkdownRegexes: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            (#"\*\*([^\*]+)\*\*"#, "$1"),
            (#"__([^_]+)__"#, "$1"),
            (#"~~([^~]+)~~"#, "$1"),
            // Boundary-safe *italic* (avoids `2 * 3 * 4`)
            (#"(?<![\w\*])\*([^\s\*](?:[^\*]*[^\s\*])?)\*(?![\w\*])"#, "$1"),
            // Boundary-safe _italic_ (avoids `snake_case_var`)
            (#"(?<![\w_])_([^\s_](?:[^_]*[^\s_])?)_(?![\w_])"#, "$1")
        ]
        return specs.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, template)
        }
    }()

    /// Parses valid duration tags inside `[...]`:
    /// - `M:SS` (`0:30`, `1:30`, `0 <= SS < 60`)
    /// - `45s`, `45 sec`, `45 secs`
    /// - `2m`, `2 min`, `1m30s`, `1m 30sec`, `1 min 30 secs`
    static func parseDurationTag(_ inner: String) -> Int? {
        let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        // M:SS
        if let regex = durationClockRegex {
            let ns = trimmed as NSString
            if let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
               let mins = Int(ns.substring(with: match.range(at: 1))),
               let secs = Int(ns.substring(with: match.range(at: 2))),
               secs >= 0, secs < 60 {
                let total = mins * 60 + secs
                return total > 0 ? min(3600, total) : nil
            }
        }

        // Ns / Nsec / Nsecs
        if let regex = durationSecondsRegex {
            let ns = trimmed as NSString
            if let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
               let secs = Int(ns.substring(with: match.range(at: 1))),
               secs > 0 {
                return min(3600, secs)
            }
        }

        // Nm [Ms] / N min [M secs]
        if let regex = durationMinutesRegex {
            let ns = trimmed as NSString
            if let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
               let mins = Int(ns.substring(with: match.range(at: 1))) {
                var secs = 0
                let secRange = match.range(at: 2)
                if secRange.location != NSNotFound {
                    secs = Int(ns.substring(with: secRange)) ?? 0
                }
                let total = mins * 60 + secs
                return total > 0 ? min(3600, total) : nil
            }
        }

        return nil
    }

    /// Sanitizes display text for `spokenPromptScript`:
    /// strips any residual `[...]` cues and stray unmatched `[` or `]` characters so no card can ever
    /// open an annotation spanning into downstream cards, and normalizes `&` / word-internal `/`
    /// (e.g., `"Q&A"` -> `"Q and A"`, `"Pro/Con"` -> `"Pro Con"`).
    static func sanitizeForSpeech(_ text: String) -> String {
        let source = unwrapLockedBlockDelimiters(in: text)
        var result = ""
        result.reserveCapacity(source.count)
        let chars = Array(source)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "[" {
                if let closeIdx = chars[(i + 1)...].firstIndex(of: "]") {
                    i = closeIdx + 1
                    result.append(" ")
                    continue
                }
                // Stray unmatched `[` -> drop.
                result.append(" ")
                i += 1
                continue
            }
            if c == "]" {
                result.append(" ")
                i += 1
                continue
            }
            if c == "&" {
                result.append(" and ")
                i += 1
                continue
            }
            if c == "/" {
                let prevIsAlphaNum = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber)
                let nextIsAlphaNum = i + 1 < chars.count && (chars[i + 1].isLetter || chars[i + 1].isNumber)
                if prevIsAlphaNum && nextIsAlphaNum {
                    result.append(" ")
                    i += 1
                    continue
                }
            }
            result.append(c)
            i += 1
        }
        return collapseSpaces(result)
    }

    static func effectiveWordCount(for text: String) -> Double {
        let tokens = PromptScript.splitWords(text)
        var count: Double = 0
        for token in tokens {
            guard token.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            if token.count == 1, token.unicodeScalars.first?.isPromptCJK == true {
                count += 1.0 / 2.2
            } else {
                count += 1.0
            }
        }
        return count
    }

    // MARK: - Line Classification Helpers

    private static func splitLinesWithOffsets(_ normalized: String) -> [LineSpan] {
        let chars = Array(normalized)
        var spans: [LineSpan] = []
        var lineStart = 0
        var i = 0
        while i < chars.count {
            if chars[i] == "\n" {
                spans.append(LineSpan(text: String(chars[lineStart..<i]), startOffset: lineStart, endOffset: i))
                lineStart = i + 1
            }
            i += 1
        }
        spans.append(LineSpan(text: String(chars[lineStart..<chars.count]), startOffset: lineStart, endOffset: chars.count))
        return spans
    }

    private static func checkCodeFence(
        _ line: String,
        inFence: Bool,
        fenceChar: Character
    ) -> (inFence: Bool, fenceChar: Character)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            if !inFence { return (true, "`") }
            if fenceChar == "`" { return (false, "`") }
        } else if trimmed.hasPrefix("~~~") {
            if !inFence { return (true, "~") }
            if fenceChar == "~" { return (false, "~") }
        }
        return nil
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3 else { return false }
        let nonSpace = trimmed.filter { !$0.isWhitespace }
        guard nonSpace.count >= 3, let first = nonSpace.first,
              first == "-" || first == "*" || first == "_" else {
            return false
        }
        return nonSpace.allSatisfy { $0 == first }
    }

    private static func parseHeadingLine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        var hashes = 0
        for char in trimmed {
            if char == "#" {
                hashes += 1
            } else {
                break
            }
        }
        guard hashes >= 1 && hashes <= 6 else { return nil }
        let restStart = trimmed.index(trimmed.startIndex, offsetBy: hashes)
        guard restStart < trimmed.endIndex, trimmed[restStart].isWhitespace else { return nil }
        let content = trimmed[restStart...].trimmingCharacters(in: .whitespaces)
        return content.isEmpty ? nil : content
    }

    private static func parseBulletLine(_ line: String) -> (content: String, isOrdered: Bool)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        // Unordered bullets: `- `, `* `, `+ `, `• `
        if let first = trimmed.first,
           first == "-" || first == "*" || first == "+" || first == "•" {
            let afterFirst = trimmed.index(after: trimmed.startIndex)
            if afterFirst < trimmed.endIndex, trimmed[afterFirst].isWhitespace {
                var content = String(trimmed[afterFirst...]).trimmingCharacters(in: .whitespaces)
                // Strip checkbox prefix `- [ ] ` / `- [x] ` / `- [X] `
                if content.hasPrefix("[ ] ") || content.hasPrefix("[x] ") || content.hasPrefix("[X] ") {
                    content = String(content.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                } else if content == "[ ]" || content == "[x]" || content == "[X]" {
                    content = ""
                }
                return (content, false)
            }
        }

        // Ordered lists: `1. `, `2) `
        var digitEnd = trimmed.startIndex
        while digitEnd < trimmed.endIndex && trimmed[digitEnd].isNumber {
            digitEnd = trimmed.index(after: digitEnd)
        }
        if digitEnd > trimmed.startIndex, digitEnd < trimmed.endIndex {
            let delim = trimmed[digitEnd]
            if delim == "." || delim == ")" {
                let afterDelim = trimmed.index(after: digitEnd)
                if afterDelim < trimmed.endIndex, trimmed[afterDelim].isWhitespace {
                    let content = String(trimmed[afterDelim...]).trimmingCharacters(in: .whitespaces)
                    return (content, true)
                }
            }
        }

        return nil
    }

    private static func leadingIndentWidth(_ line: String) -> Int {
        var width = 0
        for char in line {
            if char == " " {
                width += 1
            } else if char == "\t" {
                width += 4
            } else {
                break
            }
        }
        return width
    }

    private static func stripBlockquotePrefix(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(">") else { return line }
        var rest = trimmed.dropFirst()
        if rest.first == " " { rest = rest.dropFirst() }
        return String(rest)
    }

    private static func replaceInlineCodeSpans(in text: String, transform: (String) -> String) -> String {
        let chars = Array(text)
        var out = ""
        var i = 0
        while i < chars.count {
            if chars[i] == "`" {
                if let closeIdx = chars[(i + 1)...].firstIndex(of: "`") {
                    let body = String(chars[(i + 1)..<closeIdx])
                    out.append(transform(body))
                    i = closeIdx + 1
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func stripMarkdownImagesAndLinks(_ text: String) -> String {
        var working = text
        // Images: ![alt](url) -> ""
        if let imgRegex = markdownImageRegex {
            let ns = working as NSString
            working = imgRegex.stringByReplacingMatches(
                in: working,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: ""
            )
        }
        // Links: [label](url) -> label
        if let linkRegex = markdownLinkRegex {
            let ns = working as NSString
            working = linkRegex.stringByReplacingMatches(
                in: working,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "$1"
            )
        }
        return working
    }

    private static func stripInlineMarkdown(_ text: String) -> String {
        var working = text
        for (regex, template) in inlineMarkdownRegexes {
            let ns = working as NSString
            working = regex.stringByReplacingMatches(
                in: working,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: template
            )
        }
        return working
    }

    private static func collapseSpaces(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\n", with: " ")
            .split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func joinNonEmpty(_ lhs: String, _ rhs: String) -> String {
        if lhs.isEmpty { return rhs }
        if rhs.isEmpty { return lhs }
        return "\(lhs) \(rhs)"
    }
}
