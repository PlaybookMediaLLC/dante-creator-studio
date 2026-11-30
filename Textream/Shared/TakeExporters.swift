//
//  TakeExporters.swift
//  Dante for Creators
//
//  Broadcast-ready caption (.srt, .vtt) and NLE timeline marker (.fcpxml,
//  DaVinci Resolve .edl, Premiere Pro .csv) exporters plus JSON sidecar storage.
//

import Foundation

enum TakeExportFormat: String, CaseIterable, Identifiable, Sendable {
    case srt
    case vtt
    case fcpxml
    case edl
    case premiereCSV

    var id: String { rawValue }

    var label: String {
        switch self {
        case .srt:         return "SubRip Captions (.srt)"
        case .vtt:         return "WebVTT Captions (.vtt)"
        case .fcpxml:      return "Final Cut Pro Markers (.fcpxml)"
        case .edl:         return "DaVinci Resolve Markers (.edl)"
        case .premiereCSV: return "Premiere Pro Markers (.csv)"
        }
    }

    var shortLabel: String {
        switch self {
        case .srt:         return ".SRT"
        case .vtt:         return ".VTT"
        case .fcpxml:      return "FCPXML"
        case .edl:         return "EDL"
        case .premiereCSV: return "CSV"
        }
    }

    var fileExtension: String {
        switch self {
        case .srt:         return "srt"
        case .vtt:         return "vtt"
        case .fcpxml:      return "fcpxml"
        case .edl:         return "edl"
        case .premiereCSV: return "csv"
        }
    }

    func suggestedFilename(baseTitle: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let filtered = baseTitle.unicodeScalars
            .map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(filtered)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
        let stem = collapsed.isEmpty ? "dante-take" : String(collapsed.prefix(48))
        return "\(stem).\(fileExtension)"
    }

    func render(record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        switch self {
        case .srt:
            return CaptionExporter.exportSRT(from: record)
        case .vtt:
            return CaptionExporter.exportVTT(from: record)
        case .fcpxml:
            return NLEMarkerExporter.exportFCPXML(from: record, frameRate: frameRate)
        case .edl:
            return NLEMarkerExporter.exportDaVinciEDL(from: record, frameRate: frameRate)
        case .premiereCSV:
            return NLEMarkerExporter.exportPremiereCSV(from: record, frameRate: frameRate)
        }
    }
}

// MARK: - Caption Exporter (.srt / .vtt) & Locale-Aware CaptionWrapPolicy (#100, #102, #103)

nonisolated struct CaptionCue: Equatable, Sendable {
    let index: Int
    let startSeconds: Double
    let endSeconds: Double
    let lines: [String]
    let speakerRole: String?

    init(
        index: Int,
        startSeconds: Double,
        endSeconds: Double,
        lines: [String],
        speakerRole: String? = nil
    ) {
        self.index = index
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.lines = lines
        self.speakerRole = speakerRole
    }
}

/// Segment-level input for `.segmentEstimated` synthesis outputs (never fabricating word timings, `#100`/`#105`).
nonisolated struct TimedCaptionSegment: Equatable, Codable, Sendable {
    let text: String
    let startSeconds: Double
    let endSeconds: Double
    let speakerRole: String?

    init(text: String, startSeconds: Double, endSeconds: Double, speakerRole: String? = nil) {
        self.text = text
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.speakerRole = speakerRole
    }
}

