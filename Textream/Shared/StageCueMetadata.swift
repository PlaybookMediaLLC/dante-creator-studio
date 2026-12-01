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

nonisolated struct SpokenWordRawSpan: Equatable, Hashable, Sendable {
    let text: String
    let rawUTF16Location: Int
    let rawUTF16Length: Int

    var rawUTF16Range: NSRange {
        NSRange(location: rawUTF16Location, length: rawUTF16Length)
    }
}

/// A spoken text slice extracted directly from raw source with exact UTF-16 boundaries.
/// Inline `.overlaySpan` and `.nonTimed` cues are excised without splitting the sentence
/// so TTS prosody remains continuous (`#97`).
nonisolated struct SpokenSourceSlice: Equatable, Hashable, Sendable {
    let rawUTF16Location: Int
    let rawUTF16Length: Int
    /// Spoken text (cues removed, `\[`/`\]` unescaped). May be empty for silence-only slides.
    let text: String
    /// Raw (still-escaped, cue-excised) per-word UTF-16 spans in the original source text.
    let rawWordSpans: [SpokenWordRawSpan]
    let precedingSilenceSeconds: Double
    let trailingSilenceSeconds: Double
    let attachedOverlayCues: [ParsedStageCue]

    var rawUTF16Range: NSRange {
        NSRange(location: rawUTF16Location, length: rawUTF16Length)
    }
}

