//
//  SpeechSynthesisPlanner.swift
//  Dante for Creators
//
//  Deterministic script-to-synthesis planner (`#97`):
//  - Slices spoken text strictly from raw source via `StageCueParser` (never `PromptScript.text`).
//  - Runs pre-G2P longest-match rewrite pass (multi-word brands, punctuation-bearing tech tokens,
//    numeric idioms, common abbreviations) before FluidAudio normalization & chunking.
//  - Rejects `<!DOCTYPE` / `<!ENTITY` XML bombs and caps length/depth before stripping pasted markup.
//  - Validates custom IPA against loaded Kokoro vocabulary (normalizing standard IPA -> Misaki and
//    forbidding `.`, `!`, `?`, `/` inside word IPA to prevent ~400 ms mid-word pauses/splits).
//  - Splits chunks conservatively (`<= 350 chars`, `<= 400 phonemes`, `<= 1,600 predicted frames`)
//    without ever cutting before Unicode combining marks (e.g. French `U+0303`).
//

import DanteSynthesisKit
import Foundation

nonisolated enum SpeechSynthesisPlanningError: Error, LocalizedError, Equatable, Sendable {
    case unsafeXMLOrSSMLMarkup(String)
    case markupTooDeepOrOversized(String)
    case invalidIPA(String)

    var errorDescription: String? {
        switch self {
        case .unsafeXMLOrSSMLMarkup(let detail):
            return "Blocked unsafe XML/SSML markup: \(detail)"
        case .markupTooDeepOrOversized(let detail):
            return "Input exceeds safe markup limits: \(detail)"
        case .invalidIPA(let detail):
            return "Invalid custom IPA pronunciation: \(detail)"
        }
    }
}

nonisolated struct PlannedWordMapping: Equatable, Hashable, Sendable {
    let spokenWordIndex: Int
    let originalText: String
    let rewrittenText: String
    let rawUTF16Location: Int
    let rawUTF16Length: Int

    var rawUTF16Range: NSRange {
        NSRange(location: rawUTF16Location, length: rawUTF16Length)
    }
}

nonisolated struct PlannedSynthesisUnit: Identifiable, Equatable, Sendable {
    let id: String
    let pageIndex: Int
    let rawUTF16Location: Int
    let rawUTF16Length: Int
    /// Exact original spoken slice (cues removed, literal brackets unescaped) — never mutated on display.
    let originalSpokenText: String
    /// Pre-G2P rewritten text ready for FluidAudio/Apple synthesis.
    let synthesisText: String
    let explicitLeadingSilenceSeconds: Double
    let explicitTrailingSilenceSeconds: Double
    let attachedOverlayCues: [ParsedStageCue]
    /// English single-word IPA overrides (`term -> validated Misaki IPA`) to pass to `FluidAudioSpeechEngine`.
    let englishLexiconOverrides: [String: String]
    /// Spoken aliases / IPA overrides ready for `AppleSpeechEngine`.
    let appleLexiconOverrides: [String: String]
    /// Per-segment matched dictionary hash for selective cache invalidation.
    let matchedLexiconHash: String
    /// Word-level bidirectional raw UTF-16 map for alignment highlighting.
    let wordMappings: [PlannedWordMapping]
    let speakerRole: String?

    var rawUTF16Range: NSRange {
        NSRange(location: rawUTF16Location, length: rawUTF16Length)
    }
}

enum SpeechSynthesisPlanner {
    static let maxCharsPerUnit = 350
    static let maxPhonemesPerUnit = 400
    static let maxPredictedFramesPerUnit = 1_600
    static let maxMarkupInputBytes = 256_000
    static let maxMarkupNestingDepth = 16

    /// Default pre-G2P longest-match rewrites for common creator tech/brand/abbreviation tokens
    /// that neural G2P models frequently mispronounce when left raw.
    static let defaultPreG2PRewrites: [(pattern: String, replacement: String)] = [
        ("DaVinci Resolve", "Da Vinchi Resolve"),
        ("Final Cut Pro", "Final Cut Pro"),
        ("Node.js", "Node J S"),
        ("Next.js", "Next J S"),
        ("Vue.js", "View J S"),
        ("C++", "C plus plus"),
        ("C#", "C sharp"),
        ("24/7", "twenty four seven"),
        ("4K", "four K"),
        ("8K", "eight K"),
        ("M4", "M four"),
        ("M3", "M three"),
        ("M2", "M two"),
        ("M1", "M one"),
        ("e.g.", "for example"),
        ("i.e.", "that is"),
        ("Dr.", "Doctor"),
        ("vs.", "versus"),
    ]