/// Locale-aware caption wrapping (`#103`):
/// - Fixes CJK space corruption (`"今 日 は"` -> `"今日は"`), adding spaces only at Latin/alphanumeric boundaries.
/// - Measures East Asian full-width scalars as 2 display columns (`<= 42` display columns per line).
/// - Applies basic kinsoku shori (no leading closing punctuation / no trailing opening brackets).
/// - Wraps RTL lines with Unicode bidi isolates (`\u{2068}` FSI / `\u{200F}` RLM / `\u{2069}` PDI).
nonisolated enum CaptionWrapPolicy {
    private static let kinsokuNoLineStart: Set<Character> = [
        "。", "、", "，", "．", "！", "？", "」", "』", "】", "）", "》", "»", "”", "’", ".", ",", "!", "?", ";", ":"
    ]
    private static let kinsokuNoLineEnd: Set<Character> = [
        "「", "『", "【", "（", "《", "«", "“", "‘", "(", "["
    ]

    static func displayColumnWidth(of text: String) -> Int {
        var cols = 0
        for scalar in text.unicodeScalars {
            cols += isEastAsianWide(scalar) ? 2 : 1
        }
        return cols
    }

    static func isEastAsianWide(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x1100...0x115F).contains(v)
            || (0x2E80...0xA4CF).contains(v)
            || (0xAC00...0xD7A3).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFE10...0xFE6F).contains(v)
            || (0xFF00...0xFF60).contains(v)
            || (0xFFE0...0xFFE6).contains(v)
            || (0x20000...0x2FFFD).contains(v)
    }

    /// True for unspaced CJK scripts (Han/Kanji/Hiragana/Katakana) — excludes Korean Hangul, which IS space-delimited!
    static func isUnspacedCJK(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x2E80...0xA4CF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFE30...0xFE4F).contains(v)
            || (0x20000...0x2FFFD).contains(v)
    }

    static func containsUnspacedCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isUnspacedCJK)
    }

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isEastAsianWide)
    }

    static func isRTLLocale(_ localeIdentifier: String?) -> Bool {
        guard let loc = localeIdentifier?.lowercased() else { return false }
        let primary = loc.replacingOccurrences(of: "_", with: "-").split(separator: "-").first.map(String.init) ?? loc
        return primary == "ar" || primary == "he" || primary == "fa" || primary == "ur"
    }

    /// Joins tokens without corrupting Chinese/Japanese text with spaces, while preserving spaces
    /// for space-delimited scripts (English, Korean Hangul, Latin, etc.).
    static func joinTokens(_ tokens: [String]) -> String {
        var result = ""
        for token in tokens where !token.isEmpty {
            if result.isEmpty {
                result = token
                continue
            }
            let prevLastUnspaced = result.unicodeScalars.last.map(isUnspacedCJK) ?? false
            let nextFirstUnspaced = token.unicodeScalars.first.map(isUnspacedCJK) ?? false
            if prevLastUnspaced || nextFirstUnspaced {
                result += token
            } else {
                result += " " + token
            }
        }
        return result
    }

    /// Wraps text into `<= maxLines` lines respecting East Asian 2-column width (`<= maxColumns`),
    /// kinsoku shori rules, Korean word spacing, and optional RTL Unicode bidi isolates.
    static func wrap(
        tokens: [String],
        maxColumns: Int = 42,
        maxLines: Int = 2,
        localeIdentifier: String? = nil
    ) -> [String] {
        let joined = joinTokens(tokens)
        guard !joined.isEmpty else { return [] }

        let useUnspacedCharWrap = containsUnspacedCJK(joined)
        var rawLines: [String] = []

        if useUnspacedCharWrap {
            var current = ""
            var currentCols = 0
            let chars = Array(joined)
            var idx = 0
            while idx < chars.count {
                let ch = chars[idx]
                let chCols = displayColumnWidth(of: String(ch))
                if current.isEmpty {
                    current.append(ch)
                    currentCols = chCols
                    idx += 1
                    continue
                }
                if currentCols + chCols <= maxColumns || rawLines.count + 1 >= maxLines {
                    current.append(ch)
                    currentCols += chCols
                    idx += 1
                } else {
                    if kinsokuNoLineStart.contains(ch) {
                        current.append(ch)
                        rawLines.append(current.trimmingCharacters(in: .whitespaces))
                        current = ""
                        currentCols = 0
                        idx += 1
                    } else if let last = current.last, kinsokuNoLineEnd.contains(last), current.count > 1 {
                        let moved = current.removeLast()
                        rawLines.append(current.trimmingCharacters(in: .whitespaces))
                        current = String(moved) + String(ch)
                        currentCols = displayColumnWidth(of: current)
                        idx += 1
                    } else {
                        rawLines.append(current.trimmingCharacters(in: .whitespaces))
                        current = (ch == " ") ? "" : String(ch)
                        currentCols = displayColumnWidth(of: current)
                        idx += 1
                    }
                }
            }
            let tail = current.trimmingCharacters(in: .whitespaces)
            if !tail.isEmpty {
                rawLines.append(tail)
            }
        } else {
            var current = ""
            for token in tokens where !token.isEmpty {
                if current.isEmpty {
                    current = token
                } else if displayColumnWidth(of: current) + 1 + displayColumnWidth(of: token) <= maxColumns
                            || rawLines.count + 1 >= maxLines {
                    current += " " + token
                } else {
                    rawLines.append(current)
                    current = token
                }
            }
            if !current.isEmpty {
                rawLines.append(current)
            }
        }

        let rtl = isRTLLocale(localeIdentifier) || PromptTextDirection.inferred(from: joined) == .rightToLeft
        if rtl {
            return rawLines.map { "\u{2068}\u{200F}\($0)\u{2069}" }
        }
        return rawLines
    }
}

