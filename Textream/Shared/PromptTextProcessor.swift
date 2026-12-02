import Foundation

extension Unicode.Scalar {
    nonisolated var isPromptCJK: Bool {
        let value = value
        return (value >= 0x4E00 && value <= 0x9FFF)
            || (value >= 0x3400 && value <= 0x4DBF)
            || (value >= 0x20000 && value <= 0x2A6DF)
            || (value >= 0xF900 && value <= 0xFAFF)
            || (value >= 0x3040 && value <= 0x309F)
            || (value >= 0x30A0 && value <= 0x30FF)
    }
}

nonisolated func splitPromptTextIntoWords(_ text: String) -> [String] {
    PromptMarkupParser.splitWordsWithRanges(text).map(\.word)
}

// MARK: - Vocal Emphasis & Inline Chapter Heading Parser

nonisolated struct PromptChapterHeading: Equatable, Hashable, Sendable {
    let title: String
    let characterRange: Range<Int>

    nonisolated init(title: String, characterRange: Range<Int>) {
        self.title = title
        self.characterRange = characterRange
    }
}

nonisolated struct PromptLockedBlock: Equatable, Hashable, Sendable {
    static let defaultLabel = "Sponsor Read"

    let label: String
    let characterRange: Range<Int>
    let rawUTF16Range: NSRange

    nonisolated init(
        label: String = PromptLockedBlock.defaultLabel,
        characterRange: Range<Int>,
        rawUTF16Range: NSRange = NSRange(location: 0, length: 0)
    ) {
        self.label = label
        self.characterRange = characterRange
        self.rawUTF16Range = rawUTF16Range
    }
}

nonisolated enum PromptEditorHighlightKind: Equatable, Hashable, Sendable {
    case emphasisDelimiter
    case emphasisContent
    case headingPrefix
    case headingContent
    case lockedDelimiter
    case lockedContent
}

nonisolated struct PromptEditorHighlightToken: Equatable, Hashable, Sendable {
    let kind: PromptEditorHighlightKind
    let nsRange: NSRange

    nonisolated init(kind: PromptEditorHighlightKind, nsRange: NSRange) {
        self.kind = kind
        self.nsRange = nsRange
    }
}

