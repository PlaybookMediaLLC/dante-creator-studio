//
//  SpeakabilityAnalyzer.swift
//  Dante for Creators
//
//  Pure-Swift `< 5 ms` script speakability analyzer (`#29`, `#97`, `#99`).
//  Identifies unconfigured acronyms/OOV tech terms, long breath sentences,
//  dense numeric/symbol runs, and offers non-destructive quick-fix actions
//  (e.g. "Add Pronunciation & Audition" `⇧⌘P`).
//

import Foundation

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
    let issues: [SpeakabilityIssue]
    let totalSpokenWords: Int
    let longSentenceCount: Int
    let unconfiguredPronunciationTerms: [String]
    let elapsedMilliseconds: Double
}

enum SpeakabilityAnalyzer {
    private static let knownCommonAcronyms: Set<String> = [
        "AI", "API", "APP", "CPU", "CSS", "DIY", "DNS", "FAQ", "FPS", "GPU",
        "HD", "HTML", "HTTP", "HTTPS", "ID", "IO", "IP", "JSON", "LAN", "LED",
        "MAC", "MB", "MP3", "MP4", "OS", "PC", "PDF", "PRO", "RAM", "RGB",
        "SDK", "SEO", "SQL", "SSD", "TV", "UI", "URL", "USA", "USB", "UX",
        "VPN", "WAV", "WIFI", "XML",
    ]

    private static let ambiguousAbbreviations: Set<String> = [
        "dr.", "st.", "mr.", "mrs.", "ms.", "vs.", "etc.", "e.g.", "i.e.", "approx.",
    ]

    /// Runs a deterministic, zero-inference speakability audit in `< 5 ms` even on 5,000+ word scripts.
    static func analyze(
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

        // Sentence-length tracker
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

            let strippedRaw = word.text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’(),;:!?"))
            let lowerRaw = strippedRaw.lowercased()
            let stripped: String
            if ambiguousAbbreviations.contains(lowerRaw) {
                stripped = strippedRaw
            } else {
                stripped = strippedRaw.trimmingCharacters(in: CharacterSet(charactersIn: "."))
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

    private static func isLikelyUnknownAcronymOrTechToken(_ token: String) -> Bool {
        // All-caps 2..7 letter acronyms not in common list (e.g. NVENC, FCPXML, LUTS, ANE, G2P, SRT)
        let lettersOnly = token.filter(\.isLetter)
        if lettersOnly.count >= 2, lettersOnly.count <= 8,
           token.allSatisfy({ $0.isUppercase || $0.isNumber || $0 == "-" || $0 == "+" }),
           !knownCommonAcronyms.contains(token.uppercased()) {
            return true
        }
        // Internal CamelCase or punctuation-joined tech brands (e.g. Node.js, C++, DaVinci, SwiftUI, CoreML)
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

    private static func isDenseNumericOrSymbolToken(_ token: String) -> Bool {
        let digits = token.filter(\.isNumber).count
        let symbols = token.filter { !$0.isLetter && !$0.isNumber }.count
        return (digits >= 2 && symbols >= 2) || (digits >= 1 && token.contains("/"))
    }

    private static func endsSentenceToken(_ token: String) -> Bool {
        let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "»"]
        var t = token
        while let last = t.last, closers.contains(last) { t.removeLast() }
        guard let last = t.last else { return false }
        return last == "." || last == "!" || last == "?" || last == "。" || last == "！" || last == "？"
    }
}