nonisolated enum CaptionExporter {
    static func buildCues(
        from record: TakeTranscriptRecord,
        maxCharsPerLine: Int = 42,
        maxLines: Int = 2,
        maxCueDuration: Double = 4.5,
        pauseBreakThreshold: Double = 0.9,
        cleanPassOnly: Bool = true,
        localeIdentifier: String? = nil
    ) -> [CaptionCue] {
        let words = record.resolvedWordTimings(cleanPassOnly: cleanPassOnly)
        guard !words.isEmpty else { return [] }

        let maxTotalCols = maxCharsPerLine * maxLines
        var cues: [CaptionCue] = []
        var bucket: [WordTimingSample] = []
        var bucketColCount = 0

        func flushBucket() {
            guard let first = bucket.first, let last = bucket.last else { return }
            let wrapped = CaptionWrapPolicy.wrap(
                tokens: bucket.map(\.text),
                maxColumns: maxCharsPerLine,
                maxLines: maxLines,
                localeIdentifier: localeIdentifier
            )
            let start = max(0, first.startSeconds)
            let end = max(start + 0.05, last.endSeconds)
            cues.append(CaptionCue(index: cues.count + 1, startSeconds: start, endSeconds: end, lines: wrapped))
            bucket.removeAll(keepingCapacity: true)
            bucketColCount = 0
        }

        for sample in words {
            let wordCols = CaptionWrapPolicy.displayColumnWidth(of: sample.text)
            if let first = bucket.first, let previous = bucket.last {
                let gap = sample.startSeconds - previous.endSeconds
                let spaceCost = (CaptionWrapPolicy.containsUnspacedCJK(sample.text) || CaptionWrapPolicy.containsUnspacedCJK(previous.text)) ? 0 : 1
                let projectedCols = bucketColCount + spaceCost + wordCols
                let projectedDuration = sample.endSeconds - first.startSeconds
                let previousEndedSentence = endsSentence(previous.text)

                if gap >= pauseBreakThreshold
                    || projectedCols > maxTotalCols
                    || projectedDuration > maxCueDuration
                    || (previousEndedSentence && bucketColCount >= maxCharsPerLine / 2) {
                    flushBucket()
                }
            }

            let spaceCost = bucket.isEmpty ? 0 : (CaptionWrapPolicy.containsUnspacedCJK(sample.text) ? 0 : 1)
            bucketColCount += spaceCost + wordCols
            bucket.append(sample)
        }
        flushBucket()

        return normalizeNonOverlappingCues(cues)
    }

    /// Builds broadcast-clean sentence-level captions from `.segmentEstimated` synthesis outputs
    /// without fabricating word-level timestamps (`#100`, `#102`, `#103`).
    static func buildSegmentEstimatedCues(
        from segments: [TimedCaptionSegment],
        maxCharsPerLine: Int = 42,
        maxLines: Int = 2,
        localeIdentifier: String? = nil
    ) -> [CaptionCue] {
        var rawCues: [CaptionCue] = []
        for seg in segments.sorted(by: { $0.startSeconds < $1.startSeconds }) {
            let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let tokens = CaptionWrapPolicy.containsUnspacedCJK(trimmed)
                ? [trimmed]
                : trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            let lines = CaptionWrapPolicy.wrap(
                tokens: tokens,
                maxColumns: maxCharsPerLine,
                maxLines: maxLines,
                localeIdentifier: localeIdentifier
            )
            let start = max(0, seg.startSeconds)
            let end = max(start + 0.05, seg.endSeconds)
            rawCues.append(CaptionCue(
                index: rawCues.count + 1,
                startSeconds: start,
                endSeconds: end,
                lines: lines,
                speakerRole: seg.speakerRole
            ))
        }
        return normalizeNonOverlappingCues(rawCues)
    }

    /// Guarantees strict monotonic non-overlapping cues (`cue[i].endSeconds <= cue[i+1].startSeconds`)
    /// fixing the prior `< 0.2s` clamp bug (`TakeExporters.swift:138-140`, `#100`).
    private static func normalizeNonOverlappingCues(_ cues: [CaptionCue]) -> [CaptionCue] {
        guard !cues.isEmpty else { return [] }
        var normalized = cues
        for i in 0..<(normalized.count - 1) {
            let current = normalized[i]
            let next = normalized[i + 1]
            if current.endSeconds > next.startSeconds {
                let candidateEnd = next.startSeconds - 0.02
                if candidateEnd > current.startSeconds + 0.02 {
                    normalized[i] = CaptionCue(
                        index: current.index,
                        startSeconds: current.startSeconds,
                        endSeconds: candidateEnd,
                        lines: current.lines,
                        speakerRole: current.speakerRole
                    )
                } else {
                    let boundary = max(current.startSeconds + 0.02, next.startSeconds)
                    normalized[i] = CaptionCue(
                        index: current.index,
                        startSeconds: current.startSeconds,
                        endSeconds: boundary,
                        lines: current.lines,
                        speakerRole: current.speakerRole
                    )
                    if next.startSeconds < boundary {
                        normalized[i + 1] = CaptionCue(
                            index: next.index,
                            startSeconds: boundary,
                            endSeconds: max(boundary + 0.05, next.endSeconds),
                            lines: next.lines,
                            speakerRole: next.speakerRole
                        )
                    }
                }
            }
        }
        return normalized
    }

    static func exportSRT(
        from record: TakeTranscriptRecord,
        cleanPassOnly: Bool = true,
        localeIdentifier: String? = nil
    ) -> String {
        let cues = buildCues(from: record, cleanPassOnly: cleanPassOnly, localeIdentifier: localeIdentifier)
        return renderSRT(cues: cues)
    }

    static func exportVTT(
        from record: TakeTranscriptRecord,
        cleanPassOnly: Bool = true,
        localeIdentifier: String? = nil
    ) -> String {
        let cues = buildCues(from: record, cleanPassOnly: cleanPassOnly, localeIdentifier: localeIdentifier)
        return renderVTT(cues: cues, languageTag: localeIdentifier)
    }

    /// Renders `.srt` from pre-built cues, prefixing speaker roles (`HOST: ...`) when present (`#102`).
    static func renderSRT(cues: [CaptionCue]) -> String {
        cues.map { cue in
            let body: String
            if let role = cue.speakerRole, !role.isEmpty, let first = cue.lines.first {
                let prefixed = ["\(role): \(first)"] + cue.lines.dropFirst()
                body = prefixed.joined(separator: "\n")
            } else {
                body = cue.lines.joined(separator: "\n")
            }
            return """
            \(cue.index)
            \(formatSRTTimestamp(cue.startSeconds)) --> \(formatSRTTimestamp(cue.endSeconds))
            \(body)
            """
        }.joined(separator: "\n\n") + (cues.isEmpty ? "" : "\n")
    }

    /// Renders WebVTT from pre-built cues with optional ISO-639 `Language: <tag>` header (`#103`),
    /// W3C cue-text entity escaping (`&amp;`, `&lt;`, `&gt;`), and sanitized `<v ROLE>` spans (`#102`).
    static func renderVTT(cues: [CaptionCue], languageTag: String? = nil) -> String {
        let header: String
        if let tag = languageTag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty {
            let safeTag = tag.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
            header = "WEBVTT\nLanguage: \(safeTag)"
        } else {
            header = "WEBVTT"
        }
        guard !cues.isEmpty else { return "\(header)\n" }
        let body = cues.map { cue in
            let escapedText = vttEscape(cue.lines.joined(separator: "\n"))
            let formattedText: String
            if let role = cue.speakerRole, !role.isEmpty {
                let safeRole = role
                    .replacingOccurrences(of: "&", with: "")
                    .replacingOccurrences(of: "<", with: "")
                    .replacingOccurrences(of: ">", with: "")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                formattedText = safeRole.isEmpty ? escapedText : "<v \(safeRole)>\(escapedText)"
            } else {
                formattedText = escapedText
            }
            return """
            \(formatVTTTimestamp(cue.startSeconds)) --> \(formatVTTTimestamp(cue.endSeconds))
            \(formattedText)
            """
        }.joined(separator: "\n\n")
        return "\(header)\n\n\(body)\n"
    }

    private static func vttEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func formatSRTTimestamp(_ seconds: Double) -> String {
        formatSubtitleTimestamp(seconds, millisecondSeparator: ",")
    }

    static func formatVTTTimestamp(_ seconds: Double) -> String {
        formatSubtitleTimestamp(seconds, millisecondSeparator: ".")
    }

    private static func formatSubtitleTimestamp(_ seconds: Double, millisecondSeparator: String) -> String {
        let safeSec = seconds.isFinite ? max(0, seconds) : 0
        let totalMillis = max(0, Int((safeSec * 1000.0).rounded()))
        let hours = totalMillis / 3_600_000
        let minutes = (totalMillis % 3_600_000) / 60_000
        let secs = (totalMillis % 60_000) / 1_000
        let millis = totalMillis % 1_000
        return String(format: "%02d:%02d:%02d%@%03d", hours, minutes, secs, millisecondSeparator, millis)
    }

    private static func endsSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]」』】）》»")).last else {
            return false
        }
        return last == "." || last == "!" || last == "?" || last == "。" || last == "！" || last == "？"
    }
}