nonisolated enum StageCueParser {
    private static let durationRegex = try? NSRegularExpression(
        pattern: "(?:(\\d+(?:\\.\\d+)?)\\s*m(?:in(?:s|utes?)?)?\\s*)?(?:(\\d+(?:\\.\\d+)?)\\s*(ms|s(?:ec(?:s|onds?)?)?))(?![a-z])",
        options: [.caseInsensitive]
    )
    private static let minutesOnlyRegex = try? NSRegularExpression(
        pattern: "(\\d+(?:\\.\\d+)?)\\s*m(?:in(?:s|utes?)?)?(?![a-z])",
        options: [.caseInsensitive]
    )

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
        let count = scalars.count
        var utf16Offsets: [Int] = []
        utf16Offsets.reserveCapacity(count + 1)
        var runningUTF16 = 0
        for s in scalars {
            utf16Offsets.append(runningUTF16)
            runningUTF16 += s.utf16.count
        }
        utf16Offsets.append(runningUTF16)

        // Pass 1 (strictly O(N)): pair every balanced unescaped '[' with its exact matching ']'.
        var matchedClose = Array(repeating: -1, count: count)
        var openStack: [Int] = []
        var scan = 0
        while scan < count {
            let s = scalars[scan]
            if s == "\\", scan + 1 < count, (scalars[scan + 1] == "[" || scalars[scan + 1] == "]") {
                scan += 2
                continue
            }
            if s == "[" {
                openStack.append(scan)
            } else if s == "]", let openIdx = openStack.popLast() {
                matchedClose[openIdx] = scan
            }
            scan += 1
        }

        // Pass 2 (strictly O(N)): emit outermost balanced non-empty cues.
        var i = 0
        while i < count {
            let s = scalars[i]
            if s == "\\", i + 1 < count, (scalars[i + 1] == "[" || scalars[i + 1] == "]") {
                i += 2
                continue
            }
            if s == "[" {
                let closeIdx = matchedClose[i]
                if closeIdx > i {
                    let closeExclusive = closeIdx + 1
                    let innerScalars = scalars[(i + 1)..<closeIdx]
                    if !innerScalars.isEmpty {
                        var inner = ""
                        inner.unicodeScalars.append(contentsOf: innerScalars)
                        let trimmedInner = inner.trimmingCharacters(in: .whitespacesAndNewlines)
                        let loc = utf16Offsets[i]
                        let len = utf16Offsets[closeExclusive] - loc
                        cues.append(ParsedStageCue(
                            rawUTF16Location: loc,
                            rawUTF16Length: len,
                            innerText: trimmedInner,
                            timingSemantics: classify(innerText: trimmedInner)
                        ))
                    }
                    i = closeExclusive
                    continue
                }
            }
            i += 1
        }
        return cues
    }

    /// Fast strictly-O(N) UTF-16 range scanner for editor highlighting & underline stripping.
    /// Honors `\[` / `\]` escapes and nested `[cue [inner]]` spans without running regex duration classification.
    nonisolated static func cueUTF16Ranges(in rawText: String) -> [NSRange] {
        guard rawText.contains("[") && rawText.contains("]") else { return [] }
        let bytes = Array(rawText.utf8)
        let n = bytes.count
        var utf16AtByte = Array(repeating: 0, count: n + 1)
        var runningUTF16 = 0
        var bIdx = 0
        while bIdx < n {
            utf16AtByte[bIdx] = runningUTF16
            let lead = bytes[bIdx]
            let step: Int
            let u16: Int
            if lead < 0x80 {
                step = 1; u16 = 1
            } else if lead < 0xE0 {
                step = 2; u16 = 1
            } else if lead < 0xF0 {
                step = 3; u16 = 1
            } else {
                step = 4; u16 = 2
            }
            let nextIdx = min(n, bIdx + step)
            for k in (bIdx + 1)..<nextIdx {
                utf16AtByte[k] = runningUTF16
            }
            runningUTF16 += u16
            bIdx = nextIdx
        }
        utf16AtByte[n] = runningUTF16

        var matchedClose = Array(repeating: -1, count: n)
        var openStack: [Int] = []
        var scan = 0
        while scan < n {
            let b = bytes[scan]
            if b == 0x5C, scan + 1 < n, (bytes[scan + 1] == 0x5B || bytes[scan + 1] == 0x5D) {
                scan += 2
                continue
            }
            if b == 0x5B { // '['
                openStack.append(scan)
            } else if b == 0x5D, let openIdx = openStack.popLast() { // ']'
                matchedClose[openIdx] = scan
            }
            scan += 1
        }

        var ranges: [NSRange] = []
        var i = 0
        while i < n {
            let b = bytes[i]
            if b == 0x5C, i + 1 < n, (bytes[i + 1] == 0x5B || bytes[i + 1] == 0x5D) {
                i += 2
                continue
            }
            if b == 0x5B {
                let closeIdx = matchedClose[i]
                if closeIdx > i {
                    if closeIdx > i + 1 { // skip empty `[]`
                        let loc = utf16AtByte[i]
                        let endLoc = utf16AtByte[closeIdx + 1]
                        if endLoc > loc {
                            ranges.append(NSRange(location: loc, length: endLoc - loc))
                        }
                    }
                    i = closeIdx + 1
                    continue
                }
            }
            i += 1
        }
        return ranges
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
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = durationRegex?.firstMatch(in: text, options: [], range: nsRange) else {
            if let mMatch = minutesOnlyRegex?.firstMatch(in: text, options: [], range: nsRange),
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
    /// exact raw UTF-16 word spans!
    /// - Only `.insertSilence` cues split spoken slices (never `.overlaySpan` or `.nonTimed`!).
    /// - Silence-only pages (e.g. `[demo 15s]`) emit a silence-only slice with `text == ""`.
    static func extractSpokenSlices(from rawText: String) -> [SpokenSourceSlice] {
        let cues = parse(rawText)
        let nsRaw = rawText as NSString
        let totalLen = nsRaw.length
        guard totalLen > 0 else { return [] }

        var slices: [SpokenSourceSlice] = []
        var cursorUTF16 = 0
        var pendingSilence = 0.0
        var pendingOverlays: [ParsedStageCue] = []

        // Accumulate contiguous pieces between `.insertSilence` cues
        var activePieces: [(startUTF16: Int, endUTF16: Int)] = []
        var activeOverlays: [ParsedStageCue] = []

        func flushActiveSlice() {
            let wordSpans = extractRawWordSpans(from: nsRaw, pieces: activePieces)
            activePieces.removeAll(keepingCapacity: true)

            guard let firstSpan = wordSpans.first, let lastSpan = wordSpans.last else {
                activeOverlays.removeAll(keepingCapacity: true)
                return
            }

            let joinedText = wordSpans.map(\.text).joined(separator: " ")
            let sliceStart = firstSpan.rawUTF16Location
            let sliceEnd = lastSpan.rawUTF16Location + lastSpan.rawUTF16Length
            slices.append(SpokenSourceSlice(
                rawUTF16Location: sliceStart,
                rawUTF16Length: max(0, sliceEnd - sliceStart),
                text: joinedText,
                rawWordSpans: wordSpans,
                precedingSilenceSeconds: pendingSilence,
                trailingSilenceSeconds: 0,
                attachedOverlayCues: pendingOverlays + activeOverlays
            ))
            pendingSilence = 0
            pendingOverlays.removeAll(keepingCapacity: true)
            activeOverlays.removeAll(keepingCapacity: true)
        }

        for cue in cues {
            if cue.rawUTF16Location > cursorUTF16 {
                activePieces.append((cursorUTF16, cue.rawUTF16Location))
            }
            switch cue.timingSemantics {
            case .insertSilence(let seconds):
                flushActiveSlice()
                if !slices.isEmpty && pendingSilence == 0 {
                    let last = slices.removeLast()
                    slices.append(SpokenSourceSlice(
                        rawUTF16Location: last.rawUTF16Location,
                        rawUTF16Length: last.rawUTF16Length,
                        text: last.text,
                        rawWordSpans: last.rawWordSpans,
                        precedingSilenceSeconds: last.precedingSilenceSeconds,
                        trailingSilenceSeconds: last.trailingSilenceSeconds + seconds,
                        attachedOverlayCues: last.attachedOverlayCues
                    ))
                } else {
                    pendingSilence += seconds
                }
            case .overlaySpan:
                if activePieces.isEmpty && slices.isEmpty {
                    pendingOverlays.append(cue)
                } else {
                    activeOverlays.append(cue)
                }
            case .nonTimed:
                // Never split a sentence on visual-only cues like `[smile]`
                break
            }
            cursorUTF16 = cue.rawUTF16Location + cue.rawUTF16Length
        }

        if totalLen > cursorUTF16 {
            activePieces.append((cursorUTF16, totalLen))
        }
        flushActiveSlice()

        // Trailing silence or overlay after final spoken slice, OR silence-only slide (`[demo 15s]`)
        if pendingSilence > 0 || !pendingOverlays.isEmpty || !activeOverlays.isEmpty {
            if let last = slices.popLast() {
                slices.append(SpokenSourceSlice(
                    rawUTF16Location: last.rawUTF16Location,
                    rawUTF16Length: last.rawUTF16Length,
                    text: last.text,
                    rawWordSpans: last.rawWordSpans,
                    precedingSilenceSeconds: last.precedingSilenceSeconds,
                    trailingSilenceSeconds: last.trailingSilenceSeconds + pendingSilence,
                    attachedOverlayCues: last.attachedOverlayCues + pendingOverlays + activeOverlays
                ))
            } else if pendingSilence > 0 {
                // Silence-only page (e.g. `[demo 15s]`) — emit timed silence slice so Table Read honors hold
                slices.append(SpokenSourceSlice(
                    rawUTF16Location: 0,
                    rawUTF16Length: totalLen,
                    text: "",
                    rawWordSpans: [],
                    precedingSilenceSeconds: pendingSilence,
                    trailingSilenceSeconds: 0,
                    attachedOverlayCues: pendingOverlays + activeOverlays
                ))
            }
        }

        return slices
    }

    /// Scans raw (still-escaped) non-cue ranges into individual spoken words with exact raw UTF-16 bounds,
    /// unescaping `\[` / `\]` into the word's `text` while keeping `rawUTF16Location`/`rawUTF16Length`
    /// anchored to the exact original raw source string!
    private static func extractRawWordSpans(
        from nsRaw: NSString,
        pieces: [(startUTF16: Int, endUTF16: Int)]
    ) -> [SpokenWordRawSpan] {
        var spans: [SpokenWordRawSpan] = []
        for piece in pieces where piece.endUTF16 > piece.startUTF16 {
            let sub = nsRaw.substring(with: NSRange(location: piece.startUTF16, length: piece.endUTF16 - piece.startUTF16))
            var wordStartUTF16: Int?
            var wordText = ""
            var localUTF16 = piece.startUTF16

            let chars = Array(sub)
            var idx = 0
            while idx < chars.count {
                let ch = chars[idx]
                let chLen = ch.utf16.count
                if ch.isWhitespace || ch == "\n" || ch == "\r\n" {
                    if let startLoc = wordStartUTF16, !wordText.isEmpty {
                        spans.append(SpokenWordRawSpan(
                            text: wordText,
                            rawUTF16Location: startLoc,
                            rawUTF16Length: localUTF16 - startLoc
                        ))
                        wordStartUTF16 = nil
                        wordText = ""
                    }
                    localUTF16 += chLen
                    idx += 1
                    continue
                }

                if wordStartUTF16 == nil {
                    wordStartUTF16 = localUTF16
                }
                if ch == "\\", idx + 1 < chars.count, (chars[idx + 1] == "[" || chars[idx + 1] == "]") {
                    wordText.append(chars[idx + 1])
                    localUTF16 += chLen + chars[idx + 1].utf16.count
                    idx += 2
                    continue
                }
                wordText.append(ch)
                localUTF16 += chLen
                idx += 1
            }

            if let startLoc = wordStartUTF16, !wordText.isEmpty {
                spans.append(SpokenWordRawSpan(
                    text: wordText,
                    rawUTF16Location: startLoc,
                    rawUTF16Length: localUTF16 - startLoc
                ))
            }
        }
        return spans
    }

    static func unescapeLiteralBrackets(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\[", with: "[")
            .replacingOccurrences(of: "\\]", with: "]")
    }
}
