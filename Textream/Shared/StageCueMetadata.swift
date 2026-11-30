//
//  StageCueMetadata.swift
//  Dante for Creators
//
//  Structured raw-text stage-cue parser supporting escaped literal brackets (`\[`),
//  balanced nested cues (`[B-ROLL: show [chart]]`), and timing semantics distinguishing
//  explicit silence insertion (`.insertSilence`) from non-blocking production overlays
//  (`.overlaySpan`) and silent visual cues (`.nonTimed`) (`#97`, `#53`, `#33`, `#105`).
//

import Foundation

/// Timing behavior of a parsed `[stage cue]` during narration, runtime budgeting, and NLE export.
nonisolated enum StageCueTimingSemantics: Equatable, Hashable, Codable, Sendable {
    /// Inserts exact PCM silence and counts toward `explicitCueSilenceSeconds`
    /// (e.g. `[pause 3s]`, `[hold product 5s]`, `[beat 1s]`, `[silence 2s]`, `[demo 15s]`).
    case insertSilence(seconds: Double)
    /// Emits a production / NLE span marker WITHOUT pausing narration or inflating spoken runtime
    /// (e.g. `[B-ROLL: show chart 5s]`, `[SCREEN: code 10s]`, `[GRAPHIC: lower third]`, `[SFX: whoosh]`, `[AD: ...]`).
    case overlaySpan(category: String, durationSeconds: Double?)
    /// Displayed visually in the teleprompter/editor only; never spoken and adds zero time (`[smile]`, `[nod]`).
    case nonTimed

    var silenceSeconds: Double {
        if case .insertSilence(let seconds) = self {
            return max(0, seconds)
        }
        return 0
    }

    var isOverlaySpan: Bool {
        if case .overlaySpan = self { return true }
        return false
    }
}

nonisolated struct ParsedStageCue: Equatable, Hashable, Codable, Sendable {
    let rawUTF16Location: Int
    let rawUTF16Length: Int
    let innerText: String
    let timingSemantics: StageCueTimingSemantics

    var rawUTF16Range: NSRange {
        NSRange(location: rawUTF16Location, length: rawUTF16Length)
    }
}

/// A spoken text slice extracted directly from raw source with exact UTF-16 boundaries.
nonisolated struct SpokenSourceSlice: Equatable, Hashable, Sendable {
    let rawUTF16Location: Int
    let rawUTF16Length: Int
    let text: String
    let precedingSilenceSeconds: Double
    let trailingSilenceSeconds: Double
    let attachedOverlayCues: [ParsedStageCue]

    var rawUTF16Range: NSRange {
        NSRange(location: rawUTF16Location, length: rawUTF16Length)
    }
}