// MARK: - Rational VideoTimebase & DTD-Valid FCPXML v1.10 / SMPTE ST 12-1 EDL / Formula-Safe CSV (#105)

nonisolated enum VideoTimebase: String, CaseIterable, Identifiable, Codable, Sendable {
    case fps23_976
    case fps24
    case fps25
    case fps29_97DF
    case fps29_97NDF
    case fps30
    case fps50
    case fps59_94DF
    case fps59_94NDF
    case fps60

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .fps23_976:   return "23.976 fps (Cinema NTSC)"
        case .fps24:       return "24 fps (True Cinema)"
        case .fps25:       return "25 fps (PAL)"
        case .fps29_97DF:  return "29.97 fps (Drop Frame)"
        case .fps29_97NDF: return "29.97 fps (Non-Drop Frame)"
        case .fps30:       return "30 fps"
        case .fps50:       return "50 fps (PAL High Frame Rate)"
        case .fps59_94DF:  return "59.94 fps (Drop Frame)"
        case .fps59_94NDF: return "59.94 fps (Non-Drop Frame)"
        case .fps60:       return "60 fps"
        }
    }

    /// Exact rational frame duration numerator (seconds = numerator / denominator).
    var frameDurationNumerator: Int64 {
        switch self {
        case .fps23_976, .fps29_97DF, .fps29_97NDF, .fps59_94DF, .fps59_94NDF:
            return 1001
        case .fps24, .fps25, .fps30, .fps50, .fps60:
            return 1
        }
    }

    /// Exact rational frame duration denominator.
    var frameDurationDenominator: Int64 {
        switch self {
        case .fps23_976:                 return 24_000
        case .fps24:                     return 24
        case .fps25:                     return 25
        case .fps29_97DF, .fps29_97NDF:  return 30_000
        case .fps30:                     return 30
        case .fps50:                     return 50
        case .fps59_94DF, .fps59_94NDF:  return 60_000
        case .fps60:                     return 60
        }
    }

    var isDropFrame: Bool {
        self == .fps29_97DF || self == .fps59_94DF
    }

    var nominalIntegerFPS: Int {
        switch self {
        case .fps23_976, .fps24: return 24
        case .fps25: return 25
        case .fps29_97DF, .fps29_97NDF, .fps30: return 30
        case .fps50: return 50
        case .fps59_94DF, .fps59_94NDF, .fps60: return 60
        }
    }

    var exactFPS: Double {
        Double(frameDurationDenominator) / Double(frameDurationNumerator)
    }

    var fcpxmlFrameDurationAttribute: String {
        "\(frameDurationNumerator)/\(frameDurationDenominator)s"
    }

    var fcpxmlFormatName: String {
        switch self {
        case .fps23_976: return "FFVideoFormat1080p2398"
        case .fps24: return "FFVideoFormat1080p24"
        case .fps25: return "FFVideoFormat1080p25"
        case .fps29_97DF, .fps29_97NDF: return "FFVideoFormat1080p2997"
        case .fps30: return "FFVideoFormat1080p30"
        case .fps50: return "FFVideoFormat1080p50"
        case .fps59_94DF, .fps59_94NDF: return "FFVideoFormat1080p5994"
        case .fps60: return "FFVideoFormat1080p60"
        }
    }

    func snappedFrameCount(seconds: Double) -> Int64 {
        guard seconds.isFinite else { return 0 }
        return max(0, Int64((max(0, seconds) * exactFPS).rounded()))
    }

    /// Snaps `seconds` to the nearest integer frame count and formats as a GCD-reduced FCPXML rational string.
    func snappedFCPXMLTime(seconds: Double) -> String {
        fcpxmlTime(forFrameCount: snappedFrameCount(seconds: seconds))
    }

    func fcpxmlTime(forFrameCount frames: Int64) -> String {
        if frames <= 0 { return "0s" }
        let num = frames * frameDurationNumerator
        let den = frameDurationDenominator
        let g = Self.gcd(abs(num), abs(den))
        let rNum = num / g
        let rDen = den / g
        return rDen == 1 ? "\(rNum)s" : "\(rNum)/\(rDen)s"
    }

    private static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var x = a
        var y = b
        while y != 0 {
            let t = x % y
            x = y
            y = t
        }
        return max(1, x)
    }
}