nonisolated struct ParsedPromptMarkup: Equatable, Sendable {
    let rawText: String
    let plainText: String
    let emphasisRanges: [Range<Int>]
    let chapterHeadings: [PromptChapterHeading]
    let lockedBlocks: [PromptLockedBlock]
    /// Plain-text Character offsets of literal `[` / `]` characters unescaped from `\[` / `\]`
    /// inside `[LOCKED: ...]` blocks so Smart Follow never treats them as stage-cue delimiters.
    let escapedBracketPlainOffsets: Set<Int>
    /// Maps each plain `Character` index `0...plainText.count` to its corresponding raw
    /// `Character` index in `rawText` (empty when `rawText == plainText` on the fast path).
    let plainToRawCharOffsets: [Int]
    /// Precomputed `Character` -> UTF-16 code unit offsets for `rawText` (`count == rawText.count + 1`).
    let rawCharToUTF16: [Int]

    nonisolated init(
        rawText: String,
        plainText: String,
        emphasisRanges: [Range<Int>],
        chapterHeadings: [PromptChapterHeading],
        plainToRawCharOffsets: [Int],
        rawCharToUTF16: [Int]? = nil,
        lockedBlocks: [PromptLockedBlock] = [],
        escapedBracketPlainOffsets: Set<Int> = []
    ) {
        self.rawText = rawText
        self.plainText = plainText
        self.emphasisRanges = emphasisRanges
        self.chapterHeadings = chapterHeadings
        self.lockedBlocks = lockedBlocks
        self.escapedBracketPlainOffsets = escapedBracketPlainOffsets
        self.plainToRawCharOffsets = plainToRawCharOffsets
        if let rawCharToUTF16 {
            self.rawCharToUTF16 = rawCharToUTF16
        } else if rawText.isEmpty {
            self.rawCharToUTF16 = [0]
        } else {
            var table: [Int] = []
            table.reserveCapacity(rawText.count + 1)
            var pos = 0
            for ch in rawText {
                table.append(pos)
                pos += ch.utf16.count
            }
            table.append(pos)
            self.rawCharToUTF16 = table
        }
    }

    /// Maps a `Character` offset in `plainText` back to the corresponding `Character` offset in `rawText`.
    nonisolated func rawOffset(forPlainOffset plainOffset: Int) -> Int {
        if plainToRawCharOffsets.isEmpty {
            return max(0, min(plainOffset, max(0, rawCharToUTF16.count - 1)))
        }
        let clamped = max(0, min(plainOffset, plainToRawCharOffsets.count - 1))
        return plainToRawCharOffsets[clamped]
    }

    /// Maps a `Character` offset in `rawText` forward to the corresponding `Character` offset in `plainText`.
    nonisolated func plainOffset(forRawOffset rawOffset: Int) -> Int {
        let rawCount = max(0, rawCharToUTF16.count - 1)
        if plainToRawCharOffsets.isEmpty {
            return max(0, min(rawOffset, rawCount))
        }
        let clamped = max(0, min(rawOffset, rawCount))
        // Binary search for the largest plain index whose mapped raw offset <= clamped
        var lo = 0
        var hi = plainToRawCharOffsets.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if plainToRawCharOffsets[mid] <= clamped {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    /// Maps a `Character` offset in `plainText` to a UTF-16 code unit offset in `rawText` in O(1)
    /// (suitable for JavaScript `String.prototype.slice` in `DirectorServer`).
    nonisolated func utf16RawOffset(forPlainCharOffset plainOffset: Int) -> Int {
        guard !rawCharToUTF16.isEmpty else { return 0 }
        let rawCharIdx = rawOffset(forPlainOffset: plainOffset)
        let clamped = max(0, min(rawCharIdx, rawCharToUTF16.count - 1))
        return rawCharToUTF16[clamped]
    }

    /// Maps a UTF-16 code unit offset in `rawText` to a `Character` offset in `plainText` in O(log N).
    nonisolated func plainCharOffset(forUTF16RawOffset utf16Offset: Int) -> Int {
        guard let maxUTF16 = rawCharToUTF16.last, maxUTF16 > 0 else { return 0 }
        let clampedUTF16 = max(0, min(utf16Offset, maxUTF16))
        var lo = 0
        var hi = rawCharToUTF16.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if rawCharToUTF16[mid] <= clampedUTF16 {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return plainOffset(forRawOffset: lo)
    }
}

enum PromptMarkupParser {
    /// Splits prompt text into display/tracking words while preserving each token's exact
    /// `Character`-index range in `text` (including individual CJK character splits).
    nonisolated static func splitWordsWithRanges(_ text: String) -> [(word: String, sourceRange: Range<Int>)] {
        let chars = Array(text)
        var result: [(word: String, sourceRange: Range<Int>)] = []
        var i = 0
        while i < chars.count {
            while i < chars.count && (chars[i] == "\n" || chars[i].isWhitespace) {
                i += 1
            }
            guard i < chars.count else { break }
            let tokenStart = i
            while i < chars.count && chars[i] != "\n" && !chars[i].isWhitespace {
                i += 1
            }
            let tokenEnd = i

            var hasCJK = false
            for k in tokenStart..<tokenEnd {
                if chars[k].unicodeScalars.contains(where: \.isPromptCJK) {
                    hasCJK = true
                    break
                }
            }

            if !hasCJK {
                result.append((String(chars[tokenStart..<tokenEnd]), tokenStart..<tokenEnd))
                continue
            }

            var bufferStart: Int? = nil
            for k in tokenStart..<tokenEnd {
                if chars[k].unicodeScalars.first?.isPromptCJK == true {
                    if let bStart = bufferStart {
                        result.append((String(chars[bStart..<k]), bStart..<k))
                        bufferStart = nil
                    }
                    result.append((String(chars[k]), k..<(k + 1)))
                } else if bufferStart == nil {
                    bufferStart = k
                }
            }
            if let bStart = bufferStart {
                result.append((String(chars[bStart..<tokenEnd]), bStart..<tokenEnd))
            }
        }
        return result
    }

    private nonisolated struct RawLineSpan {
        let contentStart: Int
        let contentEnd: Int
        let newlineIndex: Int? // index of `\n` or `\r\n` Character if present
    }

    private nonisolated struct ATXHeadingMatch {
        let prefixRange: Range<Int>  // leading spaces + `#+` + separating whitespace
        let titleRange: Range<Int>   // clean title range inside rawChars
        let trailingRange: Range<Int> // optional closing `#+` + trailing spaces
        let title: String
    }

    private nonisolated struct UnwrappedLockedResult {
        let chars: [Character]
        let unwrappedToRaw: [Int] // empty when no locked blocks existed (fast path)
        let lockedSpans: [(unwrappedRange: Range<Int>, rawUTF16Range: NSRange)]
        let rawLockedBlocks: [RawLockedBlockSpan]
        let escapedUnwrappedOffsets: Set<Int>
    }

    private nonisolated static func utf16ToCharIndex(_ utf16Offset: Int, charToUTF16: [Int]) -> Int {
        guard !charToUTF16.isEmpty else { return 0 }
        let clamped = max(0, min(utf16Offset, charToUTF16[charToUTF16.count - 1]))
        var lo = 0
        var hi = charToUTF16.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if charToUTF16[mid] < clamped {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    /// Stage A: strictly O(N) unwrapping of balanced `[LOCKED: ...]` delimiters into `unwrappedChars`
    /// while recording exact `unwrappedToRaw` character offsets, boundary-safe spacing, and
    /// unescaping `\[`/`\]` literal brackets so Smart Follow never misclassifies them as stage cues.
    private nonisolated static func unwrapLockedBlocks(
        rawText: String,
        rawChars: [Character],
        rawCharToUTF16: [Int]
    ) -> UnwrappedLockedResult {
        guard StageCueParser.containsLockedPrefix(in: rawText) else {
            return UnwrappedLockedResult(
                chars: rawChars,
                unwrappedToRaw: [],
                lockedSpans: [],
                rawLockedBlocks: [],
                escapedUnwrappedOffsets: []
            )
        }
        let scan = StageCueParser.scanBracketStructure(in: rawText)
        guard !scan.lockedBlocks.isEmpty else {
            return UnwrappedLockedResult(
                chars: rawChars,
                unwrappedToRaw: [],
                lockedSpans: [],
                rawLockedBlocks: [],
                escapedUnwrappedOffsets: []
            )
        }

        var unwrapped: [Character] = []
        unwrapped.reserveCapacity(rawChars.count)
        var mapToRaw: [Int] = []
        mapToRaw.reserveCapacity(rawChars.count + 1)
        var spans: [(unwrappedRange: Range<Int>, rawUTF16Range: NSRange)] = []
        spans.reserveCapacity(scan.lockedBlocks.count)
        var escapedOffsets: Set<Int> = []

        var rawCursor = 0
        for block in scan.lockedBlocks {
            let openStart = utf16ToCharIndex(block.openUTF16Range.location, charToUTF16: rawCharToUTF16)
            let innerStart = utf16ToCharIndex(block.innerUTF16Range.location, charToUTF16: rawCharToUTF16)
            let innerEnd = utf16ToCharIndex(
                block.innerUTF16Range.location + block.innerUTF16Range.length,
                charToUTF16: rawCharToUTF16
            )
            let closeEnd = utf16ToCharIndex(
                block.closeUTF16Range.location + block.closeUTF16Range.length,
                charToUTF16: rawCharToUTF16
            )
            guard openStart >= rawCursor, innerStart >= openStart, innerEnd >= innerStart, closeEnd >= innerEnd, closeEnd <= rawChars.count else {
                continue
            }

            while rawCursor < openStart {
                mapToRaw.append(rawCursor)
                unwrapped.append(rawChars[rawCursor])
                rawCursor += 1
            }

            // Prevent word concatenation when `[LOCKED:` directly abuts a preceding non-whitespace token.
            if let prevChar = unwrapped.last, !prevChar.isWhitespace,
               innerStart < innerEnd, !rawChars[innerStart].isWhitespace {
                mapToRaw.append(openStart)
                unwrapped.append(" ")
            }

            let unwrappedStart = unwrapped.count
            var k = innerStart
            while k < innerEnd {
                if rawChars[k] == "\\",
                   k + 1 < innerEnd,
                   (rawChars[k + 1] == "[" || rawChars[k + 1] == "]") {
                    escapedOffsets.insert(unwrapped.count)
                    mapToRaw.append(k + 1)
                    unwrapped.append(rawChars[k + 1])
                    k += 2
                    continue
                }
                mapToRaw.append(k)
                unwrapped.append(rawChars[k])
                k += 1
            }
            let unwrappedEnd = unwrapped.count
            spans.append((unwrappedRange: unwrappedStart..<unwrappedEnd, rawUTF16Range: block.fullUTF16Range))

            rawCursor = closeEnd

            // Prevent word concatenation when `]` directly abuts a following non-whitespace token.
            if innerStart < innerEnd, !rawChars[innerEnd - 1].isWhitespace,
               rawCursor < rawChars.count, !rawChars[rawCursor].isWhitespace {
                mapToRaw.append(min(innerEnd, rawChars.count))
                unwrapped.append(" ")
            }
        }

        while rawCursor < rawChars.count {
            mapToRaw.append(rawCursor)
            unwrapped.append(rawChars[rawCursor])
            rawCursor += 1
        }
        mapToRaw.append(rawChars.count)

        return UnwrappedLockedResult(
            chars: unwrapped,
            unwrappedToRaw: mapToRaw,
            lockedSpans: spans,
            rawLockedBlocks: scan.lockedBlocks,
            escapedUnwrappedOffsets: escapedOffsets
        )
    }

    private nonisolated static func projectUnwrappedRangeToPlain(
        _ range: Range<Int>,
        plainToUnwrapped: [Int],
        plainCount: Int
    ) -> Range<Int>? {
        guard range.lowerBound < range.upperBound, plainCount > 0 else { return nil }
        // First plain index p whose plainToUnwrapped[p] >= range.lowerBound
        var lo = 0
        var hi = plainCount
        while lo < hi {
            let mid = (lo + hi) / 2
            if plainToUnwrapped[mid] < range.lowerBound {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let plainStart = lo

        // First plain index p whose plainToUnwrapped[p] >= range.upperBound
        lo = plainStart
        hi = plainCount
        while lo < hi {
            let mid = (lo + hi) / 2
            if plainToUnwrapped[mid] < range.upperBound {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let plainEnd = lo
        guard plainEnd > plainStart else { return nil }
        return plainStart..<plainEnd
    }

    /// Parses balanced `**bold**` vocal emphasis, line-leading ATX `# Heading` chapter cues,
    /// and balanced `[LOCKED: ...]` verbatim-read blocks into clean display/tracking text with
    /// exact Character-index mapping back to `rawText`.
    nonisolated static func parse(_ rawText: String) -> ParsedPromptMarkup {
        let hasLockedPrefix = StageCueParser.containsLockedPrefix(in: rawText)
        if !rawText.contains("**") && !rawText.contains("#") && !hasLockedPrefix {
            return ParsedPromptMarkup(
                rawText: rawText,
                plainText: rawText,
                emphasisRanges: [],
                chapterHeadings: [],
                plainToRawCharOffsets: [],
                lockedBlocks: []
            )
        }

        let rawChars = Array(rawText)
        let rawCharToUTF16 = buildCharToUTF16Offsets(rawText, charCount: rawChars.count)
        let unwrappedResult = unwrapLockedBlocks(
            rawText: rawText,
            rawChars: rawChars,
            rawCharToUTF16: rawCharToUTF16
        )
        let workChars = unwrappedResult.chars
        let lineSpans = splitRawLines(workChars)

        var plainChars: [Character] = []
        plainChars.reserveCapacity(workChars.count)
        var plainToWork: [Int] = []
        plainToWork.reserveCapacity(workChars.count + 1)
        var emphasisRanges: [Range<Int>] = []
        var chapterHeadings: [PromptChapterHeading] = []

        var paragraphLines: [RawLineSpan] = []

        func flushParagraphLines() {
            guard !paragraphLines.isEmpty else { return }
            let rangeStart = paragraphLines.first!.contentStart
            let rangeEnd = paragraphLines.last!.contentEnd
            let lastNewline = paragraphLines.last!.newlineIndex
            paragraphLines.removeAll(keepingCapacity: true)

            appendParagraphSpan(
                rawChars: workChars,
                start: rangeStart,
                end: rangeEnd,
                plainChars: &plainChars,
                plainToRaw: &plainToWork,
                emphasisRanges: &emphasisRanges
            )
            if let nlIdx = lastNewline {
                plainToWork.append(nlIdx)
                plainChars.append(workChars[nlIdx])
            }
        }

        for lineSpan in lineSpans {
            let isBlank = (lineSpan.contentStart..<lineSpan.contentEnd).allSatisfy {
                workChars[$0].isWhitespace
            }

            if isBlank {
                flushParagraphLines()
                for k in lineSpan.contentStart..<lineSpan.contentEnd {
                    plainToWork.append(k)
                    plainChars.append(workChars[k])
                }
                if let nlIdx = lineSpan.newlineIndex {
                    plainToWork.append(nlIdx)
                    plainChars.append(workChars[nlIdx])
                }
                continue
            }

            if let heading = matchATXHeading(in: workChars, span: lineSpan) {
                flushParagraphLines()
                let headingPlainStart = plainChars.count
                for k in heading.titleRange {
                    plainToWork.append(k)
                    plainChars.append(workChars[k])
                }
                let headingPlainEnd = plainChars.count
                if headingPlainEnd > headingPlainStart {
                    chapterHeadings.append(
                        PromptChapterHeading(
                            title: heading.title,
                            characterRange: headingPlainStart..<headingPlainEnd
                        )
                    )
                }
                if let nlIdx = lineSpan.newlineIndex {
                    plainToWork.append(nlIdx)
                    plainChars.append(workChars[nlIdx])
                }
                continue
            }

            paragraphLines.append(lineSpan)
        }
        flushParagraphLines()

        // Sentinel entry for end-of-string offset
        plainToWork.append(workChars.count)

        let plainToRaw: [Int]
        if unwrappedResult.unwrappedToRaw.isEmpty {
            plainToRaw = plainToWork
        } else {
            let map = unwrappedResult.unwrappedToRaw
            let maxIdx = map.count - 1
            plainToRaw = plainToWork.map { map[max(0, min($0, maxIdx))] }
        }

        let plainLockedBlocks: [PromptLockedBlock] = unwrappedResult.lockedSpans.compactMap { span in
            guard let projected = projectUnwrappedRangeToPlain(
                span.unwrappedRange,
                plainToUnwrapped: plainToWork,
                plainCount: plainChars.count
            ) else { return nil }
            return PromptLockedBlock(
                label: PromptLockedBlock.defaultLabel,
                characterRange: projected,
                rawUTF16Range: span.rawUTF16Range
            )
        }

        var escapedPlainOffsets: Set<Int> = []
        if !unwrappedResult.escapedUnwrappedOffsets.isEmpty {
            escapedPlainOffsets.reserveCapacity(unwrappedResult.escapedUnwrappedOffsets.count)
            for plainIdx in 0..<plainChars.count {
                if unwrappedResult.escapedUnwrappedOffsets.contains(plainToWork[plainIdx]) {
                    escapedPlainOffsets.insert(plainIdx)
                }
            }
        }

        return ParsedPromptMarkup(
            rawText: rawText,
            plainText: String(plainChars),
            emphasisRanges: emphasisRanges,
            chapterHeadings: chapterHeadings,
            plainToRawCharOffsets: plainToRaw,
            rawCharToUTF16: rawCharToUTF16,
            lockedBlocks: plainLockedBlocks,
            escapedBracketPlainOffsets: escapedPlainOffsets
        )
    }

    /// Produces exact UTF-16 `NSRange` tokens for highlighting `[LOCKED: ...]`, `**bold**`,
    /// and `# Heading` syntax inside macOS `HighlightingTextEditor` and iOS `BracketHighlightingTextEditor`.
    nonisolated static func editorHighlightTokens(in rawText: String) -> [PromptEditorHighlightToken] {
        let hasLockedPrefix = StageCueParser.containsLockedPrefix(in: rawText)
        guard rawText.contains("**") || rawText.contains("#") || hasLockedPrefix else { return [] }

        let rawChars = Array(rawText)
        let utf16Offsets = buildCharToUTF16Offsets(rawText, charCount: rawChars.count)
        let unwrappedResult = unwrapLockedBlocks(
            rawText: rawText,
            rawChars: rawChars,
            rawCharToUTF16: utf16Offsets
        )
        let workChars = unwrappedResult.chars
        let workToRaw = unwrappedResult.unwrappedToRaw

        func makeNSRangeFromWork(_ workRange: Range<Int>) -> NSRange {
            if workToRaw.isEmpty {
                let start = utf16Offsets[max(0, min(workRange.lowerBound, rawChars.count))]
                let end = utf16Offsets[max(0, min(workRange.upperBound, rawChars.count))]
                return NSRange(location: start, length: max(0, end - start))
            }
            guard workRange.lowerBound < workRange.upperBound else { return NSRange(location: 0, length: 0) }
            let rawStart = workToRaw[max(0, min(workRange.lowerBound, workToRaw.count - 1))]
            let rawLast = workToRaw[max(0, min(workRange.upperBound - 1, workToRaw.count - 1))]
            let start = utf16Offsets[max(0, min(rawStart, rawChars.count))]
            let end = utf16Offsets[max(0, min(rawLast + 1, rawChars.count))]
            return NSRange(location: start, length: max(0, end - start))
        }

        var tokens: [PromptEditorHighlightToken] = []

        // Emit locked-block tokens first so bold/heading tokens painted afterwards layer cleanly inside locked blocks.
        for block in unwrappedResult.rawLockedBlocks {
            if block.openUTF16Range.length > 0 {
                tokens.append(PromptEditorHighlightToken(kind: .lockedDelimiter, nsRange: block.openUTF16Range))
            }
            if block.innerUTF16Range.length > 0 {
                tokens.append(PromptEditorHighlightToken(kind: .lockedContent, nsRange: block.innerUTF16Range))
            }
            if block.closeUTF16Range.length > 0 {
                tokens.append(PromptEditorHighlightToken(kind: .lockedDelimiter, nsRange: block.closeUTF16Range))
            }
        }

        let lineSpans = splitRawLines(workChars)
        var paragraphLines: [RawLineSpan] = []

        func flushParagraphTokens() {
            guard !paragraphLines.isEmpty else { return }
            let start = paragraphLines.first!.contentStart
            let end = paragraphLines.last!.contentEnd
            paragraphLines.removeAll(keepingCapacity: true)

            let matches = findBoldMatches(in: workChars, start: start, end: end)
            for match in matches {
                tokens.append(PromptEditorHighlightToken(
                    kind: .emphasisDelimiter,
                    nsRange: makeNSRangeFromWork(match.openStart..<(match.openStart + 2))
                ))
                tokens.append(PromptEditorHighlightToken(
                    kind: .emphasisContent,
                    nsRange: makeNSRangeFromWork((match.openStart + 2)..<match.closeStart)
                ))
                tokens.append(PromptEditorHighlightToken(
                    kind: .emphasisDelimiter,
                    nsRange: makeNSRangeFromWork(match.closeStart..<(match.closeStart + 2))
                ))
            }
        }

        for lineSpan in lineSpans {
            let isBlank = (lineSpan.contentStart..<lineSpan.contentEnd).allSatisfy {
                workChars[$0].isWhitespace
            }
            if isBlank {
                flushParagraphTokens()
                continue
            }
            if let heading = matchATXHeading(in: workChars, span: lineSpan) {
                flushParagraphTokens()
                tokens.append(PromptEditorHighlightToken(
                    kind: .headingPrefix,
                    nsRange: makeNSRangeFromWork(heading.prefixRange)
                ))
                tokens.append(PromptEditorHighlightToken(
                    kind: .headingContent,
                    nsRange: makeNSRangeFromWork(heading.titleRange)
                ))
                if !heading.trailingRange.isEmpty {
                    tokens.append(PromptEditorHighlightToken(
                        kind: .headingPrefix,
                        nsRange: makeNSRangeFromWork(heading.trailingRange)
                    ))
                }
                continue
            }
            paragraphLines.append(lineSpan)
        }
        flushParagraphTokens()

        return tokens
    }

    /// Returns paired Character offsets `(openStart, closeStart)` for every balanced `**...**`
    /// emphasis span in `rawText`, skipping ATX heading lines identically to `parse(_:)`.
    nonisolated static func boldDelimiterCharRanges(in rawText: String) -> [(openStart: Int, closeStart: Int)] {
        guard rawText.contains("**") else { return [] }
        let rawChars = Array(rawText)
        let rawCharToUTF16 = buildCharToUTF16Offsets(rawText, charCount: rawChars.count)
        let unwrappedResult = unwrapLockedBlocks(
            rawText: rawText,
            rawChars: rawChars,
            rawCharToUTF16: rawCharToUTF16
        )
        let workChars = unwrappedResult.chars
        let workToRaw = unwrappedResult.unwrappedToRaw
        let lineSpans = splitRawLines(workChars)
        var results: [(openStart: Int, closeStart: Int)] = []
        var paragraphLines: [RawLineSpan] = []

        func mapToRaw(_ workIdx: Int) -> Int {
            guard !workToRaw.isEmpty else { return workIdx }
            return workToRaw[max(0, min(workIdx, workToRaw.count - 1))]
        }

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            let start = paragraphLines.first!.contentStart
            let end = paragraphLines.last!.contentEnd
            paragraphLines.removeAll(keepingCapacity: true)
            for match in findBoldMatches(in: workChars, start: start, end: end) {
                results.append((openStart: mapToRaw(match.openStart), closeStart: mapToRaw(match.closeStart)))
            }
        }

        for lineSpan in lineSpans {
            let isBlank = (lineSpan.contentStart..<lineSpan.contentEnd).allSatisfy { workChars[$0].isWhitespace }
            if isBlank {
                flushParagraph()
                continue
            }
            if matchATXHeading(in: workChars, span: lineSpan) != nil {
                flushParagraph()
                continue
            }
            paragraphLines.append(lineSpan)
        }
        flushParagraph()
        return results
    }

    // MARK: - Internal Scanning Helpers

    private nonisolated struct BoldMatch {
        let openStart: Int
        let closeStart: Int
    }

    private nonisolated static func splitRawLines(_ chars: [Character]) -> [RawLineSpan] {
        var spans: [RawLineSpan] = []
        var lineStart = 0
        var i = 0
        while i < chars.count {
            if chars[i] == "\n" || chars[i] == "\r\n" || chars[i] == "\r" {
                spans.append(RawLineSpan(contentStart: lineStart, contentEnd: i, newlineIndex: i))
                lineStart = i + 1
            }
            i += 1
        }
        if lineStart < chars.count || spans.isEmpty {
            spans.append(RawLineSpan(contentStart: lineStart, contentEnd: chars.count, newlineIndex: nil))
        }
        return spans
    }

    private nonisolated static func matchATXHeading(
        in chars: [Character],
        span: RawLineSpan
    ) -> ATXHeadingMatch? {
        var i = span.contentStart
        var leadingSpaces = 0
        while i < span.contentEnd && chars[i] == " " && leadingSpaces < 4 {
            leadingSpaces += 1
            i += 1
        }
        guard leadingSpaces <= 3 else { return nil }

        var hashCount = 0
        while i < span.contentEnd && chars[i] == "#" {
            hashCount += 1
            i += 1
        }
        guard hashCount >= 1 && hashCount <= 6 else { return nil }
        guard i < span.contentEnd && (chars[i] == " " || chars[i] == "\t") else { return nil }

        while i < span.contentEnd && (chars[i] == " " || chars[i] == "\t") {
            i += 1
        }
        let titleStart = i
        var titleEnd = span.contentEnd
        while titleEnd > titleStart && (chars[titleEnd - 1] == " " || chars[titleEnd - 1] == "\t") {
            titleEnd -= 1
        }

        // CommonMark optional closing hashes preceded by space/tab (preserves `# Intro to C#`)
        var checkEnd = titleEnd
        while checkEnd > titleStart && chars[checkEnd - 1] == "#" {
            checkEnd -= 1
        }
        if checkEnd < titleEnd {
            if checkEnd == titleStart {
                return nil // Line of only hashes (`# ###`) has empty title
            }
            if chars[checkEnd - 1] == " " || chars[checkEnd - 1] == "\t" {
                var trimmedBeforeClosing = checkEnd
                while trimmedBeforeClosing > titleStart
                    && (chars[trimmedBeforeClosing - 1] == " " || chars[trimmedBeforeClosing - 1] == "\t") {
                    trimmedBeforeClosing -= 1
                }
                titleEnd = trimmedBeforeClosing
            }
        }

        guard titleEnd > titleStart else { return nil }
        let title = String(chars[titleStart..<titleEnd])
        return ATXHeadingMatch(
            prefixRange: span.contentStart..<titleStart,
            titleRange: titleStart..<titleEnd,
            trailingRange: titleEnd..<span.contentEnd,
            title: title
        )
    }

    private nonisolated static func balancedBracketSpans(
        in chars: [Character],
        start: Int,
        end: Int
    ) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var openIdx: Int? = nil
        var i = start
        while i < end {
            if chars[i] == "[", openIdx == nil {
                openIdx = i
            } else if chars[i] == "]", let open = openIdx {
                ranges.append(open..<(i + 1))
                openIdx = nil
            }
            i += 1
        }
        return ranges
    }

    private nonisolated static func findBoldMatches(
        in chars: [Character],
        start: Int,
        end: Int
    ) -> [BoldMatch] {
        let bracketSpans = balancedBracketSpans(in: chars, start: start, end: end)
        var bracketCursor = 0

        func containingBracketSpan(at idx: Int) -> Range<Int>? {
            while bracketCursor < bracketSpans.count && bracketSpans[bracketCursor].upperBound <= idx {
                bracketCursor += 1
            }
            if bracketCursor < bracketSpans.count && bracketSpans[bracketCursor].contains(idx) {
                return bracketSpans[bracketCursor]
            }
            return nil
        }

        var matches: [BoldMatch] = []
        var i = start

        while i + 1 < end {
            if let bSpan = containingBracketSpan(at: i) {
                i = bSpan.upperBound
                continue
            }

            if chars[i] == "*" && chars[i + 1] == "*" {
                // Skip 4+ consecutive asterisks (`****`) literally
                var starRunEnd = i
                while starRunEnd < end && chars[starRunEnd] == "*" {
                    starRunEnd += 1
                }
                let starRunLen = starRunEnd - i
                if starRunLen >= 4 {
                    i = starRunEnd
                    continue
                }

                // CommonMark flanking opener: content right after `**` cannot be whitespace
                let contentStart = i + 2
                guard contentStart < end && !chars[contentStart].isWhitespace else {
                    i += 2
                    continue
                }

                // Search for matching closing `**` outside bracket spans
                var j = contentStart
                var scanBracketIdx = bracketCursor
                var foundClose: Int? = nil

                while j + 1 < end {
                    while scanBracketIdx < bracketSpans.count && bracketSpans[scanBracketIdx].upperBound <= j {
                        scanBracketIdx += 1
                    }
                    if scanBracketIdx < bracketSpans.count && bracketSpans[scanBracketIdx].contains(j) {
                        j = bracketSpans[scanBracketIdx].upperBound
                        continue
                    }

                    if chars[j] == "*" && chars[j + 1] == "*" {
                        // Handle `***bold italic***`: if 3 stars close the run, match the last 2
                        var closeRunEnd = j
                        while closeRunEnd < end && chars[closeRunEnd] == "*" {
                            closeRunEnd += 1
                        }
                        let closeRunLen = closeRunEnd - j
                        if closeRunLen >= 4 {
                            j = closeRunEnd
                            continue
                        }
                        let closePos = closeRunLen == 3 ? (j + 1) : j
                        if closePos > contentStart && !chars[closePos - 1].isWhitespace {
                            foundClose = closePos
                            break
                        }
                        j = closeRunEnd
                        continue
                    }
                    j += 1
                }

                if let closePos = foundClose {
                    matches.append(BoldMatch(openStart: i, closeStart: closePos))
                    i = closePos + 2
                    continue
                }
            }

            i += 1
        }

        return matches
    }

    private nonisolated static func appendParagraphSpan(
        rawChars: [Character],
        start: Int,
        end: Int,
        plainChars: inout [Character],
        plainToRaw: inout [Int],
        emphasisRanges: inout [Range<Int>]
    ) {
        let matches = findBoldMatches(in: rawChars, start: start, end: end)
        guard !matches.isEmpty else {
            for k in start..<end {
                plainToRaw.append(k)
                plainChars.append(rawChars[k])
            }
            return
        }

        let bracketSpans = balancedBracketSpans(in: rawChars, start: start, end: end)
        var bracketCursor = 0
        var rawCursor = start

        for match in matches {
            while rawCursor < match.openStart {
                plainToRaw.append(rawCursor)
                plainChars.append(rawChars[rawCursor])
                rawCursor += 1
            }

            // Emit inner emphasis characters, excluding any embedded `[bracketed cues]` from emphasisRanges
            let contentRawStart = match.openStart + 2
            let contentRawEnd = match.closeStart
            var empPlainRunStart: Int? = nil

            for k in contentRawStart..<contentRawEnd {
                while bracketCursor < bracketSpans.count && bracketSpans[bracketCursor].upperBound <= k {
                    bracketCursor += 1
                }
                let insideBracket = bracketCursor < bracketSpans.count && bracketSpans[bracketCursor].contains(k)
                if insideBracket {
                    if let runStart = empPlainRunStart, plainChars.count > runStart {
                        emphasisRanges.append(runStart..<plainChars.count)
                        empPlainRunStart = nil
                    }
                } else if empPlainRunStart == nil {
                    empPlainRunStart = plainChars.count
                }
                plainToRaw.append(k)
                plainChars.append(rawChars[k])
            }
            if let runStart = empPlainRunStart, plainChars.count > runStart {
                emphasisRanges.append(runStart..<plainChars.count)
            }

            rawCursor = match.closeStart + 2
        }

        while rawCursor < end {
            plainToRaw.append(rawCursor)
            plainChars.append(rawChars[rawCursor])
            rawCursor += 1
        }
    }

    private nonisolated static func buildCharToUTF16Offsets(_ text: String, charCount: Int) -> [Int] {
        var offsets: [Int] = []
        offsets.reserveCapacity(charCount + 1)
        var utf16Pos = 0
        for ch in text {
            offsets.append(utf16Pos)
            utf16Pos += ch.utf16.count
        }
        offsets.append(utf16Pos)
        return offsets
    }
}

// MARK: - Text Direction

nonisolated enum PromptTextDirection: Equatable, Sendable {
    case leftToRight
    case rightToLeft

    nonisolated static func inferred(from text: String) -> PromptTextDirection {
        if StageCueParser.containsLockedPrefix(in: text) {
            let parsed = PromptMarkupParser.parse(text)
            return inferred(from: parsed.plainText, excludingRanges: [])
        }
        return inferred(from: text, excludingRanges: [])
    }

    nonisolated static func inferred(
        from text: String,
        excludingRanges: [Range<Int>]
    ) -> PromptTextDirection {
        var insideCue = false
        var charIndex = 0
        var rangeCursor = 0

        for character in text {
            while rangeCursor < excludingRanges.count
                && excludingRanges[rangeCursor].upperBound <= charIndex {
                rangeCursor += 1
            }
            let inExcluded = rangeCursor < excludingRanges.count
                && excludingRanges[rangeCursor].contains(charIndex)
            charIndex += 1

            if inExcluded { continue }

            for scalar in character.unicodeScalars {
                if scalar == "[" {
                    insideCue = true
                    continue
                }
                if scalar == "]" {
                    insideCue = false
                    continue
                }
                guard !insideCue, CharacterSet.letters.contains(scalar) else { continue }
                return scalar.isStrongRightToLeft ? .rightToLeft : .leftToRight
            }
        }
        return .leftToRight
    }
}

private extension Unicode.Scalar {
    nonisolated var isStrongRightToLeft: Bool {
        let value = value
        return (value >= 0x0590 && value <= 0x08FF)
            || (value >= 0xFB1D && value <= 0xFDFF)
            || (value >= 0xFE70 && value <= 0xFEFF)
            || (value >= 0x10800 && value <= 0x10FFF)
            || (value >= 0x1E800 && value <= 0x1EEFF)
    }
}

// MARK: - PromptWord & PromptScript (Single Source of Truth)

nonisolated struct PromptWord: Identifiable, Equatable, Sendable {
    let id: Int
    let text: String
    let characterRange: Range<Int>
    let isAnnotation: Bool
    let hasTrailingSpace: Bool
    let isEmphasized: Bool
    let emphasisSubranges: [Range<Int>]
    let isChapterHeading: Bool
    /// Exact UTF-16 offset and length in the uncollapsed raw source text (`#96`).
    let rawUTF16Location: Int
    let rawUTF16Length: Int
    let isLocked: Bool
    let lockedBlockIndex: Int?

    nonisolated var rawUTF16Range: NSRange {
        NSRange(location: rawUTF16Location, length: rawUTF16Length)
    }

    nonisolated init(
        id: Int,
        text: String,
        characterRange: Range<Int>,
        isAnnotation: Bool,
        hasTrailingSpace: Bool = true,
        isEmphasized: Bool = false,
        emphasisSubranges: [Range<Int>] = [],
        isChapterHeading: Bool = false,
        rawUTF16Location: Int = 0,
        rawUTF16Length: Int = 0,
        isLocked: Bool = false,
        lockedBlockIndex: Int? = nil
    ) {
        self.id = id
        self.text = text
        self.characterRange = characterRange
        self.isAnnotation = isAnnotation
        self.hasTrailingSpace = hasTrailingSpace
        self.isEmphasized = isEmphasized
        self.emphasisSubranges = emphasisSubranges
        self.isChapterHeading = isChapterHeading
        self.rawUTF16Location = rawUTF16Location
        self.rawUTF16Length = rawUTF16Length
        self.isLocked = isLocked || lockedBlockIndex != nil
        self.lockedBlockIndex = lockedBlockIndex
    }
}

nonisolated struct PromptScript: Equatable, Sendable {
    let rawText: String
    let text: String
    let words: [PromptWord]
    let annotationRanges: [Range<Int>]
    let annotationStyleRanges: [Range<Int>]
    /// Balanced `[...]` cue ranges in original uncollapsed raw UTF-16 coordinates (`#96`),
    /// honoring `\[` escapes and balanced nested cues via `StageCueParser`.
    let rawAnnotationUTF16Ranges: [NSRange]
    let emphasisRanges: [Range<Int>]
    let emphasisNSRanges: [NSRange]
    let annotationStyleNSRanges: [NSRange]
    let chapterHeadingNSRanges: [NSRange]
    let chapterHeadings: [PromptChapterHeading]
    let lockedBlocks: [PromptLockedBlock]
    let lockedBlockNSRanges: [NSRange]
    let paragraphBreakWordIndices: Set<Int>
    let sentenceStartOffsets: [Int]
    let direction: PromptTextDirection

    nonisolated static func splitWords(_ text: String) -> [String] {
        PromptMarkupParser.splitWordsWithRanges(text).map(\.word)
    }

    nonisolated static func == (lhs: PromptScript, rhs: PromptScript) -> Bool {
        lhs.rawText == rhs.rawText
    }

    nonisolated init(_ rawText: String) {
        self.rawText = rawText
        let parsed = PromptMarkupParser.parse(rawText)
        let rawWordsWithRanges = PromptMarkupParser.splitWordsWithRanges(parsed.plainText)
        let rawWords = rawWordsWithRanges.map(\.word)
        let collapsed = rawWords.joined(separator: " ")

        // Project plainText ranges -> collapsed ranges with exact CJK/whitespace preservation
        let collapsedRawWordOffsets: [Int] = {
            var offsets: [Int] = []
            offsets.reserveCapacity(rawWords.count)
            var cursor = 0
            for word in rawWords {
                offsets.append(cursor)
                cursor += word.count + 1
            }
            return offsets
        }()

        var headingWordCursor = 0
        let projectedHeadings: [PromptChapterHeading] = parsed.chapterHeadings.compactMap { heading in
            guard let projectedRange = Self.projectRange(
                heading.characterRange,
                rawWordsWithRanges: rawWordsWithRanges,
                collapsedOffsets: collapsedRawWordOffsets,
                wordCursor: &headingWordCursor
            ) else { return nil }
            return PromptChapterHeading(title: heading.title, characterRange: projectedRange)
        }
        let chapterHeadingRanges = projectedHeadings.map(\.characterRange)

        var lockedWordCursor = 0
        let candidateLockedBlocks: [PromptLockedBlock] = parsed.lockedBlocks.compactMap { block in
            guard let projectedRange = Self.projectRange(
                block.characterRange,
                rawWordsWithRanges: rawWordsWithRanges,
                collapsedOffsets: collapsedRawWordOffsets,
                wordCursor: &lockedWordCursor
            ) else { return nil }
            return PromptLockedBlock(
                label: block.label,
                characterRange: projectedRange,
                rawUTF16Range: block.rawUTF16Range
            )
        }

        var emphasisWordCursor = 0
        let projectedEmphasisRanges: [Range<Int>] = Self.coalesceRanges(
            parsed.emphasisRanges.compactMap { empRange in
                Self.projectRange(
                    empRange,
                    rawWordsWithRanges: rawWordsWithRanges,
                    collapsedOffsets: collapsedRawWordOffsets,
                    wordCursor: &emphasisWordCursor
                )
            }
        )

        var escapedCollapsedOffsets: Set<Int> = []
        if !parsed.escapedBracketPlainOffsets.isEmpty {
            escapedCollapsedOffsets.reserveCapacity(parsed.escapedBracketPlainOffsets.count)
            for (wordIdx, item) in rawWordsWithRanges.enumerated() {
                let collapsedStart = collapsedRawWordOffsets[wordIdx]
                for plainPos in item.sourceRange where parsed.escapedBracketPlainOffsets.contains(plainPos) {
                    escapedCollapsedOffsets.insert(collapsedStart + (plainPos - item.sourceRange.lowerBound))
                }
            }
        }

        // Compute bracket cues ONLY outside chapter heading ranges and escaped literal brackets
        // so `# Intro [Draft]` and `\[...\]` inside `[LOCKED: ...]` never become stage cues.
        let bracketAnnotationRanges = Self.bracketAnnotationRanges(
            in: collapsed,
            excluding: chapterHeadingRanges,
            escapedBracketOffsets: escapedCollapsedOffsets
        )
        let allAnnotationRanges = Self.mergeAnnotationRanges(
            bracketAnnotationRanges + chapterHeadingRanges
        )

        // Split word ranges at cue/chapter boundaries without adding spaces to displayed text.
        let cueBoundaries = allAnnotationRanges.flatMap { [$0.lowerBound, $0.upperBound] }
        var styleRanges = allAnnotationRanges
        var boundaryIndex = 0
        var headingCursor = 0
        var emphasisCursor = 0
        var lockedCursor = 0
        var offset = 0
        var builtWords: [PromptWord] = []
        builtWords.reserveCapacity(rawWords.count)
        var candidateBlockHasSpokenWord = Array(repeating: false, count: candidateLockedBlocks.count)

        for (rawWordIdx, word) in rawWords.enumerated() {
            let wordEnd = offset + word.count
            let isLastRawWord = rawWordIdx + 1 == rawWords.count
            var start = word.startIndex
            var plainSubOffset = rawWordsWithRanges[rawWordIdx].sourceRange.lowerBound

            while offset < wordEnd {
                while boundaryIndex < cueBoundaries.count, cueBoundaries[boundaryIndex] <= offset {
                    boundaryIndex += 1
                }
                let nextBoundary = boundaryIndex < cueBoundaries.count
                    ? cueBoundaries[boundaryIndex] : wordEnd
                let endOffset = min(nextBoundary, wordEnd)
                let partCharCount = endOffset - offset
                let end = word.index(start, offsetBy: partCharCount)
                let part = String(word[start..<end])
                let rawStartUTF16 = parsed.utf16RawOffset(forPlainCharOffset: plainSubOffset)
                let rawEndUTF16: Int
                if partCharCount > 0, !parsed.rawCharToUTF16.isEmpty {
                    let lastRawCharIdx = parsed.rawOffset(forPlainOffset: plainSubOffset + partCharCount - 1)
                    let endIdx = min(lastRawCharIdx + 1, parsed.rawCharToUTF16.count - 1)
                    rawEndUTF16 = parsed.rawCharToUTF16[endIdx]
                } else {
                    rawEndUTF16 = rawStartUTF16
                }
                let rawLengthUTF16 = max(0, rawEndUTF16 - rawStartUTF16)
                let isInsideAnnotationSpan = !boundaryIndex.isMultiple(of: 2)
                let range = offset..<endOffset

                while headingCursor < chapterHeadingRanges.count
                    && chapterHeadingRanges[headingCursor].upperBound <= range.lowerBound {
                    headingCursor += 1
                }
                let isHeadingWord = headingCursor < chapterHeadingRanges.count
                    && chapterHeadingRanges[headingCursor].lowerBound <= range.lowerBound
                    && chapterHeadingRanges[headingCursor].upperBound >= range.upperBound

                while lockedCursor < candidateLockedBlocks.count
                    && candidateLockedBlocks[lockedCursor].characterRange.upperBound <= range.lowerBound {
                    lockedCursor += 1
                }
                let candidateLockedIndex: Int?
                if lockedCursor < candidateLockedBlocks.count
                    && candidateLockedBlocks[lockedCursor].characterRange.lowerBound <= range.lowerBound
                    && candidateLockedBlocks[lockedCursor].characterRange.upperBound >= range.upperBound {
                    candidateLockedIndex = lockedCursor
                } else {
                    candidateLockedIndex = nil
                }

                let hasNoReadableCharacters = !part.contains { $0.isLetter || $0.isNumber }
                let isAnnotation = isInsideAnnotationSpan || isHeadingWord || hasNoReadableCharacters
                if !isInsideAnnotationSpan && !isHeadingWord && hasNoReadableCharacters {
                    styleRanges.append(range)
                }
                if !isAnnotation, let idx = candidateLockedIndex {
                    candidateBlockHasSpokenWord[idx] = true
                }

                var localEmphasis: [Range<Int>] = []
                if !isAnnotation && !projectedEmphasisRanges.isEmpty {
                    while emphasisCursor < projectedEmphasisRanges.count
                        && projectedEmphasisRanges[emphasisCursor].upperBound <= range.lowerBound {
                        emphasisCursor += 1
                    }
                    var scanIdx = emphasisCursor
                    while scanIdx < projectedEmphasisRanges.count {
                        let emp = projectedEmphasisRanges[scanIdx]
                        if emp.lowerBound >= range.upperBound { break }
                        let lo = max(range.lowerBound, emp.lowerBound) - range.lowerBound
                        let hi = min(range.upperBound, emp.upperBound) - range.lowerBound
                        if hi > lo {
                            localEmphasis.append(lo..<hi)
                        }
                        scanIdx += 1
                    }
                }

                let trailingSpace = (endOffset == wordEnd) && !isLastRawWord

                builtWords.append(
                    PromptWord(
                        id: builtWords.count,
                        text: part,
                        characterRange: range,
                        isAnnotation: isAnnotation,
                        hasTrailingSpace: trailingSpace,
                        isEmphasized: !localEmphasis.isEmpty,
                        emphasisSubranges: localEmphasis,
                        isChapterHeading: isHeadingWord,
                        rawUTF16Location: rawStartUTF16,
                        rawUTF16Length: rawLengthUTF16,
                        isLocked: candidateLockedIndex != nil,
                        lockedBlockIndex: candidateLockedIndex
                    )
                )
                offset = endOffset
                start = end
                plainSubOffset += partCharCount
            }
            offset = wordEnd + 1
        }

        // Drop empty/cue-only locked blocks (e.g. `[LOCKED: ]` or `[LOCKED: [pause 2s]]`)
        // so zero phantom cards or spurious NLE markers are ever emitted.
        var keptLockedBlocks: [PromptLockedBlock] = []
        if !candidateLockedBlocks.isEmpty {
            var remap = Array(repeating: -1, count: candidateLockedBlocks.count)
            for (idx, block) in candidateLockedBlocks.enumerated() where candidateBlockHasSpokenWord[idx] {
                remap[idx] = keptLockedBlocks.count
                keptLockedBlocks.append(block)
            }
            if keptLockedBlocks.count != candidateLockedBlocks.count {
                builtWords = builtWords.map { w in
                    guard let oldIdx = w.lockedBlockIndex else { return w }
                    let newIdx = remap[oldIdx]
                    return PromptWord(
                        id: w.id,
                        text: w.text,
                        characterRange: w.characterRange,
                        isAnnotation: w.isAnnotation,
                        hasTrailingSpace: w.hasTrailingSpace,
                        isEmphasized: w.isEmphasized,
                        emphasisSubranges: w.emphasisSubranges,
                        isChapterHeading: w.isChapterHeading,
                        rawUTF16Location: w.rawUTF16Location,
                        rawUTF16Length: w.rawUTF16Length,
                        isLocked: newIdx >= 0,
                        lockedBlockIndex: newIdx >= 0 ? newIdx : nil
                    )
                }
            }
        }

        // Subtract annotation ranges from final emphasisRanges so cues/headings never render as vocal emphasis
        let cleanEmphasisRanges = Self.subtractRanges(projectedEmphasisRanges, removing: allAnnotationRanges)
        let sortedStyleRanges = styleRanges.sorted { $0.lowerBound < $1.lowerBound }

        // Precompute UTF-16 NSRanges in a single O(N) pass
        let charToUTF16 = Self.buildCharToUTF16Table(for: collapsed)
        let precomputedEmphasisNSRanges = cleanEmphasisRanges.map { range -> NSRange in
            let lo = charToUTF16[max(0, min(range.lowerBound, charToUTF16.count - 1))]
            let hi = charToUTF16[max(0, min(range.upperBound, charToUTF16.count - 1))]
            return NSRange(location: lo, length: max(0, hi - lo))
        }
        let precomputedAnnotationNSRanges = sortedStyleRanges.map { range -> NSRange in
            let lo = charToUTF16[max(0, min(range.lowerBound, charToUTF16.count - 1))]
            let hi = charToUTF16[max(0, min(range.upperBound, charToUTF16.count - 1))]
            return NSRange(location: lo, length: max(0, hi - lo))
        }
        let precomputedChapterHeadingNSRanges = chapterHeadingRanges.map { range -> NSRange in
            let lo = charToUTF16[max(0, min(range.lowerBound, charToUTF16.count - 1))]
            let hi = charToUTF16[max(0, min(range.upperBound, charToUTF16.count - 1))]
            return NSRange(location: lo, length: max(0, hi - lo))
        }
        let precomputedLockedBlockNSRanges = keptLockedBlocks.map { block -> NSRange in
            let range = block.characterRange
            let lo = charToUTF16[max(0, min(range.lowerBound, charToUTF16.count - 1))]
            let hi = charToUTF16[max(0, min(range.upperBound, charToUTF16.count - 1))]
            return NSRange(location: lo, length: max(0, hi - lo))
        }

        let (computedSentenceStarts, computedParagraphBreaks) = Self.computeSentenceAndParagraphStructure(
            plainText: parsed.plainText,
            words: builtWords
        )

        text = collapsed
        words = builtWords
        annotationRanges = allAnnotationRanges
        annotationStyleRanges = sortedStyleRanges
        rawAnnotationUTF16Ranges = StageCueParser.parse(rawText).map(\.rawUTF16Range)
        emphasisRanges = cleanEmphasisRanges
        emphasisNSRanges = precomputedEmphasisNSRanges
        annotationStyleNSRanges = precomputedAnnotationNSRanges
        chapterHeadingNSRanges = precomputedChapterHeadingNSRanges
        chapterHeadings = projectedHeadings
        lockedBlocks = keptLockedBlocks
        lockedBlockNSRanges = precomputedLockedBlockNSRanges
        paragraphBreakWordIndices = computedParagraphBreaks
        sentenceStartOffsets = computedSentenceStarts
        direction = PromptTextDirection.inferred(from: collapsed, excludingRanges: chapterHeadingRanges)
    }

    nonisolated var characterCount: Int { text.count }

    nonisolated func characterOffset(forWordProgress progress: Double) -> Int {
        guard !words.isEmpty else { return 0 }
        let clamped = max(0, min(progress, Double(words.count)))
        let wholeWord = min(Int(clamped), words.count)
        guard wholeWord < words.count else { return characterCount }
        let fraction = clamped - Double(wholeWord)
        let word = words[wholeWord]
        return min(characterCount, word.characterRange.lowerBound + Int(Double(word.text.count) * fraction))
    }

    nonisolated func wordProgress(forCharacterOffset offset: Int) -> Double {
        let clamped = max(0, min(offset, characterCount))
        for word in words {
            if clamped <= word.characterRange.upperBound {
                let position = max(0, clamped - word.characterRange.lowerBound)
                return Double(word.id) + Double(position) / Double(max(1, word.text.count))
            }
        }
        return Double(words.count)
    }

    nonisolated func activeWord(atCharacterOffset offset: Int) -> PromptWord? {
        guard let index = words.firstIndex(where: { offset <= $0.characterRange.upperBound }) else {
            return words.last
        }
        if index + 1 < words.count, words[index + 1].characterRange.lowerBound == offset {
            return words[index + 1]
        }
        return words[index]
    }

    /// Start character offset of the sentence containing `characterOffset`.
    nonisolated func sentenceStartOffset(containing characterOffset: Int) -> Int {
        let clamped = max(0, min(characterOffset, characterCount))
        guard let first = sentenceStartOffsets.first else { return 0 }
        var current = first
        for start in sentenceStartOffsets {
            if start <= clamped {
                current = start
            } else {
                break
            }
        }
        return current
    }

    /// Rewinds to the start of the current sentence if already more than `minProgressIntoSentence`
    /// characters into it; otherwise rewinds to the start of the previous sentence.
    nonisolated func previousSentenceStartOffset(
        before characterOffset: Int,
        minProgressIntoSentence: Int = 8
    ) -> Int {
        let clamped = max(0, min(characterOffset, characterCount))
        guard !sentenceStartOffsets.isEmpty else { return 0 }

        var currentIndex = 0
        for (idx, start) in sentenceStartOffsets.enumerated() {
            if start <= clamped {
                currentIndex = idx
            } else {
                break
            }
        }

        let currentStart = sentenceStartOffsets[currentIndex]
        if clamped - currentStart >= minProgressIntoSentence {
            return currentStart
        }
        return currentIndex > 0 ? sentenceStartOffsets[currentIndex - 1] : currentStart
    }

    /// Start character offset of the next sentence after `characterOffset`, or `characterCount`.
    nonisolated func nextSentenceStartOffset(after characterOffset: Int) -> Int {
        let clamped = max(0, min(characterOffset, characterCount))
        return sentenceStartOffsets.first(where: { $0 > clamped }) ?? characterCount
    }

    // MARK: - Projection & Structure Helpers

    private nonisolated static func projectRange(
        _ sourceRange: Range<Int>,
        rawWordsWithRanges: [(word: String, sourceRange: Range<Int>)],
        collapsedOffsets: [Int],
        wordCursor: inout Int
    ) -> Range<Int>? {
        while wordCursor < rawWordsWithRanges.count
            && rawWordsWithRanges[wordCursor].sourceRange.upperBound <= sourceRange.lowerBound {
            wordCursor += 1
        }
        var projectedLower: Int? = nil
        var projectedUpper: Int? = nil
        var idx = wordCursor

        while idx < rawWordsWithRanges.count {
            let item = rawWordsWithRanges[idx]
            if item.sourceRange.lowerBound >= sourceRange.upperBound { break }
            let overlapStart = max(item.sourceRange.lowerBound, sourceRange.lowerBound)
            let overlapEnd = min(item.sourceRange.upperBound, sourceRange.upperBound)
            if overlapEnd > overlapStart {
                let wordCollapsedStart = collapsedOffsets[idx]
                let localStart = overlapStart - item.sourceRange.lowerBound
                let localEnd = overlapEnd - item.sourceRange.lowerBound
                let cStart = wordCollapsedStart + localStart
                let cEnd = wordCollapsedStart + localEnd
                if projectedLower == nil { projectedLower = cStart }
                projectedUpper = cEnd
            }
            if item.sourceRange.upperBound <= sourceRange.upperBound {
                wordCursor = idx + 1
            }
            idx += 1
        }

        guard let lo = projectedLower, let hi = projectedUpper, hi > lo else { return nil }
        return lo..<hi
    }

    private nonisolated static func bracketAnnotationRanges(
        in collapsed: String,
        excluding excludedRanges: [Range<Int>],
        escapedBracketOffsets: Set<Int> = []
    ) -> [Range<Int>] {
        if excludedRanges.isEmpty && escapedBracketOffsets.isEmpty {
            return SpeechTextAlignment.annotationRanges(in: collapsed)
        }
        var ranges: [Range<Int>] = []
        var openingIndex: Int? = nil
        var excludedCursor = 0
        for (index, character) in collapsed.enumerated() {
            while excludedCursor < excludedRanges.count
                && excludedRanges[excludedCursor].upperBound <= index {
                excludedCursor += 1
            }
            if excludedCursor < excludedRanges.count
                && excludedRanges[excludedCursor].contains(index) {
                openingIndex = nil
                continue
            }
            if !escapedBracketOffsets.isEmpty && escapedBracketOffsets.contains(index) {
                continue
            }
            if character == "[", openingIndex == nil {
                openingIndex = index
            } else if character == "]", let start = openingIndex {
                ranges.append(start..<(index + 1))
                openingIndex = nil
            }
        }
        return ranges
    }

    /// Sorts annotation ranges and merges only strictly overlapping spans (`<`),
    /// preserving adjacent distinct cues like `[one][two]`.
    private nonisolated static func mergeAnnotationRanges(_ input: [Range<Int>]) -> [Range<Int>] {
        guard input.count > 1 else { return input }
        let sorted = input.sorted { lhs, rhs in
            if lhs.lowerBound != rhs.lowerBound { return lhs.lowerBound < rhs.lowerBound }
            return lhs.upperBound < rhs.upperBound
        }
        var merged: [Range<Int>] = []
        for r in sorted where !r.isEmpty {
            if let last = merged.last, r.lowerBound < last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    private nonisolated static func coalesceRanges(_ input: [Range<Int>]) -> [Range<Int>] {
        guard input.count > 1 else { return input }
        let sorted = input.sorted { lhs, rhs in
            if lhs.lowerBound != rhs.lowerBound { return lhs.lowerBound < rhs.lowerBound }
            return lhs.upperBound < rhs.upperBound
        }
        var merged: [Range<Int>] = []
        for r in sorted where !r.isEmpty {
            if let last = merged.last, r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    private nonisolated static func subtractRanges(
        _ base: [Range<Int>],
        removing exclusions: [Range<Int>]
    ) -> [Range<Int>] {
        guard !base.isEmpty, !exclusions.isEmpty else { return base }
        var result: [Range<Int>] = []
        for r in base {
            var cursor = r.lowerBound
            for ex in exclusions {
                if ex.upperBound <= cursor { continue }
                if ex.lowerBound >= r.upperBound { break }
                if ex.lowerBound > cursor {
                    result.append(cursor..<ex.lowerBound)
                }
                cursor = max(cursor, ex.upperBound)
                if cursor >= r.upperBound { break }
            }
            if cursor < r.upperBound {
                result.append(cursor..<r.upperBound)
            }
        }
        return result
    }

    private nonisolated static func buildCharToUTF16Table(for string: String) -> [Int] {
        var table: [Int] = []
        table.reserveCapacity(string.count + 1)
        var pos = 0
        for ch in string {
            table.append(pos)
            pos += ch.utf16.count
        }
        table.append(pos)
        return table
    }

    private nonisolated static func computeSentenceAndParagraphStructure(
        plainText: String,
        words: [PromptWord]
    ) -> (sentenceStarts: [Int], paragraphBreaks: Set<Int>) {
        guard !words.isEmpty else { return ([], []) }

        // Track raw-word indices that begin a new paragraph (separated by a blank line)
        var paragraphStartRawWordIndices = Set<Int>()
        let normalizedRaw = plainText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let paragraphs = normalizedRaw.components(separatedBy: "\n\n")
        var rawWordCursor = 0
        for paragraph in paragraphs {
            let count = PromptMarkupParser.splitWordsWithRanges(paragraph).count
            if count > 0 {
                if rawWordCursor > 0 {
                    paragraphStartRawWordIndices.insert(rawWordCursor)
                }
                rawWordCursor += count
            }
        }

        // Map each PromptWord to its enclosing raw-word index (splits happen inside cues without spaces)
        var rawIndexForWord: [Int] = []
        rawIndexForWord.reserveCapacity(words.count)
        var currentRawIndex = 0
        for (idx, word) in words.enumerated() {
            if idx > 0, word.characterRange.lowerBound > words[idx - 1].characterRange.upperBound {
                currentRawIndex += 1
            }
            rawIndexForWord.append(currentRawIndex)
        }

        var paragraphBreakWordIndices = Set<Int>()
        var starts: [Int] = []
        var expectNewSentence = true

        for (idx, word) in words.enumerated() {
            let isParagraphStart = paragraphStartRawWordIndices.contains(rawIndexForWord[idx])
                && (idx == 0 || rawIndexForWord[idx] != rawIndexForWord[idx - 1])
            if isParagraphStart {
                paragraphBreakWordIndices.insert(idx)
                expectNewSentence = true
            }
            if word.isChapterHeading {
                if idx > 0 && !words[idx - 1].isChapterHeading {
                    paragraphBreakWordIndices.insert(idx)
                }
                expectNewSentence = true
                continue
            }
            if idx > 0 && words[idx - 1].isChapterHeading {
                paragraphBreakWordIndices.insert(idx)
                expectNewSentence = true
            }
            if idx > 0 && word.lockedBlockIndex != words[idx - 1].lockedBlockIndex {
                paragraphBreakWordIndices.insert(idx)
                expectNewSentence = true
            }
            if word.isAnnotation {
                if Self.endsSentence(word.text) {
                    expectNewSentence = true
                }
                continue
            }
            if expectNewSentence {
                if starts.last != word.characterRange.lowerBound {
                    starts.append(word.characterRange.lowerBound)
                }
                expectNewSentence = false
            }
            if Self.endsSentence(word.text) {
                expectNewSentence = true
            }
        }
        return (starts, paragraphBreakWordIndices)
    }

    private nonisolated static func endsSentence(_ text: String) -> Bool {
        let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "»"]
        var trimmed = text
        while let last = trimmed.last, closers.contains(last) {
            trimmed.removeLast()
        }
        guard let finalChar = trimmed.last else { return false }
        return finalChar == "." || finalChar == "!" || finalChar == "?"
            || finalChar == "。" || finalChar == "！" || finalChar == "？"
    }

    nonisolated func nsRange(forCharacterRange range: Range<Int>) -> NSRange {
        let lower = text.index(text.startIndex, offsetBy: max(0, min(range.lowerBound, text.count)))
        let upper = text.index(text.startIndex, offsetBy: max(0, min(range.upperBound, text.count)))
        return NSRange(lower..<upper, in: text)
    }

    nonisolated func nsRange(upToCharacterOffset offset: Int) -> NSRange {
        nsRange(forCharacterRange: 0..<max(0, min(offset, text.count)))
    }
}