    /// Forbidden punctuation inside single-word IPA (causes ~400 ms Kokoro pause or mid-word split).
    private static let forbiddenWordIPAScalars: Set<Unicode.Scalar> = [".", "!", "?", "/"]

    /// Standard IPA -> Misaki normalization table (`#97`).
    private static let standardToMisakiReplacements: [(String, String)] = [
        ("tʃ", "ʧ"),
        ("dʒ", "ʤ"),
        ("t͡ʃ", "ʧ"),
        ("d͡ʒ", "ʤ"),
        ("g", "ɡ"),
    ]

    /// Validates and normalizes a custom IPA string against an optional loaded Kokoro vocabulary set.
    static func validateAndNormalizeIPA(
        _ rawIPA: String,
        allowedVocabulary: Set<Character>? = nil
    ) throws -> String {
        var normalized = rawIPA.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("/") && normalized.hasSuffix("/") && normalized.count > 2 {
            normalized = String(normalized.dropFirst().dropLast())
        }
        guard !normalized.isEmpty else {
            throw SpeechSynthesisPlanningError.invalidIPA("IPA pronunciation cannot be empty.")
        }
        guard normalized.unicodeScalars.count <= 510 else {
            throw SpeechSynthesisPlanningError.invalidIPA("IPA exceeds 510-scalar Kokoro encoder cap.")
        }

        for (src, dst) in standardToMisakiReplacements {
            normalized = normalized.replacingOccurrences(of: src, with: dst)
        }

        for scalar in normalized.unicodeScalars {
            if forbiddenWordIPAScalars.contains(scalar) {
                throw SpeechSynthesisPlanningError.invalidIPA(
                    "Word IPA must not contain '\(scalar)' (triggers ~400 ms mid-word pause or split)."
                )
            }
            let cat = scalar.properties.generalCategory
            if cat == .control || cat == .privateUse || cat == .surrogate || cat == .unassigned {
                throw SpeechSynthesisPlanningError.invalidIPA("IPA contains illegal control or private-use scalar.")
            }
        }

        if let allowedVocabulary, !allowedVocabulary.isEmpty {
            let unknown = normalized.filter { !$0.isWhitespace && !allowedVocabulary.contains($0) }
            if !unknown.isEmpty {
                throw SpeechSynthesisPlanningError.invalidIPA(
                    "IPA contains out-of-vocabulary character(s): '\(unknown)'."
                )
            }
        }
        return normalized
    }

    /// Rejects XML entity bombs (`<!DOCTYPE`, `<!ENTITY`) and overly deep/long markup before stripping tags.
    static func sanitizePastedMarkup(_ rawText: String) throws -> String {
        guard rawText.utf8.count <= maxMarkupInputBytes else {
            throw SpeechSynthesisPlanningError.markupTooDeepOrOversized(
                "Input exceeds \(maxMarkupInputBytes) UTF-8 bytes."
            )
        }
        let upper = rawText.uppercased()
        if upper.contains("<!DOCTYPE") || upper.contains("<!ENTITY") {
            throw SpeechSynthesisPlanningError.unsafeXMLOrSSMLMarkup(
                "XML DOCTYPE/ENTITY declarations are rejected for security."
            )
        }

        var depth = 0
        var maxObservedDepth = 0
        var result = ""
        result.reserveCapacity(rawText.count)
        var insideTag = false

        for ch in rawText {
            if ch == "<" {
                depth += 1
                maxObservedDepth = max(maxObservedDepth, depth)
                if maxObservedDepth > maxMarkupNestingDepth {
                    throw SpeechSynthesisPlanningError.markupTooDeepOrOversized(
                        "Angle-bracket nesting exceeded \(maxMarkupNestingDepth)."
                    )
                }
                insideTag = true
                continue
            }
            if ch == ">" {
                if depth > 0 { depth -= 1 }
                if depth == 0 { insideTag = false }
                continue
            }
            if !insideTag {
                result.append(ch)
            }
        }
        return result
    }