nonisolated struct FCPXMLLinkedAudioTrack: Equatable, Sendable {
    let assetID: String
    let name: String
    let fileURL: URL
    let durationSeconds: Double
    let sampleRateHz: Int
    let channelCount: Int
    /// e.g. `"dialogue.synthetic-final"` or `"dialogue.audio-description"` (never overwriting `dialogue.human`).
    let audioRole: String
    /// Negative lane below primary storyline (`-1` synthetic narration, `-2` audio description).
    let lane: Int

    init(
        assetID: String,
        name: String,
        fileURL: URL,
        durationSeconds: Double,
        sampleRateHz: Int = 48_000,
        channelCount: Int = 1,
        audioRole: String = "dialogue.synthetic-final",
        lane: Int = -1
    ) {
        self.assetID = assetID
        self.name = name
        self.fileURL = fileURL
        self.durationSeconds = durationSeconds
        self.sampleRateHz = sampleRateHz
        self.channelCount = channelCount
        self.audioRole = audioRole
        self.lane = lane
    }
}

nonisolated struct FCPXMLShotMarker: Equatable, Sendable {
    let startSeconds: Double
    let durationSeconds: Double
    let label: String
    let note: String
    let isTodoBroll: Bool

    init(
        startSeconds: Double,
        durationSeconds: Double = 0,
        label: String,
        note: String = "",
        isTodoBroll: Bool = true
    ) {
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
        self.label = label
        self.note = note
        self.isTodoBroll = isTodoBroll
    }
}

/// Extended `#59` + `#105` `.transcriptJSON` provenance document.
nonisolated struct TranscriptJSONDocument: Codable, Equatable, Sendable {
    struct SegmentEntry: Codable, Equatable, Sendable {
        let index: Int
        let text: String
        let startSeconds: Double
        let endSeconds: Double
        let speakerRole: String?
        let words: [WordTimingSample]
    }

    let schemaVersion: String
    let scriptTitle: String
    let localeIdentifier: String
    let createdAt: Date
    let durationSeconds: Double
    let audioProvenance: String
    let timingProvenance: String
    let segments: [SegmentEntry]
    let markers: [TakeMarker]
}

// MARK: - NLE Marker Exporter (Final Cut Pro XML, DaVinci Resolve EDL, Premiere Pro CSV)

