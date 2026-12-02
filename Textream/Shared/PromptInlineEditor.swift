//
//  PromptInlineEditor.swift
//  Dante for Creators
//
//  Pure Foundation-only shared core for mid-take inline script editing.
//  Uses Swift Character (grapheme cluster) offsets end-to-end, maps each
//  PromptWord to its exact raw character sub-range, and preserves the
//  reading cursor in collapsed PromptScript coordinate space.
//

import Foundation

nonisolated enum InlineEditScope: Equatable, Sendable {
    case sentence
    case talkingPointCard(index: Int)
}

nonisolated enum PromptInlineEditError: Error, Equatable, Sendable {
    case emptyScriptNotAllowed
    case invalidSegmentRange
}

nonisolated struct PromptInlineEditContext: Equatable, Sendable {
    /// Exact Swift Character offsets in `\n`-normalized `rawText`.
    let rawSegmentStartOffset: Int
    let rawSegmentEndOffset: Int
    let segmentText: String
    let leadingContextPreview: String
    let trailingContextPreview: String
    let segmentStartPromptOffset: Int
    let originalPromptOffset: Int
    let scope: InlineEditScope
}

nonisolated struct PromptInlineEditResult: Equatable, Sendable {
    let updatedRawText: String
    let updatedPromptScript: PromptScript
    let preservedPromptOffset: Int
}