nonisolated enum StageCueParser {
    private static let overlayPrefixes: [(prefix: String, category: String)] = [
        ("b-roll:", "B-ROLL"),
        ("broll:", "B-ROLL"),
        ("screen:", "SCREEN"),
        ("graphic:", "GRAPHIC"),
        ("gfx:", "GRAPHIC"),
        ("sfx:", "SFX"),
        ("ad:", "AD"),
        ("audio description:", "AD"),
        ("cutaway:", "B-ROLL"),
        ("overlay:", "GRAPHIC"),
        ("lower third:", "GRAPHIC"),
    ]

    private static let silenceLeadKeywords: [String] = [
        "pause",
        "hold",
        "beat",
        "silence",
        "wait",
        "breath",
        "demo",
    ]

    /// Parses all balanced `[...]` stage cues in `rawText`, honoring `\[` / `\]` escapes
    /// and balanced nested brackets (e.g. `[B-ROLL: show [chart] 5s]`).
    static func parse(_ rawText: String) -> [ParsedStageCue] {
        var cues: [ParsedStageCue] = []
        let scalars = Array(rawText.unicodeScalars)
        var utf16Offsets: [Int] = []
        utf16Offsets.reserveCapacity(scalars.count + 1)
        var runningUTF16 = 0
        for s in scalars {
            utf16Offsets.append(runningUTF16)
            runningUTF16 += s.utf16.count
        }
        utf16Offsets.append(runningUTF16)

        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s == "\\", i + 1 < scalars.count, (scalars[i + 1] == "[" || scalars[i + 1] == "]") {
                i += 2
                continue
            }
            if s == "[" {
                let startIdx = i
                var depth = 1
                var j = i + 1
                while j < scalars.count && depth > 0 {
                    if scalars[j] == "\\", j + 1 < scalars.count, (scalars[j + 1] == "[" || scalars[j + 1] == "]") {
                        j += 2
                        continue
                    }
                    if scalars[j] == "[" {
                        depth += 1
                    } else if scalars[j] == "]" {
                        depth -= 1
                    }
                    j += 1
                }
                if depth == 0 {
                    let closeExclusive = j
                    let innerScalars = scalars[(startIdx + 1)..<(closeExclusive - 1)]
                    var inner = ""
                    inner.unicodeScalars.append(contentsOf: innerScalars)
                    let trimmedInner = inner.trimmingCharacters(in: .whitespacesAndNewlines)
                    let loc = utf16Offsets[startIdx]
                    let len = utf16Offsets[closeExclusive] - loc
                    cues.append(ParsedStageCue(
                        rawUTF16Location: loc,
                        rawUTF16Length: len,
                        innerText: trimmedInner,
                        timingSemantics: classify(innerText: trimmedInner)
                    ))
                    i = closeExclusive
                    continue
                }
            }
            i += 1
        }
        return cues
    }

    /// Classifies cue inner text into `.insertSilence`, `.overlaySpan`, or `.nonTimed`.
    static func classify(innerText: String) -> StageCueTimingSemantics {
        let trimmed = innerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .nonTimed }
        let lower = trimmed.lowercased()

        // 1. Overlay spans NEVER pause narration or inflate spoken runtime (#97, #99, #105)
        for entry in overlayPrefixes {
            if lower.hasPrefix(entry.prefix) {
                return .overlaySpan(
                    category: entry.category,
                    durationSeconds: extractDurationSeconds(from: lower)
                )
            }
        }

        // 2. Explicit silence cues (`[pause 3s]`, `[hold product 5s]`, `[beat 1s]`, `[silence 2s]`, `[demo 15s]`)
        let words = lower.split(whereSeparator: { $0.isWhitespace || $0 == ":" || $0 == "-" })
        if let firstWord = words.first.map(String.init), silenceLeadKeywords.contains(firstWord) {
            if let explicitSeconds = extractDurationSeconds(from: lower) {
                return .insertSilence(seconds: min(60.0, max(0.1, explicitSeconds)))
            }
            // Bare `[beat]` or `[pause]` defaults to a brief intentional beat
            if firstWord == "beat" {
                return .insertSilence(seconds: 0.75)
            }
            if firstWord == "pause" || firstWord == "silence" {
                return .insertSilence(seconds: 1.5)
            }
        }

        return .nonTimed
    }

    /// Extracts duration tokens like `3s`, `1.5s`, `500ms`, `2 sec`, `1m`, `1m30s`.
    static func extractDurationSeconds(from text: String) -> Double? {
        let pattern = "(?:(\\d+(?:\\.\\d+)?)\\s*m(?:in(?:s|utes?)?)?\\s*)?(?:(\\d+(?:\\.\\d+)?)\\s*(ms|s(?:ec(?:s|onds?)?)?))(?![a-z])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: nsRange) else {
            // Also check bare minutes e.g. "2m"
            let minPattern = "(\\d+(?:\\.\\d+)?)\\s*m(?:in(?:s|utes?)?)?(?![a-z])"
            if let mRegex = try? NSRegularExpression(pattern: minPattern, options: [.caseInsensitive]),
               let mMatch = mRegex.firstMatch(in: text, options: [], range: nsRange),
               let r = Range(mMatch.range(at: 1), in: text),
               let mins = Double(text[r]) {
                return mins * 60.0
            }
            return nil
        }
        var total = 0.0
        if match.range(at: 1).location != NSNotFound,
           let r1 = Range(match.range(at: 1), in: text),
           let mins = Double(text[r1]) {
            total += mins * 60.0
        }
        if match.range(at: 2).location != NSNotFound,
           let r2 = Range(match.range(at: 2), in: text),
           let val = Double(text[r2]) {
            let unit: String
            if match.range(at: 3).location != NSNotFound, let r3 = Range(match.range(at: 3), in: text) {
                unit = text[r3].lowercased()
            } else {
                unit = "s"
            }
            if unit == "ms" {
                total += val / 1000.0
            } else {
                total += val
            }
        }
        return total > 0 ? total : nil
    }

    /// Total explicit `.insertSilence` seconds across `rawText` (never counts `.overlaySpan`!).
    static func totalExplicitSilenceSeconds(in rawText: String) -> Double {
        parse(rawText).reduce(0.0) { $0 + $1.timingSemantics.silenceSeconds }
    }

    /// Strips cues directly from `rawText` (unescaping `\[` and `\]`) while preserving
    /// exact raw UTF-16 slice boundaries and explicit `.insertSilence` / `.overlaySpan` attachment.
    static func extractSpokenSlices(from rawText: String) -> [SpokenSourceSlice] {
        let cues = parse(rawText)
        let nsRaw = rawText as NSString
        let totalLen = nsRaw.length
        guard totalLen > 0 else { return [] }

        var slices: [SpokenSourceSlice] = []
        var cursorUTF16 = 0
        var pendingSilence = 0.0
        var pendingOverlays: [ParsedStageCue] = []

        func appendSliceIfNonEmpty(start: Int, end: Int) {
            guard end > start else { return }
            let rawPiece = nsRaw.substring(with: NSRange(location: start, length: end - start))
            let unescaped = unescapeLiteralBrackets(rawPiece)
            let trimmed = unescaped.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }

            // Compute trimmed UTF-16 bounds within [start, end)
            let leadingWS = rawPiece.prefix(while: { $0.isWhitespace }).utf16.count
            let trailingWS = rawPiece.reversed().prefix(while: { $0.isWhitespace }).reduce(0) { $0 + $1.utf16.count }
            let trimmedLoc = start + leadingWS
            let trimmedLen = max(0, (end - start) - leadingWS - trailingWS)
            slices.append(SpokenSourceSlice(
                rawUTF16Location: trimmedLoc,
                rawUTF16Length: trimmedLen,
                text: trimmed,
                precedingSilenceSeconds: pendingSilence,
                trailingSilenceSeconds: 0,
                attachedOverlayCues: pendingOverlays
            ))
            pendingSilence = 0
            pendingOverlays = []
        }

        for cue in cues {
            appendSliceIfNonEmpty(start: cursorUTF16, end: cue.rawUTF16Location)
            switch cue.timingSemantics {
            case .insertSilence(let seconds):
                if !slices.isEmpty && pendingSilence == 0 {
                    // Attach trailing silence to the immediately preceding spoken slice when separating passages
                    let last = slices.removeLast()
                    slices.append(SpokenSourceSlice(
                        rawUTF16Location: last.rawUTF16Location,
                        rawUTF16Length: last.rawUTF16Length,
                        text: last.text,
                        precedingSilenceSeconds: last.precedingSilenceSeconds,
                        trailingSilenceSeconds: last.trailingSilenceSeconds + seconds,
                        attachedOverlayCues: last.attachedOverlayCues
                    ))
                } else {
                    pendingSilence += seconds
                }
            case .overlaySpan:
                pendingOverlays.append(cue)
            case .nonTimed:
                break
            }
            cursorUTF16 = cue.rawUTF16Location + cue.rawUTF16Length
        }
        appendSliceIfNonEmpty(start: cursorUTF16, end: totalLen)

        // Trailing silence or overlay after final spoken slice
        if (pendingSilence > 0 || !pendingOverlays.isEmpty), let last = slices.popLast() {
            slices.append(SpokenSourceSlice(
                rawUTF16Location: last.rawUTF16Location,
                rawUTF16Length: last.rawUTF16Length,
                text: last.text,
                precedingSilenceSeconds: last.precedingSilenceSeconds,
                trailingSilenceSeconds: last.trailingSilenceSeconds + pendingSilence,
                attachedOverlayCues: last.attachedOverlayCues + pendingOverlays
            ))
        }

        return slices
    }

    static func unescapeLiteralBrackets(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\[", with: "[")
            .replacingOccurrences(of: "\\]", with: "]")
    }
}