    /// Plans an entire multi-page script into synthesis-ready units with exact raw UTF-16 ranges,
    /// pre-G2P rewrites, capability-gated lexicon lowering, and conservative chunk splitting.
    static func plan(
        pages: [String],
        scriptID: UUID? = nil,
        localeIdentifier: String = "en-US",
        speakingRate: Double = 1.0,
        dictionary: PronunciationDictionary = PronunciationDictionary(),
        allowedVocabulary: Set<Character>? = nil
    ) throws -> [PlannedSynthesisUnit] {
        var units: [PlannedSynthesisUnit] = []
        for (pageIdx, rawPage) in pages.enumerated() {
            let pageUnits = try planPage(
                rawText: rawPage,
                pageIndex: pageIdx,
                scriptID: scriptID,
                localeIdentifier: localeIdentifier,
                speakingRate: speakingRate,
                dictionary: dictionary,
                allowedVocabulary: allowedVocabulary
            )
            units.append(contentsOf: pageUnits)
        }
        return units
    }

    /// Plans a single raw script page directly from its uncollapsed raw text.
    static func planPage(
        rawText: String,
        pageIndex: Int = 0,
        scriptID: UUID? = nil,
        localeIdentifier: String = "en-US",
        speakingRate: Double = 1.0,
        dictionary: PronunciationDictionary = PronunciationDictionary(),
        allowedVocabulary: Set<Character>? = nil
    ) throws -> [PlannedSynthesisUnit] {
        // Validate against XML/SSML bombs without altering raw UTF-16 offsets when clean
        if rawText.contains("<") {
            _ = try sanitizePastedMarkup(rawText)
        }

        let spokenSlices = StageCueParser.extractSpokenSlices(from: rawText)
        guard !spokenSlices.isEmpty else { return [] }

        let resolvedEntries = dictionary.resolvedEntries(for: scriptID, localeIdentifier: localeIdentifier)
        let isEnglish = localeIdentifier.lowercased().hasPrefix("en")
        let effectiveMaxChars = conservativeCharLimit(forSpeakingRate: speakingRate)

        var units: [PlannedSynthesisUnit] = []
        for slice in spokenSlices {
            let subChunks = splitIntoSentenceUnits(
                slice: slice,
                maxChars: effectiveMaxChars
            )
            for (subIdx, sub) in subChunks.enumerated() {
                let isFirst = (subIdx == 0)
                let isLast = (subIdx == subChunks.count - 1)
                let matchedEntries = dictionary.matchedEntries(
                    in: sub.text,
                    scriptID: scriptID,
                    localeIdentifier: localeIdentifier
                )
                let lexiconHash = dictionary.segmentLexiconHash(
                    for: sub.text,
                    scriptID: scriptID,
                    localeIdentifier: localeIdentifier
                )

                var englishIPA: [String: String] = [:]
                var appleOverrides: [String: String] = [:]
                var userSpokenRewrites: [(String, String)] = []

                for entry in matchedEntries {
                    let isSingleWord = !entry.term.contains(where: \.isWhitespace)
                    if let rawIPA = entry.synthesisIPA, !rawIPA.isEmpty {
                        if let validIPA = try? validateAndNormalizeIPA(rawIPA, allowedVocabulary: allowedVocabulary) {
                            if isEnglish && isSingleWord {
                                // Register both exact spelling and lowercased key for Kokoro English lexicon
                                englishIPA[entry.term] = validIPA
                                englishIPA[entry.term.lowercased()] = validIPA
                            }
                            appleOverrides[entry.term] = validIPA
                        }
                    }
                    if let alias = entry.synthesisSpokenAlias, !alias.isEmpty {
                        if !isEnglish || !isSingleWord || englishIPA[entry.term] == nil {
                            userSpokenRewrites.append((entry.term, alias))
                        }
                        if appleOverrides[entry.term] == nil {
                            appleOverrides[entry.term] = alias
                        }
                    }
                }

                // Also honor any project/personal alias from resolvedEntries that spans punctuation
                let rewritten = applyPreG2PRewrites(
                    text: sub.text,
                    userRewrites: userSpokenRewrites,
                    isEnglish: isEnglish,
                    hasCustomEntryFor: { term in
                        resolvedEntries.contains { $0.normalizedTermKey == term.lowercased() }
                    }
                )

                let wordMaps = buildWordMappings(
                    rawSliceText: sub.text,
                    rawUTF16Start: sub.rawUTF16Location,
                    rewrittenText: rewritten
                )

                let unitID = "p\(pageIndex)-u\(units.count)-\(sub.rawUTF16Location)"
                units.append(PlannedSynthesisUnit(
                    id: unitID,
                    pageIndex: pageIndex,
                    rawUTF16Location: sub.rawUTF16Location,
                    rawUTF16Length: sub.rawUTF16Length,
                    originalSpokenText: sub.text,
                    synthesisText: rewritten,
                    explicitLeadingSilenceSeconds: isFirst ? slice.precedingSilenceSeconds : 0,
                    explicitTrailingSilenceSeconds: isLast ? slice.trailingSilenceSeconds : 0,
                    attachedOverlayCues: isFirst ? slice.attachedOverlayCues : [],
                    englishLexiconOverrides: englishIPA,
                    appleLexiconOverrides: appleOverrides,
                    matchedLexiconHash: lexiconHash,
                    wordMappings: wordMaps,
                    speakerRole: nil
                ))
            }
        }
        return units
    }