nonisolated enum PromptInlineEditor {
    /// Normalizes `\r\n` and `\r` line endings to `\n`.
    static func normalizeLineEndings(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Scans `\n`-normalized raw text into token spans matching `PromptScript.splitWords(_:)` 1:1.
    static func rawTokenSpans(in normalizedRaw: String) -> [(range: Range<Int>, text: String)] {
        let chars = Array(normalizedRaw)
        var result: [(range: Range<Int>, text: String)] = []
        var index = 0

        while index < chars.count {
            while index < chars.count && chars[index].isWhitespace {
                index += 1
            }
            guard index < chars.count else { break }

            let tokenStart = index
            while index < chars.count && !chars[index].isWhitespace {
                index += 1
            }
            let tokenEnd = index
            let tokenText = String(chars[tokenStart..<tokenEnd])

            guard tokenText.unicodeScalars.contains(where: \.isPromptCJK) else {
                result.append((range: tokenStart..<tokenEnd, text: tokenText))
                continue
            }

            var bufferStart = tokenStart
            var buffer = ""
            for pos in tokenStart..<tokenEnd {
                let character = chars[pos]
                if character.unicodeScalars.first?.isPromptCJK == true {
                    if !buffer.isEmpty {
                        result.append((range: bufferStart..<pos, text: buffer))
                        buffer = ""
                    }
                    result.append((range: pos..<(pos + 1), text: String(character)))
                    bufferStart = pos + 1
                } else {
                    if buffer.isEmpty {
                        bufferStart = pos
                    }
                    buffer.append(character)
                }
            }
            if !buffer.isEmpty {
                result.append((range: bufferStart..<tokenEnd, text: buffer))
            }
        }

        return result
    }

    /// Maps each `PromptWord` in `prompt.words` to its exact tight Character sub-range inside
    /// `normalizedRaw`, accounting for `PromptMarkupParser` emphasis (`**bold**`) and ATX heading
    /// (`# Title`) syntax without absorbing trailing closing delimiters.
    static func rawWordRanges(in normalizedRaw: String, prompt: PromptScript) -> [Range<Int>] {
        let parsed = PromptMarkupParser.parse(normalizedRaw)
        let spans = rawTokenSpans(in: parsed.plainText)
        let rawCount = normalizedRaw.count
        guard !prompt.words.isEmpty, !spans.isEmpty else { return [] }

        var rawTokenCollapsedStart: [Int] = []
        rawTokenCollapsedStart.reserveCapacity(spans.count)
        var collapsedCursor = 0
        for span in spans {
            rawTokenCollapsedStart.append(collapsedCursor)
            collapsedCursor += span.text.count + 1
        }

        var wordRanges: [Range<Int>] = []
        wordRanges.reserveCapacity(prompt.words.count)
        var currentRawIdx = 0

        for (idx, word) in prompt.words.enumerated() {
            if idx > 0, word.characterRange.lowerBound > prompt.words[idx - 1].characterRange.upperBound {
                currentRawIdx += 1
            }
            let clampedRawIdx = min(currentRawIdx, spans.count - 1)
            let plainSpan = spans[clampedRawIdx].range
            let subOffset = max(0, word.characterRange.lowerBound - rawTokenCollapsedStart[clampedRawIdx])
            let plainStart = min(plainSpan.upperBound, plainSpan.lowerBound + subOffset)
            let plainEnd = min(plainSpan.upperBound, plainStart + word.text.count)
            let rawStart = parsed.rawOffset(forPlainOffset: plainStart)
            let rawEnd: Int
            if plainEnd > plainStart {
                rawEnd = min(rawCount, parsed.rawOffset(forPlainOffset: plainEnd - 1) + 1)
            } else {
                rawEnd = rawStart
            }
            wordRanges.append(rawStart..<max(rawStart, rawEnd))
        }

        return wordRanges
    }

    /// Expands `[rawStart, rawEnd)` to include opening/closing `**` delimiters for any balanced
    /// bold emphasis pair whose entire content lies within `[rawStart, rawEnd)`. Cross-sentence
    /// emphasis spans remain outside the slice so editing one sentence never strands unmatched `**`.
    private static func expandBalancedEmphasisDelimiters(
        rawStart: Int,
        rawEnd: Int,
        in normalizedRaw: String,
        rawCharCount: Int
    ) -> (start: Int, end: Int) {
        guard normalizedRaw.contains("**") else { return (rawStart, rawEnd) }
        var expandedStart = rawStart
        var expandedEnd = rawEnd
        for match in PromptMarkupParser.boldDelimiterCharRanges(in: normalizedRaw) {
            let contentStart = match.openStart + 2
            let contentEnd = match.closeStart
            guard contentStart >= rawStart && contentEnd <= rawEnd else { continue }
            if contentStart == rawStart {
                expandedStart = min(expandedStart, match.openStart)
            }
            if contentEnd == rawEnd {
                expandedEnd = max(expandedEnd, min(rawCharCount, match.closeStart + 2))
            }
        }
        return (expandedStart, expandedEnd)
    }

    /// Splices `replacement` into `\n`-normalized `text` at a Swift Character range.
    static func spliceSegment(
        _ replacement: String,
        into text: String,
        characterRange: Range<Int>
    ) -> String? {
        let normalized = normalizeLineEndings(text)
        let chars = Array(normalized)
        guard characterRange.lowerBound >= 0,
              characterRange.upperBound >= characterRange.lowerBound,
              characterRange.upperBound <= chars.count else {
            return nil
        }
        let normalizedReplacement = normalizeLineEndings(replacement)
        var updated = String(chars[0..<characterRange.lowerBound])
        updated.append(normalizedReplacement)
        updated.append(String(chars[characterRange.upperBound..<chars.count]))
        return updated
    }

    /// Extracts the editable segment around `promptOffset` (or the specified Talking Point card).
    static func extractContext(
        from rawText: String,
        at promptOffset: Int,
        scope: InlineEditScope = .sentence,
        talkingPointsDeck: TalkingPointsDeck? = nil
    ) -> PromptInlineEditContext? {
        let normalizedRaw = normalizeLineEndings(rawText)
        let rawChars = Array(normalizedRaw)
        guard !rawChars.isEmpty else { return nil }

        switch scope {
        case .talkingPointCard(let index):
            guard let deck = talkingPointsDeck,
                  deck.cards.indices.contains(index) else {
                return nil
            }
            let card = deck.cards[index]
            let start = max(0, min(card.rawSourceStartOffset, rawChars.count))
            let end = max(start, min(card.rawSourceEndOffset, rawChars.count))
            let segment = String(rawChars[start..<end])
            return PromptInlineEditContext(
                rawSegmentStartOffset: start,
                rawSegmentEndOffset: end,
                segmentText: segment,
                leadingContextPreview: makeLeadingPreview(rawChars: rawChars, before: start),
                trailingContextPreview: makeTrailingPreview(rawChars: rawChars, after: end),
                segmentStartPromptOffset: card.promptCharacterRange.lowerBound,
                originalPromptOffset: max(0, min(promptOffset, deck.spokenPromptScript.characterCount)),
                scope: .talkingPointCard(index: index)
            )

        case .sentence:
            let prompt = PromptScript(normalizedRaw)
            guard !prompt.words.isEmpty else { return nil }
            let wordRawRanges = rawWordRanges(in: normalizedRaw, prompt: prompt)
            guard wordRawRanges.count == prompt.words.count else { return nil }

            let clampedOffset = max(0, min(promptOffset, prompt.characterCount))

            // Cue-only / punctuation-only scripts have no sentenceStartOffsets: target all words.
            if prompt.sentenceStartOffsets.isEmpty {
                let tightStart = wordRawRanges.first?.lowerBound ?? 0
                let tightEnd = wordRawRanges.last?.upperBound ?? rawChars.count
                let expanded = expandBalancedEmphasisDelimiters(
                    rawStart: tightStart,
                    rawEnd: tightEnd,
                    in: normalizedRaw,
                    rawCharCount: rawChars.count
                )
                return PromptInlineEditContext(
                    rawSegmentStartOffset: expanded.start,
                    rawSegmentEndOffset: expanded.end,
                    segmentText: String(rawChars[expanded.start..<expanded.end]),
                    leadingContextPreview: makeLeadingPreview(rawChars: rawChars, before: expanded.start),
                    trailingContextPreview: makeTrailingPreview(rawChars: rawChars, after: expanded.end),
                    segmentStartPromptOffset: 0,
                    originalPromptOffset: clampedOffset,
                    scope: .sentence
                )
            }

            let targetOffset = clampedOffset == prompt.characterCount
                ? (prompt.sentenceStartOffsets.last ?? 0)
                : clampedOffset
            let sentenceStart = prompt.sentenceStartOffset(containing: targetOffset)
            let sentenceEnd = prompt.nextSentenceStartOffset(after: sentenceStart)

            var firstWordIdx: Int?
            var lastWordIdx: Int?
            for (idx, word) in prompt.words.enumerated() {
                if word.characterRange.lowerBound >= sentenceStart && word.characterRange.lowerBound < sentenceEnd {
                    if firstWordIdx == nil { firstWordIdx = idx }
                    lastWordIdx = idx
                }
            }

            guard let startIdx = firstWordIdx, var endIdx = lastWordIdx else {
                let tightStart = wordRawRanges.first?.lowerBound ?? 0
                let tightEnd = wordRawRanges.last?.upperBound ?? rawChars.count
                let expanded = expandBalancedEmphasisDelimiters(
                    rawStart: tightStart,
                    rawEnd: tightEnd,
                    in: normalizedRaw,
                    rawCharCount: rawChars.count
                )
                return PromptInlineEditContext(
                    rawSegmentStartOffset: expanded.start,
                    rawSegmentEndOffset: expanded.end,
                    segmentText: String(rawChars[expanded.start..<expanded.end]),
                    leadingContextPreview: makeLeadingPreview(rawChars: rawChars, before: expanded.start),
                    trailingContextPreview: makeTrailingPreview(rawChars: rawChars, after: expanded.end),
                    segmentStartPromptOffset: 0,
                    originalPromptOffset: clampedOffset,
                    scope: .sentence
                )
            }

            // Exclude trailing annotations separated from the sentence's last readable word by a blank line (`\n\n`).
            if let lastReadableIdx = (startIdx...endIdx).reversed().first(where: { !prompt.words[$0].isAnnotation }),
               lastReadableIdx < endIdx {
                var trimmedEndIdx = lastReadableIdx
                for candidateIdx in (lastReadableIdx + 1)...endIdx {
                    let prevEnd = wordRawRanges[trimmedEndIdx].upperBound
                    let nextStart = wordRawRanges[candidateIdx].lowerBound
                    if nextStart > prevEnd {
                        let gap = String(rawChars[prevEnd..<nextStart])
                        if containsBlankLine(gap) {
                            break
                        }
                    }
                    trimmedEndIdx = candidateIdx
                }
                endIdx = trimmedEndIdx
            }

            let tightStart = wordRawRanges[startIdx].lowerBound
            let tightEnd = wordRawRanges[endIdx].upperBound
            let expanded = expandBalancedEmphasisDelimiters(
                rawStart: tightStart,
                rawEnd: tightEnd,
                in: normalizedRaw,
                rawCharCount: rawChars.count
            )
            let rawStart = expanded.start
            let rawEnd = expanded.end
            let segment = String(rawChars[rawStart..<rawEnd])

            return PromptInlineEditContext(
                rawSegmentStartOffset: rawStart,
                rawSegmentEndOffset: rawEnd,
                segmentText: segment,
                leadingContextPreview: makeLeadingPreview(rawChars: rawChars, before: rawStart),
                trailingContextPreview: makeTrailingPreview(rawChars: rawChars, after: rawEnd),
                segmentStartPromptOffset: sentenceStart,
                originalPromptOffset: clampedOffset,
                scope: .sentence
            )
        }
    }

    /// Applies `editedSegment` into `rawText`, rebuilding `PromptScript` and computing the exact
    /// preserved offset in collapsed `PromptScript` Character space.
    static func apply(
        editedSegment: String,
        to rawText: String,
        context: PromptInlineEditContext
    ) throws -> PromptInlineEditResult {
        let normalizedRaw = normalizeLineEndings(rawText)
        let segmentToSplice: String
        if isRangeInsideLockedBlock(
            context.rawSegmentStartOffset..<context.rawSegmentEndOffset,
            in: normalizedRaw
        ) {
            segmentToSplice = StudioSnippet.escapeForLockedBlock(editedSegment)
        } else {
            segmentToSplice = editedSegment
        }

        guard let updatedRaw = spliceSegment(
            segmentToSplice,
            into: normalizedRaw,
            characterRange: context.rawSegmentStartOffset..<context.rawSegmentEndOffset
        ) else {
            throw PromptInlineEditError.invalidSegmentRange
        }

        if updatedRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PromptInlineEditError.emptyScriptNotAllowed
        }

        let oldPrompt = PromptScript(normalizedRaw)
        let updatedPrompt = PromptScript(updatedRaw)
        if updatedPrompt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PromptInlineEditError.emptyScriptNotAllowed
        }

        let globalCommonPrefix = zip(oldPrompt.text, updatedPrompt.text)
            .prefix(while: { $0 == $1 })
            .count

        let preservedOffset: Int
        if context.originalPromptOffset <= globalCommonPrefix {
            let clamped = max(0, min(context.originalPromptOffset, updatedPrompt.characterCount))
            if updatedPrompt.annotationRanges.contains(where: { $0.contains(clamped) }) {
                preservedOffset = SpeechTextAlignment.advancePastAnnotations(
                    in: updatedPrompt.text,
                    ranges: updatedPrompt.annotationRanges,
                    from: clamped
                )
            } else {
                preservedOffset = clamped
            }
        } else {
            // Edit occurred behind the reading cursor: snap back to the start of the first modified word.
            let clampedPrefix = max(0, min(globalCommonPrefix, updatedPrompt.characterCount))
            let snappedWordStart: Int
            if let containingWord = updatedPrompt.words.first(where: {
                clampedPrefix >= $0.characterRange.lowerBound && clampedPrefix <= $0.characterRange.upperBound
            }) {
                snappedWordStart = containingWord.characterRange.lowerBound
            } else if let nextWord = updatedPrompt.words.first(where: { $0.characterRange.lowerBound >= clampedPrefix }) {
                snappedWordStart = nextWord.characterRange.lowerBound
            } else {
                snappedWordStart = updatedPrompt.characterCount
            }

            preservedOffset = SpeechTextAlignment.advancePastAnnotations(
                in: updatedPrompt.text,
                ranges: updatedPrompt.annotationRanges,
                from: snappedWordStart
            )
        }

        return PromptInlineEditResult(
            updatedRawText: updatedRaw,
            updatedPromptScript: updatedPrompt,
            preservedPromptOffset: max(0, min(preservedOffset, updatedPrompt.characterCount))
        )
    }

    // MARK: - macOS Display-Word <-> PromptScript Offset Bridge

    /// Converts a character offset in macOS display-word joined space (`displayWords.joined(separator: " ")`)
    /// into a `PromptScript` Character offset. Call ONLY for Classic / Voice-Activated display offsets
    /// (in Word Tracking mode, `recognizedCharCount` is already in `PromptScript` space).
    static func promptOffset(
        fromDisplayOffset displayOffset: Int,
        inDisplayWords displayWords: [String],
        prompt: PromptScript
    ) -> Int {
        guard !prompt.words.isEmpty else { return 0 }
        let clampedDisplay = max(0, displayOffset)
        guard !displayWords.isEmpty else {
            return min(clampedDisplay, prompt.characterCount)
        }

        let totalDisplayChars = displayWords.reduce(0) { $0 + $1.count } + max(0, displayWords.count - 1)
        guard clampedDisplay < totalDisplayChars else { return prompt.characterCount }

        if displayWords.count != prompt.words.count {
            guard totalDisplayChars > 0 else { return 0 }
            let ratio = Double(clampedDisplay) / Double(totalDisplayChars)
            return max(0, min(prompt.characterCount, Int((ratio * Double(prompt.characterCount)).rounded())))
        }

        var cursor = 0
        for (idx, word) in displayWords.enumerated() {
            let wordEnd = cursor + word.count
            if clampedDisplay <= wordEnd {
                let intra = max(0, clampedDisplay - cursor)
                let promptWord = prompt.words[idx]
                let mapped = promptWord.characterRange.lowerBound + min(intra, promptWord.text.count)
                return max(0, min(mapped, prompt.characterCount))
            }
            // Space between words maps to the start of the next word.
            if clampedDisplay == wordEnd + 1, idx + 1 < prompt.words.count {
                return prompt.words[idx + 1].characterRange.lowerBound
            }
            cursor = wordEnd + 1
        }
        return prompt.characterCount
    }

    /// Converts a `PromptScript` Character offset into fractional word progress for macOS display words.
    static func displayWordProgress(
        forPromptOffset promptOffset: Int,
        inDisplayWords displayWords: [String],
        prompt: PromptScript
    ) -> Double {
        guard !displayWords.isEmpty else { return 0 }
        let clamped = max(0, min(promptOffset, prompt.characterCount))
        guard clamped > 0 else { return 0 }
        guard clamped < prompt.characterCount else { return Double(displayWords.count) }

        if displayWords.count == prompt.words.count {
            return max(0, min(Double(displayWords.count), prompt.wordProgress(forCharacterOffset: clamped)))
        }
        guard prompt.characterCount > 0 else { return 0 }
        let ratio = Double(clamped) / Double(prompt.characterCount)
        return max(0, min(Double(displayWords.count), ratio * Double(displayWords.count)))
    }

    // MARK: - Helpers

    private static func isRangeInsideLockedBlock(
        _ charRange: Range<Int>,
        in normalizedRaw: String
    ) -> Bool {
        guard StageCueParser.containsLockedPrefix(in: normalizedRaw) else { return false }
        guard charRange.lowerBound >= 0,
              charRange.upperBound >= charRange.lowerBound,
              let startIdx = normalizedRaw.index(
                normalizedRaw.startIndex,
                offsetBy: charRange.lowerBound,
                limitedBy: normalizedRaw.endIndex
              ),
              let endIdx = normalizedRaw.index(
                normalizedRaw.startIndex,
                offsetBy: charRange.upperBound,
                limitedBy: normalizedRaw.endIndex
              ) else {
            return false
        }
        let utf16Range = NSRange(startIdx..<endIdx, in: normalizedRaw)
        let utf16End = utf16Range.location + utf16Range.length
        for block in StageCueParser.scanBracketStructure(in: normalizedRaw).lockedBlocks {
            let innerStart = block.innerUTF16Range.location
            let innerEnd = innerStart + block.innerUTF16Range.length
            if utf16Range.location >= innerStart && utf16End <= innerEnd {
                return true
            }
        }
        return false
    }

    private static func containsBlankLine(_ gap: String) -> Bool {
        var newlineCount = 0
        for char in gap {
            if char == "\n" {
                newlineCount += 1
                if newlineCount >= 2 { return true }
            } else if !char.isWhitespace {
                newlineCount = 0
            }
        }
        return false
    }

    private static func makeLeadingPreview(rawChars: [Character], before start: Int) -> String {
        guard start > 0 else { return "" }
        let sliceStart = max(0, start - 80)
        let raw = String(rawChars[sliceStart..<start])
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        if raw.count <= 60 { return raw }
        return "…" + String(raw.suffix(58)).trimmingCharacters(in: .whitespaces)
    }

    private static func makeTrailingPreview(rawChars: [Character], after end: Int) -> String {
        guard end < rawChars.count else { return "" }
        let sliceEnd = min(rawChars.count, end + 80)
        let raw = String(rawChars[end..<sliceEnd])
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        if raw.count <= 60 { return raw }
        return String(raw.prefix(58)).trimmingCharacters(in: .whitespaces) + "…"
    }
}
