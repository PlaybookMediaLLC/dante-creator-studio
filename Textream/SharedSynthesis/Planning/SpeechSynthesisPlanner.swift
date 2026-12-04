//
//  SpeechSynthesisPlanner.swift
//  Dante for Creators
//
//  Deterministic script-to-synthesis planner (`#97`):
//  - Slices spoken text strictly from raw source via `StageCueParser` (never `PromptScript.text`),
//    preserving exact per-word `rawUTF16Range` even across `\[literal\]` escapes and inline cues.
//  - Runs single-pass longest-match pre-G2P rewrites (so earlier user aliases are never re-matched
//    by built-in rules) before FluidAudio normalization & chunking.
//  - Rejects `<!DOCTYPE` / `<!ENTITY` XML bombs, tracks real XML/HTML tag syntax (never false-
//    positiving on benign `<` math comparisons!), and strips detected tags from `synthesisText`
//    while preserving editor raw UTF-16 ranges.
//  - Validates custom IPA by Unicode scalar against loaded Kokoro vocabulary (supporting combining
//    marks like French `ɑ̃`, normalizing standard IPA -> Misaki, forbidding `.`, `!`, `?`, `/`).
//  - Splits sentences with word-boundary-safe abbreviation checks (never merging `-st.` / `-ms.`
//    words like `"best."` or `"items."`) and combining-mark-safe conservative chunk limits.
//

import CryptoKit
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
    /// Pre-G2P rewritten & markup-stripped text ready for FluidAudio/Apple synthesis.
    let synthesisText: String
    let explicitLeadingSilenceSeconds: Double
    let explicitTrailingSilenceSeconds: Double
    let attachedOverlayCues: [ParsedStageCue]
    /// English single-word IPA overrides (`term -> validated Misaki IPA`) to pass to `FluidAudioSpeechEngine`.
    let englishLexiconOverrides: [String: String]
    /// Spoken aliases (preferred) or IPA overrides ready for `AppleSpeechEngine`.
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