nonisolated enum NLEMarkerExporter {
    /// Legacy integer-FPS FCPXML overload preserving exact `TakeExportTests` compatibility.
    static func exportFCPXML(from record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        let fps = max(24, min(60, frameRate))
        let safeDur = record.durationSeconds.isFinite ? max(0, record.durationSeconds) : 0
        let totalFrames = max(fps, Int((safeDur * Double(fps)).rounded()))
        let titleEscaped = xmlEscape(record.scriptTitle)

        var markerLines: [String] = []
        for marker in record.markers.sorted(by: { $0.timestampSeconds < $1.timestampSeconds }) {
            let safeTS = marker.timestampSeconds.isFinite ? max(0, marker.timestampSeconds) : 0
            let startFrames = min(max(0, totalFrames - 1), max(0, Int((safeTS * Double(fps)).rounded())))
            let valueEscaped = xmlEscape(marker.label)
            let noteEscaped = xmlEscape(marker.kind.displayLabel)
            if marker.kind == .pageBreak || marker.kind == .goodTakeStart {
                markerLines.append(
                    "                    <chapter-marker start=\"\(startFrames)/\(fps)s\" duration=\"1/\(fps)s\" value=\"\(valueEscaped)\" posterOffset=\"0s\" note=\"\(noteEscaped)\"/>"
                )
            } else {
                markerLines.append(
                    "                    <marker start=\"\(startFrames)/\(fps)s\" duration=\"1/\(fps)s\" value=\"\(valueEscaped)\" note=\"\(noteEscaped)\"/>"
                )
            }
        }

        let markersBlock = markerLines.isEmpty ? "" : "\n" + markerLines.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.10">
            <resources>
                <format id="r1" name="FFVideoFormat1080p\(fps)" frameDuration="1/\(fps)s" width="1920" height="1080"/>
            </resources>
            <library>
                <event name="Dante for Creators">
                    <project name="\(titleEscaped)">
                        <sequence format="r1" duration="\(totalFrames)/\(fps)s" tcStart="0s" tcFormat="NDF">
                            <spine>
                                <gap name="\(titleEscaped)" offset="0s" duration="\(totalFrames)/\(fps)s" start="0s">\(markersBlock)
                                </gap>
                            </spine>
                        </sequence>
                    </project>
                </event>
            </library>
        </fcpxml>
        """
    }

    /// DTD-valid FCPXML v1.10 exporter with exact rational `VideoTimebase` frame snapping,
    /// linked 48 kHz 24-bit WAV synthetic narration (`dialogue.synthetic-final`, `lane="-1"`),
    /// optional Audio Description lane (`dialogue.audio-description`, `lane="-2"`), and `<marker completed="0">`
    /// B-roll shot markers strictly clamped inside `[0, totalFrames]` (`#105`).
    static func exportFCPXML(
        from record: TakeTranscriptRecord,
        timebase: VideoTimebase,
        linkedAudioTracks: [FCPXMLLinkedAudioTrack] = [],
        shotMarkers: [FCPXMLShotMarker] = []
    ) -> String {
        let maxAudioDur = linkedAudioTracks.map(\.durationSeconds).filter(\.isFinite).max() ?? 0
        let safeRecordDur = record.durationSeconds.isFinite ? record.durationSeconds : 0
        let totalDurationSec = max(safeRecordDur, maxAudioDur, 1.0)
        let totalFrames = max(Int64(timebase.nominalIntegerFPS), timebase.snappedFrameCount(seconds: totalDurationSec))
        let totalTimeStr = timebase.fcpxmlTime(forFrameCount: totalFrames)
        let titleEscaped = xmlEscape(record.scriptTitle)
        let tcFormat = timebase.isDropFrame ? "DF" : "NDF"

        var assetResources: [String] = []
        var assetClips: [String] = []

        for (idx, track) in linkedAudioTracks.enumerated() {
            let rid = track.assetID.isEmpty ? "r\(idx + 2)" : xmlEscape(track.assetID)
            let trackFrames = max(1, min(totalFrames, timebase.snappedFrameCount(seconds: track.durationSeconds)))
            let trackDurStr = timebase.fcpxmlTime(forFrameCount: trackFrames)
            let srcURI = xmlEscape(track.fileURL.absoluteString)
            let safeName = xmlEscape(track.name)
            let safeRole = xmlEscape(track.audioRole)

            assetResources.append(
                """
                        <asset id="\(rid)" name="\(safeName)" start="0s" duration="\(trackDurStr)" hasAudio="1" audioSources="1" audioChannels="\(track.channelCount)" audioRate="\(track.sampleRateHz)">
                            <media-rep kind="original-media" src="\(srcURI)"/>
                        </asset>
                """
            )
            assetClips.append(
                "                    <asset-clip ref=\"\(rid)\" lane=\"\(track.lane)\" offset=\"0s\" name=\"\(safeName)\" duration=\"\(trackDurStr)\" audioRole=\"\(safeRole)\"/>"
            )
        }

        var markerLines: [String] = []
        for marker in record.markers.sorted(by: { $0.timestampSeconds < $1.timestampSeconds }) {
            let clampedStart = min(max(0, totalFrames - 1), timebase.snappedFrameCount(seconds: marker.timestampSeconds))
            let startStr = timebase.fcpxmlTime(forFrameCount: clampedStart)
            let oneFrameStr = timebase.fcpxmlTime(forFrameCount: 1)
            let valueEscaped = xmlEscape(marker.label)
            let noteEscaped = xmlEscape(marker.kind.displayLabel)
            if marker.kind == .pageBreak || marker.kind == .goodTakeStart {
                markerLines.append(
                    "                    <chapter-marker start=\"\(startStr)\" duration=\"\(oneFrameStr)\" value=\"\(valueEscaped)\" posterOffset=\"0s\" note=\"\(noteEscaped)\"/>"
                )
            } else {
                markerLines.append(
                    "                    <marker start=\"\(startStr)\" duration=\"\(oneFrameStr)\" value=\"\(valueEscaped)\" note=\"\(noteEscaped)\"/>"
                )
            }
        }

        for shot in shotMarkers.sorted(by: { $0.startSeconds < $1.startSeconds }) {
            let clampedStart = min(max(0, totalFrames - 1), timebase.snappedFrameCount(seconds: shot.startSeconds))
            let maxRemainingFrames = max(1, totalFrames - clampedStart)
            let rawDurFrames = max(1, timebase.snappedFrameCount(seconds: shot.durationSeconds))
            let clampedDur = min(rawDurFrames, maxRemainingFrames)
            let startStr = timebase.fcpxmlTime(forFrameCount: clampedStart)
            let durStr = timebase.fcpxmlTime(forFrameCount: clampedDur)
            let valueEscaped = xmlEscape(shot.label)
            let noteEscaped = xmlEscape(shot.note)
            if shot.isTodoBroll {
                markerLines.append(
                    "                    <marker start=\"\(startStr)\" duration=\"\(durStr)\" value=\"\(valueEscaped)\" completed=\"0\" note=\"\(noteEscaped)\"/>"
                )
            } else {
                markerLines.append(
                    "                    <marker start=\"\(startStr)\" duration=\"\(durStr)\" value=\"\(valueEscaped)\" note=\"\(noteEscaped)\"/>"
                )
            }
        }

        let resourcesTail = assetResources.isEmpty ? "" : "\n" + assetResources.joined(separator: "\n")
        let innerChildren = (assetClips + markerLines)
        let childrenBlock = innerChildren.isEmpty ? "" : "\n" + innerChildren.joined(separator: "\n")

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.10">
            <resources>
                <format id="r1" name="\(timebase.fcpxmlFormatName)" frameDuration="\(timebase.fcpxmlFrameDurationAttribute)" width="1920" height="1080"/>\(resourcesTail)
            </resources>
            <library>
                <event name="Dante for Creators">
                    <project name="\(titleEscaped)">
                        <sequence format="r1" duration="\(totalTimeStr)" tcStart="0s" tcFormat="\(tcFormat)">
                            <spine>
                                <gap name="\(titleEscaped)" offset="0s" duration="\(totalTimeStr)" start="0s">\(childrenBlock)
                                </gap>
                            </spine>
                        </sequence>
                    </project>
                </event>
            </library>
        </fcpxml>
        """
    }

    static func exportDaVinciEDL(from record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        exportDaVinciEDL(from: record, timebase: timebase(forIntegerFPS: frameRate))
    }

    /// CMX 3600 / DaVinci Resolve EDL exporter with exact SMPTE ST 12-1 drop-frame timecode (`;`, `FCM: DROP FRAME`),
    /// integer `outFrame = inFrame + 1`, newline-stripped `TITLE:` / `|M:`, and 999-event CMX limit guard (`#105`).
    static func exportDaVinciEDL(from record: TakeTranscriptRecord, timebase: VideoTimebase) -> String {
        let safeTitle = sanitizeEDLField(record.scriptTitle).uppercased()
        let fcm = timebase.isDropFrame ? "DROP FRAME" : "NON-DROP FRAME"
        var lines: [String] = [
            "TITLE: \(safeTitle.isEmpty ? "DANTE TAKE" : safeTitle)",
            "FCM: \(fcm)",
            ""
        ]
        let sortedMarkers = record.markers
            .sorted { $0.timestampSeconds < $1.timestampSeconds }
            .prefix(999)
        for (idx, marker) in sortedMarkers.enumerated() {
            let eventNum = String(format: "%03d", idx + 1)
            let inFrame = Int(timebase.snappedFrameCount(seconds: marker.timestampSeconds))
            let outFrame = inFrame + 1
            let tcIn = formatSMPTE(frameNumber: inFrame, timebase: timebase)
            let tcOut = formatSMPTE(frameNumber: outFrame, timebase: timebase)
            let color: String
            switch marker.kind {
            case .retake:        color = "ResolveColorRed"
            case .goodTakeStart: color = "ResolveColorGreen"
            case .pageBreak:     color = "ResolveColorBlue"
            case .stageCue:      color = "ResolveColorYellow"
            case .manual:        color = "ResolveColorCyan"
            }
            let safeLabel = sanitizeEDLField(marker.label)
            lines.append("\(eventNum)  001      V     C        \(tcIn) \(tcOut) \(tcIn) \(tcOut)")
            lines.append(" |C:\(color) |M:\(safeLabel) |D:1")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func exportPremiereCSV(from record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        exportPremiereCSV(from: record, timebase: timebase(forIntegerFPS: frameRate))
    }

    static func exportPremiereCSV(from record: TakeTranscriptRecord, timebase: VideoTimebase) -> String {
        var lines: [String] = ["Marker Name,Description,In,Out,Duration,Marker Type"]
        let zeroTC = timebase.isDropFrame ? "00:00:00;00" : "00:00:00:00"
        for marker in record.markers.sorted(by: { $0.timestampSeconds < $1.timestampSeconds }) {
            let frameNum = Int(timebase.snappedFrameCount(seconds: marker.timestampSeconds))
            let tc = formatSMPTE(frameNumber: frameNum, timebase: timebase)
            let name = csvEscape(marker.label)
            let desc = csvEscape(marker.kind.displayLabel)
            let markerType = marker.kind == .pageBreak ? "Chapter" : "Comment"
            lines.append("\(name),\(desc),\(tc),\(tc),\(zeroTC),\(markerType)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func timebase(forIntegerFPS frameRate: Int) -> VideoTimebase {
        switch frameRate {
        case 24: return .fps24
        case 25: return .fps25
        case 50: return .fps50
        case 60: return .fps60
        default: return .fps30
        }
    }

    static func formatSMPTE(_ seconds: Double, fps: Int) -> String {
        let safeFPS = max(1, fps)
        let safeSec = seconds.isFinite ? max(0, seconds) : 0
        let totalFrames = max(0, Int((safeSec * Double(safeFPS)).rounded()))
        let frames = totalFrames % safeFPS
        let totalSeconds = totalFrames / safeFPS
        let secs = totalSeconds % 60
        let minutes = (totalSeconds / 60) % 60
        let hours = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d:%02d", hours, minutes, secs, frames)
    }

    /// Exact SMPTE ST 12-1 timecode formatter supporting 29.97 DF (2 dropped frames/min except every 10th)
    /// and 59.94 DF (4 dropped frames/min except every 10th) with `;` separator (`#105`).
    static func formatSMPTE(frameNumber: Int, timebase: VideoTimebase) -> String {
        let safeFrame = max(0, frameNumber)
        let fps = timebase.nominalIntegerFPS

        if !timebase.isDropFrame {
            let frames = safeFrame % fps
            let totalSeconds = safeFrame / fps
            let secs = totalSeconds % 60
            let minutes = (totalSeconds / 60) % 60
            let hours = totalSeconds / 3600
            return String(format: "%02d:%02d:%02d:%02d", hours, minutes, secs, frames)
        }

        let dropFrames = (timebase == .fps59_94DF) ? 4 : 2
        let framesPer10Min = (fps * 60 * 10) - (dropFrames * 9)
        let framesPerMin = (fps * 60) - dropFrames

        let tenMinChunks = safeFrame / framesPer10Min
        let remainder = safeFrame % framesPer10Min

        var displayFrames = safeFrame + dropFrames * 9 * tenMinChunks
        if remainder >= dropFrames {
            displayFrames += dropFrames * ((remainder - dropFrames) / framesPerMin)
        }

        let frames = displayFrames % fps
        let secs = (displayFrames / fps) % 60
        let minutes = (displayFrames / (fps * 60)) % 60
        let hours = (displayFrames / (fps * 3600)) % 24
        return String(format: "%02d:%02d:%02d;%02d", hours, minutes, secs, frames)
    }

    /// Strips XML 1.0 illegal control characters (`0x00-0x08`, `0x0B`, `0x0C`, `0x0E-0x1F`, `U+FFFE`, `U+FFFF`)
    /// and escapes all 5 XML entities (`&`, `"`, `'`, `<`, `>`).
    static func xmlEscape(_ text: String) -> String {
        var cleaned = ""
        cleaned.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isIllegalControl = (v <= 0x08) || v == 0x0B || v == 0x0C || (v >= 0x0E && v <= 0x1F) || v == 0xFFFE || v == 0xFFFF
            if isIllegalControl { continue }
            switch scalar {
            case "&": cleaned += "&amp;"
            case "\"": cleaned += "&quot;"
            case "'": cleaned += "&apos;"
            case "<": cleaned += "&lt;"
            case ">": cleaned += "&gt;"
            default: cleaned.unicodeScalars.append(scalar)
            }
        }
        return cleaned
    }

    private static func sanitizeEDLField(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "-")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Quotes `,`, `"`, `\n`, `\r` and neutralizes leading spreadsheet formula triggers (`=`, `+`, `-`, `@`, `\t`, `\r`, `\n`, or leading spaces before them, `#105`).
    static func csvEscape(_ text: String) -> String {
        var safe = text
        let trimmedLeadingSpaces = safe.drop(while: { $0 == " " })
        if let first = safe.first, first == "\t" || first == "\r" || first == "\n" {
            safe = "'" + safe
        } else if let firstNonSpace = trimmedLeadingSpaces.first,
                  firstNonSpace == "=" || firstNonSpace == "+" || firstNonSpace == "-" || firstNonSpace == "@" {
            safe = "'" + safe
        }
        let escaped = safe.replacingOccurrences(of: "\"", with: "\"\"")
        if escaped.contains(",") || escaped.contains("\"") || escaped.contains("\n") || escaped.contains("\r") {
            return "\"\(escaped)\""
        }
        return escaped
    }
}

// MARK: - Sidecar Persistence (Shared by iOS SavedRecordingsStore & Tests)

struct TakeSidecarPersistence: Sendable {
    let directoryURL: URL

    init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directoryURL = base
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("TakeSidecars", isDirectory: true)
        }
    }

    func fileURL(for key: String) -> URL {
        let safeName = key
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        return directoryURL.appendingPathComponent("\(safeName).json")
    }

    @discardableResult
    func save(_ record: TakeTranscriptRecord, for key: String) -> Bool {
        guard !key.isEmpty else { return false }
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(record)
            try data.write(to: fileURL(for: key), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    func load(for key: String) -> TakeTranscriptRecord? {
        guard !key.isEmpty, let data = try? Data(contentsOf: fileURL(for: key)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(TakeTranscriptRecord.self, from: data)
    }

    func delete(for key: String) {
        guard !key.isEmpty else { return }
        try? FileManager.default.removeItem(at: fileURL(for: key))
    }

    /// Writes a temporary export into a unique per-export `UUID()` directory to prevent cross-export collisions (`#100`).
    func writeTemporaryExport(
        record: TakeTranscriptRecord,
        format: TakeExportFormat,
        frameRate: Int = 30
    ) -> URL? {
        let filename = format.suggestedFilename(baseTitle: record.scriptTitle)
        let exportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteTakeExports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
            let destination = exportDir.appendingPathComponent(filename)
            let content = format.render(record: record, frameRate: frameRate)
            let data = Data(content.utf8)
            #if os(iOS)
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: destination, options: .atomic)
            #endif
            return destination
        } catch {
            return nil
        }
    }
}