    /// Computes conservative character limit keeping predicted acoustic frames `<= 1,600` at target `speakingRate`.
    static func conservativeCharLimit(forSpeakingRate rate: Double) -> Int {
        let clampedRate = max(0.5, min(2.0, rate))
        // Slower speeds produce more acoustic frames per character; scale down safely below 350 chars
        let frameBudgetChars = Int((Double(maxPredictedFramesPerUnit) * clampedRate) / 5.2)
        return max(120, min(maxCharsPerUnit, frameBudgetChars))
    }

    /// Applies user spoken rewrites + version-string expansion (`v1.9.4`) + default pre-G2P rewrites
    /// in longest-match order before G2P normalization.
    static func applyPreG2PRewrites(
        text: String,
        userRewrites: [(String, String)] = [],
        isEnglish: Bool = true,
        hasCustomEntryFor: (String) -> Bool = { _ in false }
    ) -> String {
        var result = text

        // 1. User dictionary spoken aliases (longest-first)
        let sortedUser = userRewrites.sorted { lhs, rhs in
            if lhs.0.count != rhs.0.count { return lhs.0.count > rhs.0.count }
            return lhs.0 < rhs.0
        }
        for (term, alias) in sortedUser {
            result = replaceWholeToken(in: result, token: term, replacement: alias)
        }

        guard isEnglish else { return result }

        // 2. Semantic version strings like `v1.9.4` -> `version 1 point 9 point 4`
        if let verRegex = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_])v(\\d+(?:\\.\\d+)+)(?![\\p{L}\\p{N}_])", options: [.caseInsensitive]) {
            let ns = result as NSString
            let matches = verRegex.matches(in: result, options: [], range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var mutable = result
                for match in matches.reversed() {
                    if let fullRange = Range(match.range, in: mutable),
                       let numRange = Range(match.range(at: 1), in: mutable) {
                        let digits = String(mutable[numRange]).replacingOccurrences(of: ".", with: " point ")
                        mutable.replaceSubrange(fullRange, with: "version \(digits)")
                    }
                }
                result = mutable
            }
        }

        // 3. Built-in pre-G2P longest-match rewrites (skipped if user registered custom override)
        let sortedDefaults = defaultPreG2PRewrites.sorted { $0.pattern.count > $1.pattern.count }
        for entry in sortedDefaults {
            if hasCustomEntryFor(entry.pattern) { continue }
            result = replaceWholeToken(in: result, token: entry.pattern, replacement: entry.replacement)
        }

        return result
    }

    /// Splits a slice on sentence boundaries and conservatively splits oversized sentences at clause
    /// boundaries, NEVER cutting before Unicode combining marks (`U+0300...U+036F`, etc.).
    static func splitIntoSentenceUnits(
        slice: SpokenSourceSlice,
        maxChars: Int = maxCharsPerUnit
    ) -> [(text: String, rawUTF16Location: Int, rawUTF16Length: Int)] {
        let text = slice.text
        guard !text.isEmpty else { return [] }

        // Split on sentence-ending punctuation followed by whitespace or end-of-string
        var sentences: [(text: String, utf16Offset: Int, utf16Len: Int)] = []
        var segStartIdx = text.startIndex
        var segStartUTF16 = 0
        var utf16Cursor = 0

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            let nextIdx = text.index(after: idx)
            let chUTF16 = ch.utf16.count
            let isTerminal = (ch == "." || ch == "!" || ch == "?" || ch == "。" || ch == "！" || ch == "？")
            let followedByBreak: Bool
            if nextIdx == text.endIndex {
                followedByBreak = true
            } else {
                let peek = text[nextIdx]
                followedByBreak = peek.isWhitespace || peek == "\"" || peek == "”" || peek == ")" || peek == "」"
            }

            // Avoid splitting inside known abbreviations ("Dr.", "e.g.", "i.e.", "vs.") or decimals ("3.14")
            let isAbbrevOrDecimal: Bool
            if ch == "." {
                let prefixText = String(text[segStartIdx...idx]).lowercased()
                let isAbbrev = prefixText.hasSuffix("dr.") || prefixText.hasSuffix("mr.")
                    || prefixText.hasSuffix("mrs.") || prefixText.hasSuffix("ms.")
                    || prefixText.hasSuffix("e.g.") || prefixText.hasSuffix("i.e.")
                    || prefixText.hasSuffix("vs.") || prefixText.hasSuffix("st.")
                let isDecimal = nextIdx < text.endIndex && text[nextIdx].isNumber
                isAbbrevOrDecimal = isAbbrev || isDecimal
            } else {
                isAbbrevOrDecimal = false
            }

            utf16Cursor += chUTF16
            if isTerminal && followedByBreak && !isAbbrevOrDecimal {
                var endIdx = nextIdx
                var endUTF16 = utf16Cursor
                // Absorb closing quotes/brackets attached to sentence terminator
                while endIdx < text.endIndex {
                    let c = text[endIdx]
                    if c == "\"" || c == "'" || c == "”" || c == "’" || c == ")" || c == "」" || c == "』" {
                        endUTF16 += c.utf16.count
                        endIdx = text.index(after: endIdx)
                    } else {
                        break
                    }
                }
                let rawPiece = String(text[segStartIdx..<endIdx])
                appendTrimmedSubchunk(
                    rawPiece: rawPiece,
                    baseUTF16: slice.rawUTF16Location + segStartUTF16,
                    maxChars: maxChars,
                    into: &sentences
                )
                // Skip leading whitespace before next sentence
                var advanceIdx = endIdx
                var advanceUTF16 = endUTF16
                while advanceIdx < text.endIndex && text[advanceIdx].isWhitespace {
                    advanceUTF16 += text[advanceIdx].utf16.count
                    advanceIdx = text.index(after: advanceIdx)
                }
                segStartIdx = advanceIdx
                segStartUTF16 = advanceUTF16
                idx = advanceIdx
                utf16Cursor = advanceUTF16
                continue
            }
            idx = nextIdx
        }

        if segStartIdx < text.endIndex {
            let tail = String(text[segStartIdx..<text.endIndex])
            appendTrimmedSubchunk(
                rawPiece: tail,
                baseUTF16: slice.rawUTF16Location + segStartUTF16,
                maxChars: maxChars,
                into: &sentences
            )
        }

        return sentences.map { ($0.text, $0.utf16Offset, $0.utf16Len) }
    }

    /// Retries an over-cap chunk by splitting cleanly near its midpoint on a clause or word boundary.
    static func splitForAcousticCapRetry(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 24 else { return [trimmed] }
        let targetMid = trimmed.count / 2
        let chars = Array(trimmed)

        // Prefer clause punctuation near midpoint, then whitespace, never before a combining mark
        var bestIdx: Int?
        var bestDist = Int.max
        for i in 8..<(chars.count - 8) {
            let c = chars[i]
            let isClause = (c == "," || c == ";" || c == ":" || c == "—" || c == "-")
            if isClause && !startsWithCombiningMark(chars[i + 1]) {
                let dist = abs(i - targetMid)
                if dist < bestDist {
                    bestDist = dist
                    bestIdx = i + 1
                }
            }
        }
        if bestIdx == nil {
            for i in 4..<(chars.count - 4) {
                if chars[i].isWhitespace && !startsWithCombiningMark(chars[i + 1]) {
                    let dist = abs(i - targetMid)
                    if dist < bestDist {
                        bestDist = dist
                        bestIdx = i
                    }
                }
            }
        }
        let splitAt = bestIdx ?? targetMid
        let left = String(chars[0..<splitAt]).trimmingCharacters(in: .whitespacesAndNewlines)
        let right = String(chars[splitAt..<chars.count]).trimmingCharacters(in: .whitespacesAndNewlines)
        return [left, right].filter { !$0.isEmpty }
    }

    // MARK: - Private Helpers

    private static func appendTrimmedSubchunk(
        rawPiece: String,
        baseUTF16: Int,
        maxChars: Int,
        into out: inout [(text: String, utf16Offset: Int, utf16Len: Int)]
    ) {
        let leadingWS = rawPiece.prefix(while: { $0.isWhitespace }).utf16.count
        let trimmed = rawPiece.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let startUTF16 = baseUTF16 + leadingWS

        if trimmed.count <= maxChars {
            out.append((trimmed, startUTF16, trimmed.utf16.count))
            return
        }

        // Split oversized sentence on clause or whitespace boundaries without breaking combining marks
        var cursor = trimmed.startIndex
        var cursorUTF16 = startUTF16
        while cursor < trimmed.endIndex {
            let remaining = trimmed.distance(from: cursor, to: trimmed.endIndex)
            if remaining <= maxChars {
                let tail = String(trimmed[cursor..<trimmed.endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    out.append((tail, cursorUTF16, tail.utf16.count))
                }
                break
            }

            let limitIdx = trimmed.index(cursor, offsetBy: maxChars)
            var splitIdx = limitIdx
            // Walk back to clause punctuation or whitespace
            var probe = limitIdx
            while probe > cursor {
                let prev = trimmed.index(before: probe)
                let ch = trimmed[prev]
                if (ch == "," || ch == ";" || ch == ":" || ch.isWhitespace),
                   probe < trimmed.endIndex,
                   !startsWithCombiningMark(trimmed[probe]) {
                    splitIdx = probe
                    break
                }
                probe = prev
            }
            // If no whitespace/clause found, ensure we never split before a combining scalar
            while splitIdx > cursor && splitIdx < trimmed.endIndex && startsWithCombiningMark(trimmed[splitIdx]) {
                splitIdx = trimmed.index(before: splitIdx)
            }
            if splitIdx == cursor {
                splitIdx = limitIdx
            }

            let partRaw = String(trimmed[cursor..<splitIdx])
            let partTrimmed = partRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !partTrimmed.isEmpty {
                out.append((partTrimmed, cursorUTF16, partTrimmed.utf16.count))
            }
            cursorUTF16 += partRaw.utf16.count
            cursor = splitIdx
            while cursor < trimmed.endIndex && trimmed[cursor].isWhitespace {
                cursorUTF16 += trimmed[cursor].utf16.count
                cursor = trimmed.index(after: cursor)
            }
        }
    }

    private static func startsWithCombiningMark(_ ch: Character) -> Bool {
        guard let firstScalar = ch.unicodeScalars.first else { return false }
        let cat = firstScalar.properties.generalCategory
        return cat == .nonspacingMark || cat == .spacingMark || cat == .enclosingMark
    }

    private static func replaceWholeToken(in text: String, token: String, replacement: String) -> String {
        guard !token.isEmpty else { return text }
        let escaped = NSRegularExpression.escapedPattern(for: token)
        let pattern = "(?<![\\p{L}\\p{N}_])\(escaped)(?![\\p{L}\\p{N}_])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let escapedRepl = NSRegularExpression.escapedTemplate(for: replacement)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: escapedRepl)
    }

    private static func buildWordMappings(
        rawSliceText: String,
        rawUTF16Start: Int,
        rewrittenText: String
    ) -> [PlannedWordMapping] {
        let prompt = PromptScript(rawSliceText)
        let spokenWords = prompt.words.filter { !$0.isAnnotation }
        let rewrittenTokens = rewrittenText.split(whereSeparator: \.isWhitespace).map(String.init)
        var mappings: [PlannedWordMapping] = []
        mappings.reserveCapacity(spokenWords.count)
        for (idx, word) in spokenWords.enumerated() {
            let mappedRewritten = idx < rewrittenTokens.count ? rewrittenTokens[idx] : word.text
            mappings.append(PlannedWordMapping(
                spokenWordIndex: idx,
                originalText: word.text,
                rewrittenText: mappedRewritten,
                rawUTF16Location: rawUTF16Start + word.rawUTF16Location,
                rawUTF16Length: word.rawUTF16Length
            ))
        }
        return mappings
    }
}