nonisolated enum SpeechSynthesisPlanner {
    static let maxCharsPerUnit = 350
    static let maxPhonemesPerUnit = 400
    static let maxPredictedFramesPerUnit = 1_600
    static let maxMarkupInputBytes = 256_000
    static let maxMarkupNestingDepth = 16
    /// Disjoint synthetic page index used for an active A/B Hook Variant so body pages remain `0..<pages.count`.
    static let activeHookPageIndex = -1

    private static let versionRegex = try? NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{N}_])v(\\d+(?:\\.\\d+)+)(?![\\p{L}\\p{N}_])",
        options: [.caseInsensitive]
    )
    private static let xmlTagRegex = try? NSRegularExpression(
        pattern: "<(/?)([A-Za-z][A-Za-z0-9:_-]*)(?:\\s[^<>]*)?(/?)>",
        options: []
    )
    private static let knownAbbreviations: Set<String> = [
        "dr.", "mr.", "mrs.", "ms.", "st.", "vs.", "e.g.", "i.e.", "approx.", "etc.",
    ]

    /// Default pre-G2P longest-match rewrites for common creator tech/brand/abbreviation tokens.
    static let defaultPreG2PRewrites: [(pattern: String, replacement: String)] = [
        ("DaVinci Resolve", "Da Vinchi Resolve"),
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

    private static let defaultPreG2PLowerKeys: Set<String> = Set(
        defaultPreG2PRewrites.map { $0.pattern.lowercased() }
    )

    private nonisolated struct CompiledPreG2PProgram: Sendable {
        let lookupByLower: [String: String]
        let regex: NSRegularExpression?
        let isEnglish: Bool

        static let defaultEnglish: CompiledPreG2PProgram = build(
            rules: SpeechSynthesisPlanner.defaultPreG2PRewrites,
            isEnglish: true
        )

        static func compile(
            userRewrites: [(String, String)],
            isEnglish: Bool,
            hasCustomEntryFor: (String) -> Bool
        ) -> CompiledPreG2PProgram {
            if isEnglish && userRewrites.isEmpty && !SpeechSynthesisPlanner.defaultPreG2PLowerKeys.contains(where: hasCustomEntryFor) {
                return defaultEnglish
            }
            var combined: [(pattern: String, replacement: String)] = []
            combined.reserveCapacity(userRewrites.count + (isEnglish ? SpeechSynthesisPlanner.defaultPreG2PRewrites.count : 0))
            combined.append(contentsOf: userRewrites.map { ($0.0, $0.1) })
            if isEnglish {
                for entry in SpeechSynthesisPlanner.defaultPreG2PRewrites where !hasCustomEntryFor(entry.pattern) {
                    combined.append(entry)
                }
            }
            return build(rules: combined, isEnglish: isEnglish)
        }

        private static func build(
            rules: [(pattern: String, replacement: String)],
            isEnglish: Bool
        ) -> CompiledPreG2PProgram {
            let sortedRules = rules
                .filter { !$0.pattern.isEmpty }
                .sorted { lhs, rhs in
                    if lhs.pattern.count != rhs.pattern.count { return lhs.pattern.count > rhs.pattern.count }
                    return lhs.pattern < rhs.pattern
                }

            var lookupByLower: [String: String] = [:]
            var alternationParts: [String] = []
            lookupByLower.reserveCapacity(sortedRules.count)
            alternationParts.reserveCapacity(sortedRules.count)

            for rule in sortedRules {
                let key = rule.pattern.lowercased()
                if lookupByLower[key] == nil {
                    lookupByLower[key] = rule.replacement
                    alternationParts.append(NSRegularExpression.escapedPattern(for: rule.pattern))
                }
            }

            let compiledRegex: NSRegularExpression?
            if !alternationParts.isEmpty {
                let alternation = "(?<![\\p{L}\\p{N}_])(?:\(alternationParts.joined(separator: "|")))(?![\\p{L}\\p{N}_])"
                compiledRegex = try? NSRegularExpression(pattern: alternation, options: [.caseInsensitive])
            } else {
                compiledRegex = nil
            }
            return CompiledPreG2PProgram(lookupByLower: lookupByLower, regex: compiledRegex, isEnglish: isEnglish)
        }

        func apply(to text: String) -> String {
            var result = text
            if let regex {
                let ns = result as NSString
                let matches = regex.matches(in: result, options: [], range: NSRange(location: 0, length: ns.length))
                if !matches.isEmpty {
                    var mutable = result
                    for match in matches.reversed() {
                        if let swiftRange = Range(match.range, in: mutable) {
                            let matchedLower = mutable[swiftRange].lowercased()
                            if let repl = lookupByLower[matchedLower] {
                                mutable.replaceSubrange(swiftRange, with: repl)
                            }
                        }
                    }
                    result = mutable
                }
            }

            guard isEnglish else { return result }
            let ns = result as NSString
            let matches = SpeechSynthesisPlanner.versionRegex?.matches(
                in: result,
                options: [],
                range: NSRange(location: 0, length: ns.length)
            ) ?? []
            if !matches.isEmpty {
                var mutable = result
                for match in matches.reversed() {
                    if let fullRange = Range(match.range, in: mutable),
                       let numRange = Range(match.range(at: 1), in: mutable)
                    {
                        let digits = String(mutable[numRange]).replacingOccurrences(of: ".", with: " point ")
                        mutable.replaceSubrange(fullRange, with: "version \(digits)")
                    }
                }
                result = mutable
            }
            return result
        }
    }

    private static let forbiddenWordIPAScalars: Set<Unicode.Scalar> = [".", "!", "?", "/"]

    private static let standardToMisakiReplacements: [(String, String)] = [
        ("tʃ", "ʧ"),
        ("dʒ", "ʤ"),
        ("t͡ʃ", "ʧ"),
        ("d͡ʒ", "ʤ"),
        ("g", "ɡ"),
    ]

    /// Validates and normalizes a custom IPA string against an optional loaded Kokoro vocabulary set.
    /// Validates at the Unicode scalar level so combining-mark IPA (e.g. nasalized `ɑ̃`) matches scalar vocabularies.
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
            let allowedScalars = Set(allowedVocabulary.flatMap(\.unicodeScalars))
            let unknown = normalized.unicodeScalars.filter { scalar in
                !CharacterSet.whitespacesAndNewlines.contains(scalar) && !allowedScalars.contains(scalar)
            }
            if !unknown.isEmpty {
                var bad = ""
                bad.unicodeScalars.append(contentsOf: unknown)
                throw SpeechSynthesisPlanningError.invalidIPA(
                    "IPA contains out-of-vocabulary character(s): '\(bad)'."
                )
            }
        }
        return normalized
    }

    /// Rejects XML entity bombs (`<!DOCTYPE`, `<!ENTITY`) and excessively nested XML/HTML tags,
    /// then strips valid XML/HTML tags while preserving benign `<` math comparisons (`x < 5`).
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

        let ns = rawText as NSString
        let matches = xmlTagRegex?.matches(in: rawText, options: [], range: NSRange(location: 0, length: ns.length)) ?? []
        guard !matches.isEmpty else {
            return rawText
        }

        var depth = 0
        var maxObservedDepth = 0
        for match in matches {
            let isClosing = match.range(at: 1).length > 0
            let isSelfClosing = match.range(at: 3).length > 0
            if isSelfClosing {
                maxObservedDepth = max(maxObservedDepth, depth + 1)
            } else if isClosing {
                depth = max(0, depth - 1)
            } else {
                depth += 1
                maxObservedDepth = max(maxObservedDepth, depth)
            }
            if maxObservedDepth > maxMarkupNestingDepth {
                throw SpeechSynthesisPlanningError.markupTooDeepOrOversized(
                    "XML/SSML tag nesting exceeded \(maxMarkupNestingDepth)."
                )
            }
        }

        var stripped = ""
        stripped.reserveCapacity(rawText.count)
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                stripped.append(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            stripped.append(ns.substring(with: NSRange(location: cursor, length: ns.length - cursor)))
        }
        return stripped
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Extracts spoken slices using `StageCueParser` while excising full-line ATX `# Chapter Heading`
    /// lines (outside multiline stage cues) and stripping balanced `**bold**` delimiters inside word
    /// tokens without splitting `un**believ**able` or detaching `**bold**.` (`COR-3`, `SIMP-4`).
    static func extractSpokenSlicesStrippingMarkup(from rawText: String) -> [SpokenSourceSlice] {
        guard rawText.contains("#") || rawText.contains("**") else {
            return StageCueParser.extractSpokenSlices(from: rawText)
        }

        let tokens = PromptMarkupParser.editorHighlightTokens(in: rawText)
        guard !tokens.isEmpty else {
            return StageCueParser.extractSpokenSlices(from: rawText)
        }

        let bracketStructure = StageCueParser.scanBracketStructure(in: rawText)
        let stageCueRanges = bracketStructure.stageCueUTF16Ranges.sorted { $0.location < $1.location }
        func isFullyInsideStageCue(_ range: NSRange) -> Bool {
            guard !stageCueRanges.isEmpty else { return false }
            let tokStart = range.location
            let tokEnd = range.location + range.length
            var lo = 0
            var hi = stageCueRanges.count - 1
            var candidate = -1
            while lo <= hi {
                let mid = (lo + hi) >> 1
                if stageCueRanges[mid].location <= tokStart {
                    candidate = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            guard candidate >= 0 else { return false }
            let cue = stageCueRanges[candidate]
            return cue.location <= tokStart && tokEnd <= (cue.location + cue.length)
        }

        var headingRanges: [NSRange] = []
        var boldDelimiterRanges: [NSRange] = []
        for token in tokens {
            guard token.nsRange.length > 0, !isFullyInsideStageCue(token.nsRange) else { continue }
            switch token.kind {
            case .headingPrefix, .headingContent:
                headingRanges.append(token.nsRange)
            case .emphasisDelimiter:
                boldDelimiterRanges.append(token.nsRange)
            case .emphasisContent, .lockedDelimiter, .lockedContent:
                break
            }
        }

        // Mask excised ATX heading lines with equal-length ASCII spaces so all raw UTF-16 coordinates remain exact!
        let workingText: String
        if !headingRanges.isEmpty {
            var utf16 = Array(rawText.utf16)
            let total = utf16.count
            for r in headingRanges {
                let lo = max(0, min(total, r.location))
                let hi = max(lo, min(total, r.location + r.length))
                for idx in lo..<hi {
                    utf16[idx] = 0x20
                }
            }
            workingText = String(decoding: utf16, as: UTF16.self)
        } else {
            workingText = rawText
        }

        let baseSlices = StageCueParser.extractSpokenSlices(from: workingText)
        guard !boldDelimiterRanges.isEmpty, !baseSlices.isEmpty else {
            return baseSlices
        }

        boldDelimiterRanges.sort { $0.location < $1.location }
        let rawUTF16 = Array(rawText.utf16)
        let rawTotal = rawUTF16.count

        func isBoldDelimiterUTF16(_ offset: Int) -> Bool {
            var lo = 0
            var hi = boldDelimiterRanges.count - 1
            while lo <= hi {
                let mid = (lo + hi) >> 1
                let r = boldDelimiterRanges[mid]
                if offset < r.location {
                    hi = mid - 1
                } else if offset >= r.location + r.length {
                    lo = mid + 1
                } else {
                    return true
                }
            }
            return false
        }

        func overlapsAnyBoldDelimiter(start: Int, end: Int) -> Bool {
            var lo = 0
            var hi = boldDelimiterRanges.count - 1
            var firstCandidate = boldDelimiterRanges.count
            while lo <= hi {
                let mid = (lo + hi) >> 1
                let r = boldDelimiterRanges[mid]
                if r.location + r.length > start {
                    firstCandidate = mid
                    hi = mid - 1
                } else {
                    lo = mid + 1
                }
            }
            return firstCandidate < boldDelimiterRanges.count && boldDelimiterRanges[firstCandidate].location < end
        }

        var cleanedSlices: [SpokenSourceSlice] = []
        cleanedSlices.reserveCapacity(baseSlices.count)

        for slice in baseSlices {
            if slice.rawWordSpans.isEmpty {
                cleanedSlices.append(slice)
                continue
            }

            var cleanedSpans: [SpokenWordRawSpan] = []
            cleanedSpans.reserveCapacity(slice.rawWordSpans.count)

            for span in slice.rawWordSpans {
                let spanStart = max(0, min(rawTotal, span.rawUTF16Location))
                let spanEnd = max(spanStart, min(rawTotal, span.rawUTF16Location + span.rawUTF16Length))
                guard spanEnd > spanStart else { continue }

                // Fast path: O(log B) check whether any bold delimiter overlaps this word span
                guard overlapsAnyBoldDelimiter(start: spanStart, end: spanEnd) else {
                    cleanedSpans.append(span)
                    continue
                }

                // Strip matched `**` delimiter offsets inside the word without splitting it,
                // preserving `\[`/`\]` unescaping and narrowing leading/trailing `**` off the highlight span.
                var keptUTF16: [UInt16] = []
                keptUTF16.reserveCapacity(spanEnd - spanStart)
                var narrowedStart: Int?
                var narrowedEnd = spanStart
                var i = spanStart
                while i < spanEnd {
                    if isBoldDelimiterUTF16(i) {
                        i += 1
                        continue
                    }
                    // Preserve escaped literal brackets `\[` / `\]`
                    if rawUTF16[i] == 0x5C, i + 1 < spanEnd, !isBoldDelimiterUTF16(i + 1),
                       (rawUTF16[i + 1] == 0x5B || rawUTF16[i + 1] == 0x5D)
                    {
                        if narrowedStart == nil { narrowedStart = i }
                        keptUTF16.append(rawUTF16[i + 1])
                        narrowedEnd = i + 2
                        i += 2
                        continue
                    }
                    if narrowedStart == nil { narrowedStart = i }
                    keptUTF16.append(rawUTF16[i])
                    narrowedEnd = i + 1
                    i += 1
                }

                guard let finalStart = narrowedStart, !keptUTF16.isEmpty else { continue }
                let cleanedText = String(decoding: keptUTF16, as: UTF16.self)
                guard !cleanedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                cleanedSpans.append(
                    SpokenWordRawSpan(
                        text: cleanedText,
                        rawUTF16Location: finalStart,
                        rawUTF16Length: max(1, narrowedEnd - finalStart)
                    )
                )
            }

            if let first = cleanedSpans.first, let last = cleanedSpans.last {
                let sStart = first.rawUTF16Location
                let sEnd = last.rawUTF16Location + last.rawUTF16Length
                cleanedSlices.append(
                    SpokenSourceSlice(
                        rawUTF16Location: sStart,
                        rawUTF16Length: max(0, sEnd - sStart),
                        text: cleanedSpans.map(\.text).joined(separator: " "),
                        rawWordSpans: cleanedSpans,
                        precedingSilenceSeconds: slice.precedingSilenceSeconds,
                        trailingSilenceSeconds: slice.trailingSilenceSeconds,
                        attachedOverlayCues: slice.attachedOverlayCues
                    )
                )
            } else if slice.precedingSilenceSeconds > 0 || slice.trailingSilenceSeconds > 0 {
                cleanedSlices.append(
                    SpokenSourceSlice(
                        rawUTF16Location: slice.rawUTF16Location,
                        rawUTF16Length: slice.rawUTF16Length,
                        text: "",
                        rawWordSpans: [],
                        precedingSilenceSeconds: slice.precedingSilenceSeconds,
                        trailingSilenceSeconds: slice.trailingSilenceSeconds,
                        attachedOverlayCues: slice.attachedOverlayCues
                    )
                )
            }
        }
        return cleanedSlices
    }

    static func plan(
        pages: [String],
        scriptID: UUID? = nil,
        localeIdentifier: String = "en-US",
        speakingRate: Double = 1.0,
        dictionary: PronunciationDictionary = PronunciationDictionary(),
        allowedVocabulary: Set<Character>? = nil,
        activeHook: String? = nil
    ) throws -> [PlannedSynthesisUnit] {
        var units: [PlannedSynthesisUnit] = []
        if let activeHook, !activeHook.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let hookUnits = try planPage(
                rawText: activeHook,
                pageIndex: activeHookPageIndex,
                scriptID: scriptID,
                localeIdentifier: localeIdentifier,
                speakingRate: speakingRate,
                dictionary: dictionary,
                allowedVocabulary: allowedVocabulary
            )
            units.append(contentsOf: hookUnits)
        }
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
        allowedVocabulary: Set<Character>? = nil,
        baseUTF16Offset: Int = 0
    ) throws -> [PlannedSynthesisUnit] {
        if rawText.contains("<") {
            _ = try sanitizePastedMarkup(rawText)
        }

        let spokenSlices = extractSpokenSlicesStrippingMarkup(from: rawText)
        guard !spokenSlices.isEmpty else { return [] }

        let resolvedEntries = dictionary.resolvedEntries(for: scriptID, localeIdentifier: localeIdentifier)
        let resolvedTermKeys = Set(resolvedEntries.map(\.normalizedTermKey))
        let isEnglish = localeIdentifier.lowercased().hasPrefix("en")
        let effectiveMaxChars = conservativeCharLimit(forSpeakingRate: speakingRate)

        var units: [PlannedSynthesisUnit] = []
        for slice in spokenSlices {
            // Silence-only slide (e.g. `[demo 15s]`)
            if slice.text.isEmpty && (slice.precedingSilenceSeconds > 0 || slice.trailingSilenceSeconds > 0) {
                units.append(PlannedSynthesisUnit(
                    id: "p\(pageIndex)-silence-\(units.count)-\(baseUTF16Offset + slice.rawUTF16Location)",
                    pageIndex: pageIndex,
                    rawUTF16Location: baseUTF16Offset + slice.rawUTF16Location,
                    rawUTF16Length: slice.rawUTF16Length,
                    originalSpokenText: "",
                    synthesisText: "",
                    explicitLeadingSilenceSeconds: slice.precedingSilenceSeconds,
                    explicitTrailingSilenceSeconds: slice.trailingSilenceSeconds,
                    attachedOverlayCues: slice.attachedOverlayCues,
                    englishLexiconOverrides: [:],
                    appleLexiconOverrides: [:],
                    matchedLexiconHash: "none",
                    wordMappings: [],
                    speakerRole: nil
                ))
                continue
            }

            let subChunks = splitWordSpansIntoSentenceUnits(
                slice: slice,
                maxChars: effectiveMaxChars
            )
            for (subIdx, sub) in subChunks.enumerated() {
                let isFirst = (subIdx == 0)
                let isLast = (subIdx == subChunks.count - 1)
                let cleanedForSpeech = sub.text.contains("<")
                    ? (try sanitizePastedMarkup(sub.text))
                    : sub.text
                guard !cleanedForSpeech.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }

                let matchedEntries: [PronunciationEntry] = resolvedEntries.isEmpty
                    ? []
                    : resolvedEntries.filter { entry in
                        PronunciationDictionary.containsWholeTerm(entry.term, in: cleanedForSpeech)
                    }
                let lexiconHash = Self.hashMatchedLexiconEntries(matchedEntries)

                var englishIPA: [String: String] = [:]
                var appleOverrides: [String: String] = [:]
                var userSpokenRewrites: [(String, String)] = []

                for entry in matchedEntries {
                    let isSingleWord = !entry.term.contains(where: \.isWhitespace)
                    if let rawIPA = entry.synthesisIPA, !rawIPA.isEmpty {
                        if let validIPA = try? validateAndNormalizeIPA(rawIPA, allowedVocabulary: allowedVocabulary) {
                            if isEnglish && isSingleWord {
                                englishIPA[entry.term] = validIPA
                                englishIPA[entry.term.lowercased()] = validIPA
                            }
                            if entry.synthesisSpokenAlias == nil {
                                appleOverrides[entry.term] = validIPA
                            }
                        }
                    }
                    if let alias = entry.synthesisSpokenAlias, !alias.isEmpty {
                        if !isEnglish || !isSingleWord || englishIPA[entry.term] == nil {
                            userSpokenRewrites.append((entry.term, alias))
                        } else {
                            // Kokoro uses `englishIPA`, while Apple fallback receives spoken alias once without double expansion (`M-8`)
                            appleOverrides[entry.term] = alias
                        }
                    }
                }

                let rewriteProgram = CompiledPreG2PProgram.compile(
                    userRewrites: userSpokenRewrites,
                    isEnglish: isEnglish,
                    hasCustomEntryFor: { resolvedTermKeys.contains($0.lowercased()) }
                )
                let rewritten = rewriteProgram.apply(to: cleanedForSpeech)
                let wordMaps = buildWordMappings(
                    rawWordSpans: sub.wordSpans,
                    baseUTF16Offset: baseUTF16Offset,
                    program: rewriteProgram
                )

                let unitID = "p\(pageIndex)-u\(units.count)-\(baseUTF16Offset + sub.rawUTF16Location)"
                units.append(PlannedSynthesisUnit(
                    id: unitID,
                    pageIndex: pageIndex,
                    rawUTF16Location: baseUTF16Offset + sub.rawUTF16Location,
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

    static func conservativeCharLimit(forSpeakingRate rate: Double) -> Int {
        let clampedRate = max(0.5, min(2.0, rate))
        let frameBudgetChars = Int((Double(maxPredictedFramesPerUnit) * clampedRate) / 5.2)
        return max(120, min(maxCharsPerUnit, frameBudgetChars))
    }

    /// Single-pass longest-match pre-G2P rewrite so outputs of user aliases are NEVER
    /// unexpectedly re-matched by later built-in rewrite rules.
    static func applyPreG2PRewrites(
        text: String,
        userRewrites: [(String, String)] = [],
        isEnglish: Bool = true,
        hasCustomEntryFor: (String) -> Bool = { _ in false }
    ) -> String {
        let program = CompiledPreG2PProgram.compile(
            userRewrites: userRewrites,
            isEnglish: isEnglish,
            hasCustomEntryFor: hasCustomEntryFor
        )
        return program.apply(to: text)
    }

    private static func hashMatchedLexiconEntries(_ matched: [PronunciationEntry]) -> String {
        guard !matched.isEmpty else { return "none" }
        let canonical = matched
            .sorted { $0.normalizedTermKey < $1.normalizedTermKey }
            .map { e in
                [
                    e.normalizedTermKey,
                    e.synthesisSpokenAlias ?? "",
                    e.synthesisIPA ?? "",
                    (e.mandarinPinyin ?? []).joined(separator: ","),
                    (e.mandarinBopomofo ?? []).joined(separator: ","),
                ].joined(separator: "|")
            }
            .joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Splits a `SpokenSourceSlice` on sentence boundaries using its raw-anchored `rawWordSpans`
    /// so every resulting unit carries exact raw UTF-16 coordinates (immune to `\[` escapes & inline cues).
    static func splitIntoSentenceUnits(
        slice: SpokenSourceSlice,
        maxChars: Int = maxCharsPerUnit
    ) -> [(text: String, rawUTF16Location: Int, rawUTF16Length: Int)] {
        splitWordSpansIntoSentenceUnits(slice: slice, maxChars: maxChars).map {
            ($0.text, $0.rawUTF16Location, $0.rawUTF16Length)
        }
    }

    static func splitWordSpansIntoSentenceUnits(
        slice: SpokenSourceSlice,
        maxChars: Int = maxCharsPerUnit
    ) -> [(text: String, rawUTF16Location: Int, rawUTF16Length: Int, wordSpans: [SpokenWordRawSpan])] {
        let spans = slice.rawWordSpans
        guard !spans.isEmpty else { return [] }

        var sentenceGroups: [[SpokenWordRawSpan]] = []
        var current: [SpokenWordRawSpan] = []

        for span in spans {
            current.append(span)
            if isSentenceEndingWord(span.text) {
                sentenceGroups.append(current)
                current = []
            }
        }
        if !current.isEmpty {
            sentenceGroups.append(current)
        }

        var result: [(text: String, rawUTF16Location: Int, rawUTF16Length: Int, wordSpans: [SpokenWordRawSpan])] = []
        for group in sentenceGroups {
            appendBoundedWordGroup(group, maxChars: maxChars, into: &result)
        }
        return result
    }

    /// Checks whether a standalone word token ends a sentence (with strict whole-word abbreviation check
    /// so ordinary English words like `"best."`, `"first."`, `"items."`, `"systems."` ALWAYS split!).
    static func isSentenceEndingWord(_ token: String) -> Bool {
        let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "»", "」", "』"]
        var trimmed = token
        while let last = trimmed.last, closers.contains(last) {
            trimmed.removeLast()
        }
        guard let last = trimmed.last else { return false }
        guard last == "." || last == "!" || last == "?" || last == "。" || last == "！" || last == "？" else {
            return false
        }
        if last == "." {
            let lower = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’([")).lowercased()
            if knownAbbreviations.contains(lower) {
                return false
            }
            // Ellipsis or initials like "U.S." stay within sentence only when single-letter initial
            if lower.count == 2 && lower.first?.isLetter == true {
                return false
            }
        }
        return true
    }

    /// Retries an over-cap chunk by splitting cleanly near its midpoint on a clause or word boundary,
    /// NEVER cutting before a Unicode combining mark even on fallback indices.
    static func splitForAcousticCapRetry(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 24 else { return [trimmed] }
        let targetMid = trimmed.count / 2
        let scalars = Array(trimmed.unicodeScalars)

        var bestIdx: Int?
        var bestDist = Int.max
        for i in 8..<(scalars.count - 8) {
            let s = scalars[i]
            let isClause = (s == "," || s == ";" || s == ":" || s == "—" || s == "-")
            if isClause && !isCombiningScalar(scalars[i + 1]) {
                let dist = abs(i - targetMid)
                if dist < bestDist {
                    bestDist = dist
                    bestIdx = i + 1
                }
            }
        }
        if bestIdx == nil {
            for i in 4..<(scalars.count - 4) {
                if CharacterSet.whitespacesAndNewlines.contains(scalars[i]) && !isCombiningScalar(scalars[i + 1]) {
                    let dist = abs(i - targetMid)
                    if dist < bestDist {
                        bestDist = dist
                        bestIdx = i
                    }
                }
            }
        }
        var splitAt = bestIdx ?? min(scalars.count - 1, max(1, scalars.count / 2))
        while splitAt > 1 && splitAt < scalars.count && isCombiningScalar(scalars[splitAt]) {
            splitAt -= 1
        }
        var left = ""
        left.unicodeScalars.append(contentsOf: scalars[0..<splitAt])
        var right = ""
        right.unicodeScalars.append(contentsOf: scalars[splitAt..<scalars.count])
        return [
            left.trimmingCharacters(in: .whitespacesAndNewlines),
            right.trimmingCharacters(in: .whitespacesAndNewlines),
        ].filter { !$0.isEmpty }
    }

    // MARK: - Private Helpers

    private static func appendBoundedWordGroup(
        _ group: [SpokenWordRawSpan],
        maxChars: Int,
        into out: inout [(text: String, rawUTF16Location: Int, rawUTF16Length: Int, wordSpans: [SpokenWordRawSpan])]
    ) {
        guard !group.isEmpty else { return }
        let fullText = group.map(\.text).joined(separator: " ")
        if fullText.count <= maxChars {
            let start = group.first!.rawUTF16Location
            let end = group.last!.rawUTF16Location + group.last!.rawUTF16Length
            out.append((fullText, start, max(0, end - start), group))
            return
        }

        // Partition words into conservative chunks <= maxChars (preferring clause breaks)
        var bucket: [SpokenWordRawSpan] = []
        var bucketChars = 0
        for span in group {
            let added = (bucket.isEmpty ? 0 : 1) + span.text.count
            if !bucket.isEmpty && bucketChars + added > maxChars {
                let txt = bucket.map(\.text).joined(separator: " ")
                let s0 = bucket.first!.rawUTF16Location
                let s1 = bucket.last!.rawUTF16Location + bucket.last!.rawUTF16Length
                out.append((txt, s0, max(0, s1 - s0), bucket))
                bucket = [span]
                bucketChars = span.text.count
            } else {
                bucket.append(span)
                bucketChars += added
            }
        }
        if !bucket.isEmpty {
            let txt = bucket.map(\.text).joined(separator: " ")
            let s0 = bucket.first!.rawUTF16Location
            let s1 = bucket.last!.rawUTF16Location + bucket.last!.rawUTF16Length
            out.append((txt, s0, max(0, s1 - s0), bucket))
        }
    }

    private static func isCombiningScalar(_ scalar: Unicode.Scalar) -> Bool {
        let cat = scalar.properties.generalCategory
        return cat == .nonspacingMark || cat == .spacingMark || cat == .enclosingMark
    }

    private static func buildWordMappings(
        rawWordSpans: [SpokenWordRawSpan],
        baseUTF16Offset: Int,
        program: CompiledPreG2PProgram
    ) -> [PlannedWordMapping] {
        var mappings: [PlannedWordMapping] = []
        mappings.reserveCapacity(rawWordSpans.count)
        for (idx, span) in rawWordSpans.enumerated() {
            // Skip pure-punctuation standalone tokens (e.g. em-dash "—") so they never shift word alignment
            guard span.text.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let wordRewritten = program.apply(to: span.text)
            mappings.append(PlannedWordMapping(
                spokenWordIndex: idx,
                originalText: span.text,
                rewrittenText: wordRewritten,
                rawUTF16Location: baseUTF16Offset + span.rawUTF16Location,
                rawUTF16Length: span.rawUTF16Length
            ))
        }
        return mappings
    }
}
