//
//  TakeExporters.swift
//  Dante for Creators
//
//  Broadcast-ready caption (.srt, .vtt) and NLE timeline marker (.fcpxml,
//  DaVinci Resolve .edl, Premiere Pro .csv) exporters plus JSON sidecar storage.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

nonisolated enum TakeExportFormat: String, CaseIterable, Identifiable, Sendable {
    case srt
    case vtt
    case fcpxml
    case edl
    case premiereCSV
    case transcriptJSON
    case transcriptJSONFullTake
    case premiereTranscriptJSON
    case roughCutFCPXML
    case roughCutFCPXMLKeepRetakes
    case roughCutEDL

    static let supportedFrameRates: [Int] = [24, 25, 30, 60]
    static let markerAndCaptionFormats: [TakeExportFormat] = [.srt, .vtt, .fcpxml, .edl, .premiereCSV]
    static let transcriptFormats: [TakeExportFormat] = [.transcriptJSON, .transcriptJSONFullTake, .premiereTranscriptJSON]
    static let roughCutFormats: [TakeExportFormat] = [.roughCutFCPXML, .roughCutFCPXMLKeepRetakes, .roughCutEDL]

    static func normalizedFrameRate(_ frameRate: Int) -> Int {
        supportedFrameRates.contains(frameRate) ? frameRate : 30
    }

    var id: String { rawValue }

    var isRoughCutFormat: Bool {
        switch self {
        case .roughCutFCPXML, .roughCutFCPXMLKeepRetakes, .roughCutEDL:
            return true
        case .srt, .vtt, .fcpxml, .edl, .premiereCSV,
             .transcriptJSON, .transcriptJSONFullTake, .premiereTranscriptJSON:
            return false
        }
    }

    var isTranscriptFormat: Bool {
        switch self {
        case .transcriptJSON, .transcriptJSONFullTake, .premiereTranscriptJSON:
            return true
        case .srt, .vtt, .fcpxml, .edl, .premiereCSV,
             .roughCutFCPXML, .roughCutFCPXMLKeepRetakes, .roughCutEDL:
            return false
        }
    }

    var requiresWordTimings: Bool {
        switch self {
        case .srt, .vtt,
             .transcriptJSON, .transcriptJSONFullTake, .premiereTranscriptJSON,
             .roughCutFCPXML, .roughCutFCPXMLKeepRetakes, .roughCutEDL:
            return true
        case .fcpxml, .edl, .premiereCSV:
            return false
        }
    }

    var label: String {
        switch self {
        case .srt:                       return "SubRip Captions (.srt)"
        case .vtt:                       return "WebVTT Captions (.vtt)"
        case .fcpxml:                    return "Final Cut Pro Markers (.fcpxml)"
        case .edl:                       return "DaVinci Resolve Markers (.edl)"
        case .premiereCSV:               return "Premiere Pro Markers (.csv)"
        case .transcriptJSON:            return "Transcript JSON — Clean Pass (.json)"
        case .transcriptJSONFullTake:    return "Transcript JSON — Full Take (.json)"
        case .premiereTranscriptJSON:    return "Premiere Pro Transcript (.json)"
        case .roughCutFCPXML:            return "Rough Cut Timeline (.fcpxml)"
        case .roughCutFCPXMLKeepRetakes: return "Rough Cut + Disabled Retakes (.fcpxml)"
        case .roughCutEDL:               return "Rough Cut Timeline (.edl)"
        }
    }

    var shortLabel: String {
        switch self {
        case .srt:                       return ".SRT"
        case .vtt:                       return ".VTT"
        case .fcpxml:                    return "FCPXML"
        case .edl:                       return "EDL"
        case .premiereCSV:               return "CSV"
        case .transcriptJSON:            return ".JSON"
        case .transcriptJSONFullTake:    return "Full JSON"
        case .premiereTranscriptJSON:    return "Premiere JSON"
        case .roughCutFCPXML:            return "Cut XML"
        case .roughCutFCPXMLKeepRetakes: return "Cut XML +R"
        case .roughCutEDL:               return "Cut EDL"
        }
    }

    var fileExtension: String {
        switch self {
        case .srt:                                      return "srt"
        case .vtt:                                      return "vtt"
        case .fcpxml, .roughCutFCPXML, .roughCutFCPXMLKeepRetakes:
            return "fcpxml"
        case .edl, .roughCutEDL:                        return "edl"
        case .premiereCSV:                              return "csv"
        case .transcriptJSON, .transcriptJSONFullTake, .premiereTranscriptJSON:
            return "json"
        }
    }

    func isEnabled(hasCaptions: Bool, hasMarkers: Bool) -> Bool {
        requiresWordTimings ? hasCaptions : hasMarkers
    }

    func disabledHelpText(hasCaptions: Bool, hasMarkers: Bool) -> String {
        if requiresWordTimings && !hasCaptions {
            return "No spoken word timings recorded for this take"
        }
        if !requiresWordTimings && !hasMarkers {
            return "No timeline markers recorded for this take"
        }
        return "Export as \(label)"
    }

    static func sanitizedFilenameStem(from baseTitle: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let filtered = baseTitle.unicodeScalars
            .map { allowed.contains($0) ? Character($0) : "-" }
        let rawCollapsed = String(filtered)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
        var collapsed = ""
        collapsed.reserveCapacity(rawCollapsed.count)
        var lastWasDash = false
        for char in rawCollapsed {
            if char == "-" {
                if !lastWasDash {
                    collapsed.append(char)
                    lastWasDash = true
                }
            } else {
                collapsed.append(char)
                lastWasDash = false
            }
        }
        let trimmed = collapsed.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return trimmed.isEmpty ? "dante-take" : String(trimmed.prefix(48))
    }

    func suggestedFilename(baseTitle: String, takeNumber: Int? = nil) -> String {
        let stem = Self.sanitizedFilenameStem(from: baseTitle)
        let takeSuffix: String
        if let takeNumber, takeNumber > 0 {
            takeSuffix = "-Take-\(takeNumber)"
        } else {
            takeSuffix = ""
        }
        let variantSuffix: String
        switch self {
        case .transcriptJSON:
            variantSuffix = "-Transcript"
        case .transcriptJSONFullTake:
            variantSuffix = "-Transcript-FullTake"
        case .premiereTranscriptJSON:
            variantSuffix = "-PremiereTranscript"
        case .roughCutFCPXML, .roughCutEDL:
            variantSuffix = "-RoughCut"
        case .roughCutFCPXMLKeepRetakes:
            variantSuffix = "-RoughCut-WithRetakes"
        case .srt, .vtt, .fcpxml, .edl, .premiereCSV:
            variantSuffix = ""
        }
        return "\(stem)\(takeSuffix)\(variantSuffix).\(fileExtension)"
    }

    func render(
        record: TakeTranscriptRecord,
        frameRate: Int = 30,
        roughCutOptions: RoughCutOptions? = nil,
        transcriptOptions: TranscriptExportOptions? = nil
    ) -> String {
        let safeFPS = Self.normalizedFrameRate(frameRate)
        switch self {
        case .srt:
            return CaptionExporter.exportSRT(from: record, localeIdentifier: record.localeIdentifier)
        case .vtt:
            return CaptionExporter.exportVTT(from: record, localeIdentifier: record.localeIdentifier)
        case .fcpxml:
            return NLEMarkerExporter.exportFCPXML(from: record, frameRate: safeFPS)
        case .edl:
            return NLEMarkerExporter.exportDaVinciEDL(from: record, frameRate: safeFPS)
        case .premiereCSV:
            return NLEMarkerExporter.exportPremiereCSV(from: record, frameRate: safeFPS)
        case .transcriptJSON:
            let resolved = (transcriptOptions ?? .default).withMode(.cleanPass)
            return TranscriptJSONExporter.exportWordAlignedJSON(from: record, options: resolved)
        case .transcriptJSONFullTake:
            let resolved = (transcriptOptions ?? .default).withMode(.fullTake)
            return TranscriptJSONExporter.exportWordAlignedJSON(from: record, options: resolved)
        case .premiereTranscriptJSON:
            let resolved = (transcriptOptions ?? .default).withMode(.cleanPass)
            return TranscriptJSONExporter.exportPremiereProJSON(from: record, options: resolved)
        case .roughCutFCPXML:
            let base = roughCutOptions ?? .default
            let resolved = RoughCutOptions(
                minSilenceToCutSeconds: base.minSilenceToCutSeconds,
                prePadSeconds: base.prePadSeconds,
                postPadSeconds: base.postPadSeconds,
                keepRetakesAsDisabledClips: roughCutOptions?.keepRetakesAsDisabledClips ?? false
            )
            return RoughCutBuilder.exportFCPXML(from: record, options: resolved, frameRate: safeFPS)
        case .roughCutFCPXMLKeepRetakes:
            let base = roughCutOptions ?? .default
            let resolved = RoughCutOptions(
                minSilenceToCutSeconds: base.minSilenceToCutSeconds,
                prePadSeconds: base.prePadSeconds,
                postPadSeconds: base.postPadSeconds,
                keepRetakesAsDisabledClips: true
            )
            return RoughCutBuilder.exportFCPXML(from: record, options: resolved, frameRate: safeFPS)
        case .roughCutEDL:
            let resolved = roughCutOptions ?? .default
            return RoughCutBuilder.exportEDL(from: record, options: resolved, frameRate: safeFPS)
        }
    }

    /// Broadcast-accurate renderer supporting rational NTSC timebases (`23.976`, `29.97 DF/NDF`, `59.94 DF/NDF`)
    /// and non-zero camera start timecode offsets (e.g., `01:00:00:00`) across captions, markers, and rough cuts.
    func render(
        record: TakeTranscriptRecord,
        timecodeConfig: ExportTimecodeConfig,
        roughCutOptions: RoughCutOptions? = nil,
        transcriptOptions: TranscriptExportOptions? = nil,
        mediaFilename: String? = nil
    ) -> String {
        let tb = timecodeConfig.timebase
        let startTC = timecodeConfig.startTimecodeSeconds
        switch self {
        case .srt:
            return CaptionExporter.exportSRT(
                from: record,
                localeIdentifier: record.localeIdentifier,
                timebase: tb,
                startTimecodeSeconds: startTC
            )
        case .vtt:
            return CaptionExporter.exportVTT(
                from: record,
                localeIdentifier: record.localeIdentifier,
                timebase: tb,
                startTimecodeSeconds: startTC
            )
        case .fcpxml:
            return NLEMarkerExporter.exportFCPXML(
                from: record,
                timebase: tb,
                startTimecodeSeconds: startTC
            )
        case .edl:
            return NLEMarkerExporter.exportDaVinciEDL(
                from: record,
                timebase: tb,
                startTimecodeSeconds: startTC
            )
        case .premiereCSV:
            return NLEMarkerExporter.exportPremiereCSV(
                from: record,
                timebase: tb,
                startTimecodeSeconds: startTC
            )
        case .transcriptJSON:
            let resolved = (transcriptOptions ?? .default).withMode(.cleanPass)
            return TranscriptJSONExporter.exportWordAlignedJSON(from: record, options: resolved)
        case .transcriptJSONFullTake:
            let resolved = (transcriptOptions ?? .default).withMode(.fullTake)
            return TranscriptJSONExporter.exportWordAlignedJSON(from: record, options: resolved)
        case .premiereTranscriptJSON:
            let resolved = (transcriptOptions ?? .default).withMode(.cleanPass)
            return TranscriptJSONExporter.exportPremiereProJSON(from: record, options: resolved)
        case .roughCutFCPXML:
            let base = roughCutOptions ?? .default
            let resolved = RoughCutOptions(
                minSilenceToCutSeconds: base.minSilenceToCutSeconds,
                prePadSeconds: base.prePadSeconds,
                postPadSeconds: base.postPadSeconds,
                keepRetakesAsDisabledClips: roughCutOptions?.keepRetakesAsDisabledClips ?? false
            )
            return RoughCutBuilder.exportFCPXML(
                from: record,
                options: resolved,
                timebase: tb,
                mediaFilename: mediaFilename,
                startTimecodeSeconds: startTC
            )
        case .roughCutFCPXMLKeepRetakes:
            let base = roughCutOptions ?? .default
            let resolved = RoughCutOptions(
                minSilenceToCutSeconds: base.minSilenceToCutSeconds,
                prePadSeconds: base.prePadSeconds,
                postPadSeconds: base.postPadSeconds,
                keepRetakesAsDisabledClips: true
            )
            return RoughCutBuilder.exportFCPXML(
                from: record,
                options: resolved,
                timebase: tb,
                mediaFilename: mediaFilename,
                startTimecodeSeconds: startTC
            )
        case .roughCutEDL:
            let resolved = roughCutOptions ?? .default
            return RoughCutBuilder.exportEDL(
                from: record,
                options: resolved,
                timebase: tb,
                mediaFilename: mediaFilename,
                startTimecodeSeconds: startTC
            )
        }
    }

    /// Direct UTF-8 `Data` renderer supporting rational NTSC timebases and custom start timecode offsets.
    func renderData(
        record: TakeTranscriptRecord,
        timecodeConfig: ExportTimecodeConfig,
        roughCutOptions: RoughCutOptions? = nil,
        transcriptOptions: TranscriptExportOptions? = nil,
        mediaFilename: String? = nil
    ) -> Data {
        switch self {
        case .transcriptJSON:
            let resolved = (transcriptOptions ?? .default).withMode(.cleanPass)
            return TranscriptJSONExporter.renderWordAlignedUTF8Data(from: record, options: resolved)
        case .transcriptJSONFullTake:
            let resolved = (transcriptOptions ?? .default).withMode(.fullTake)
            return TranscriptJSONExporter.renderWordAlignedUTF8Data(from: record, options: resolved)
        case .premiereTranscriptJSON:
            let resolved = (transcriptOptions ?? .default).withMode(.cleanPass)
            return TranscriptJSONExporter.renderPremiereProUTF8Data(from: record, options: resolved)
        case .srt, .vtt, .fcpxml, .edl, .premiereCSV,
             .roughCutFCPXML, .roughCutFCPXMLKeepRetakes, .roughCutEDL:
            return Data(
                render(
                    record: record,
                    timecodeConfig: timecodeConfig,
                    roughCutOptions: roughCutOptions,
                    transcriptOptions: transcriptOptions,
                    mediaFilename: mediaFilename
                ).utf8
            )
        }
    }

    /// Direct UTF-8 `Data` renderer avoiding `Data -> String -> Data` copies on large JSON transcript exports.
    func renderData(
        record: TakeTranscriptRecord,
        frameRate: Int = 30,
        roughCutOptions: RoughCutOptions? = nil,
        transcriptOptions: TranscriptExportOptions? = nil
    ) -> Data {
        switch self {
        case .transcriptJSON:
            let resolved = (transcriptOptions ?? .default).withMode(.cleanPass)
            return TranscriptJSONExporter.renderWordAlignedUTF8Data(from: record, options: resolved)
        case .transcriptJSONFullTake:
            let resolved = (transcriptOptions ?? .default).withMode(.fullTake)
            return TranscriptJSONExporter.renderWordAlignedUTF8Data(from: record, options: resolved)
        case .premiereTranscriptJSON:
            let resolved = (transcriptOptions ?? .default).withMode(.cleanPass)
            return TranscriptJSONExporter.renderPremiereProUTF8Data(from: record, options: resolved)
        case .srt, .vtt, .fcpxml, .edl, .premiereCSV,
             .roughCutFCPXML, .roughCutFCPXMLKeepRetakes, .roughCutEDL:
            return Data(
                render(
                    record: record,
                    frameRate: frameRate,
                    roughCutOptions: roughCutOptions,
                    transcriptOptions: transcriptOptions
                ).utf8
            )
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
    private static let maxExportSeconds: Double = 86_400.0 * 365.0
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
            let sanitizedTokens = bucket.map { sanitizeCueText($0.text) }.filter { !$0.isEmpty }
            bucket.removeAll(keepingCapacity: true)
            bucketColCount = 0
            guard !sanitizedTokens.isEmpty else { return }
            let wrapped = CaptionWrapPolicy.wrap(
                tokens: sanitizedTokens,
                maxColumns: maxCharsPerLine,
                maxLines: maxLines,
                localeIdentifier: localeIdentifier
            )
            guard !wrapped.isEmpty else { return }
            let start = first.startSeconds.isFinite ? min(max(0, first.startSeconds), maxExportSeconds) : 0
            let rawEnd = last.endSeconds.isFinite ? min(max(0, last.endSeconds), maxExportSeconds) : start
            let end = max(start + 0.05, rawEnd)
            cues.append(CaptionCue(index: cues.count + 1, startSeconds: start, endSeconds: end, lines: wrapped))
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
        for seg in segments
            .filter({ $0.startSeconds.isFinite && $0.endSeconds.isFinite })
            .sorted(by: { $0.startSeconds < $1.startSeconds }) {
            let trimmed = sanitizeCueText(seg.text).trimmingCharacters(in: .whitespacesAndNewlines)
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
            let start = seg.startSeconds.isFinite ? min(max(0, seg.startSeconds), maxExportSeconds) : 0
            let rawEnd = seg.endSeconds.isFinite ? min(max(0, seg.endSeconds), maxExportSeconds) : start
            let end = max(start + 0.05, rawEnd)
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
        var normalized: [CaptionCue] = []
        normalized.reserveCapacity(cues.count)
        var previousEnd: Double = 0
        for i in 0..<cues.count {
            let cue = cues[i]
            let start = max(previousEnd, cue.startSeconds)
            var end = max(start + 0.04, cue.endSeconds)
            if i + 1 < cues.count {
                let nextStart = max(start, cues[i + 1].startSeconds)
                if end > nextStart {
                    if nextStart > start + 0.06 {
                        end = max(start + 0.04, nextStart - 0.02)
                    } else if nextStart > start {
                        end = nextStart
                    } else {
                        end = start + 0.04
                    }
                }
            }
            normalized.append(CaptionCue(
                index: i + 1,
                startSeconds: start,
                endSeconds: end,
                lines: cue.lines,
                speakerRole: cue.speakerRole
            ))
            previousEnd = end
        }
        return normalized
    }

    static func exportSRT(
        from record: TakeTranscriptRecord,
        cleanPassOnly: Bool = true,
        localeIdentifier: String? = nil,
        timebase: VideoTimebase? = nil,
        startTimecodeSeconds: Double = 0
    ) -> String {
        let cues = alignCues(
            buildCues(from: record, cleanPassOnly: cleanPassOnly, localeIdentifier: localeIdentifier),
            timebase: timebase,
            startTimecodeSeconds: startTimecodeSeconds
        )
        return renderSRT(cues: cues)
    }

    static func exportVTT(
        from record: TakeTranscriptRecord,
        cleanPassOnly: Bool = true,
        localeIdentifier: String? = nil,
        timebase: VideoTimebase? = nil,
        startTimecodeSeconds: Double = 0
    ) -> String {
        let cues = alignCues(
            buildCues(from: record, cleanPassOnly: cleanPassOnly, localeIdentifier: localeIdentifier),
            timebase: timebase,
            startTimecodeSeconds: startTimecodeSeconds
        )
        return renderVTT(cues: cues, languageTag: localeIdentifier)
    }

    /// Snaps caption cues to exact rational `VideoTimebase` frame boundaries (eliminating 23.976 / 29.97
    /// NTSC drift over long takes) and shifts timestamps by `startTimecodeSeconds` (e.g. `01:00:00:00`).
    static func alignCues(
        _ cues: [CaptionCue],
        timebase: VideoTimebase?,
        startTimecodeSeconds: Double
    ) -> [CaptionCue] {
        guard !cues.isEmpty else { return [] }
        let safeOffset = startTimecodeSeconds.isFinite ? max(0, startTimecodeSeconds) : 0
        guard let timebase else {
            guard safeOffset > 0 else { return cues }
            let shifted = cues.map { cue in
                CaptionCue(
                    index: cue.index,
                    startSeconds: cue.startSeconds + safeOffset,
                    endSeconds: max(cue.startSeconds + safeOffset + 0.05, cue.endSeconds + safeOffset),
                    lines: cue.lines,
                    speakerRole: cue.speakerRole
                )
            }
            return normalizeNonOverlappingCues(shifted)
        }

        // Enforce strict monotonic non-overlapping alignment directly on exact integer frame counts
        // so rational NTSC timestamps are never perturbed by arbitrary float separation constants.
        let offsetFrames = ExportTimecodeConfig(timebase: timebase, startTimecodeSeconds: safeOffset).startFrameOffset
        let rawFrames: [(start: Int64, end: Int64, cue: CaptionCue)] = cues.map { cue in
            let s = offsetFrames + timebase.snappedFrameCount(seconds: cue.startSeconds)
            let e = max(s + 1, offsetFrames + timebase.snappedFrameCount(seconds: cue.endSeconds))
            return (s, e, cue)
        }
        var aligned: [CaptionCue] = []
        aligned.reserveCapacity(rawFrames.count)
        var prevEndFrame: Int64 = 0
        for i in 0..<rawFrames.count {
            let startFrame = max(prevEndFrame, rawFrames[i].start)
            var endFrame = max(startFrame + 1, rawFrames[i].end)
            if i + 1 < rawFrames.count {
                let nextStart = max(startFrame + 1, rawFrames[i + 1].start)
                if endFrame > nextStart {
                    endFrame = nextStart
                }
            }
            aligned.append(CaptionCue(
                index: i + 1,
                startSeconds: timebase.exactSeconds(forFrameCount: startFrame),
                endSeconds: timebase.exactSeconds(forFrameCount: endFrame),
                lines: rawFrames[i].cue.lines,
                speakerRole: rawFrames[i].cue.speakerRole
            ))
            prevEndFrame = endFrame
        }
        return aligned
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
        let safeSeconds = seconds.isFinite ? min(max(0, seconds), maxExportSeconds) : 0
        let totalMillis = max(0, Int((safeSeconds * 1000.0).rounded()))
        let hours = totalMillis / 3_600_000
        let minutes = (totalMillis % 3_600_000) / 60_000
        let secs = (totalMillis % 60_000) / 1_000
        let millis = totalMillis % 1_000
        return String(format: "%02d:%02d:%02d%@%03d", hours, minutes, secs, millisecondSeparator, millis)
    }

    private static func sanitizeCueText(_ text: String) -> String {
        let cleaned = text.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v >= 0x20 && v != 0x7F && !(0x80...0x9F).contains(v) && v != 0x2028 && v != 0x2029
        }
        var result = String(String.UnicodeScalarView(cleaned))
        while result.contains("-->") {
            result = result.replacingOccurrences(of: "-->", with: "->")
        }
        return result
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

    static let maxExportSeconds: Double = 86_400.0 * 365.0

    static func forIntegerFPS(_ frameRate: Int) -> VideoTimebase {
        switch frameRate {
        case 24: return .fps24
        case 25: return .fps25
        case 50: return .fps50
        case 60: return .fps60
        default: return .fps30
        }
    }

    func snappedFrameCount(seconds: Double) -> Int64 {
        guard seconds.isFinite else { return 0 }
        let clamped = min(max(0, seconds), Self.maxExportSeconds)
        return max(0, Int64((clamped * exactFPS).rounded()))
    }

    /// Exact wall-clock seconds corresponding to `frames` at this rational timebase (`frames * num / den`).
    func exactSeconds(forFrameCount frames: Int64) -> Double {
        let safeFrames = max(0, frames)
        return (Double(safeFrames) * Double(frameDurationNumerator)) / Double(frameDurationDenominator)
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

/// Broadcast export timecode configuration pairing rational `VideoTimebase` with an optional
/// non-zero timeline start timecode offset (for example `01:00:00:00` on Sony/Canon/RED cameras).
nonisolated struct ExportTimecodeConfig: Equatable, Hashable, Codable, Sendable {
    static let `default` = ExportTimecodeConfig(timebase: .fps30, startFrameOffset: 0)
    static let cinema23_976 = ExportTimecodeConfig(timebase: .fps23_976, startFrameOffset: 0)
    /// Exact SMPTE `01:00:00:00` at 23.976 NDF = 86,400 frames (`3603.6s` wall clock).
    static let cinema23_976OneHour = ExportTimecodeConfig(timebase: .fps23_976, startFrameOffset: 86_400)
    /// Exact SMPTE `01:00:00;00` at 29.97 DF = 107,892 frames.
    static let broadcast29_97DFOneHour = ExportTimecodeConfig(timebase: .fps29_97DF, startFrameOffset: 107_892)
    static let highFrameRate59_94DF = ExportTimecodeConfig(timebase: .fps59_94DF, startFrameOffset: 0)

    let timebase: VideoTimebase
    let startFrameOffset: Int64

    /// Maximum valid frame index strictly below 24 hours (`23:59:59:FF`) for this timebase.
    static func maxFrameCount24Hours(for timebase: VideoTimebase) -> Int64 {
        let fps = Int64(timebase.nominalIntegerFPS)
        if timebase.isDropFrame {
            let dropFrames: Int64 = (timebase == .fps59_94DF) ? 4 : 2
            let totalMinutes: Int64 = 24 * 60
            return (24 * 3600 * fps) - dropFrames * (totalMinutes - (totalMinutes / 10))
        }
        return 24 * 3600 * fps
    }

    init(timebase: VideoTimebase = .fps30, startFrameOffset: Int64) {
        self.timebase = timebase
        let maxValid = Self.maxFrameCount24Hours(for: timebase) - 1
        self.startFrameOffset = min(max(0, startFrameOffset), maxValid)
    }

    init(timebase: VideoTimebase = .fps30, startTimecodeSeconds: Double = 0) {
        self.timebase = timebase
        let maxValid = Self.maxFrameCount24Hours(for: timebase) - 1
        if startTimecodeSeconds.isFinite && startTimecodeSeconds > 0 {
            let snapped = timebase.snappedFrameCount(seconds: startTimecodeSeconds)
            self.startFrameOffset = min(max(0, snapped), maxValid)
        } else {
            self.startFrameOffset = 0
        }
    }

    var startTimecodeSeconds: Double {
        timebase.exactSeconds(forFrameCount: startFrameOffset)
    }

    var formattedStartSMPTE: String {
        NLEMarkerExporter.formatSMPTE(frameNumber: Int(clamping: startFrameOffset), timebase: timebase)
    }

    /// Parses a SMPTE timecode string (`HH:MM:SS:FF` for NDF, or `HH:MM:SS;FF` / `HH:MM:SS:FF` for DF)
    /// into an `ExportTimecodeConfig`. Rejects empty components and mixed delimiter positions.
    static func parse(smpte: String, timebase: VideoTimebase) -> ExportTimecodeConfig? {
        let trimmed = smpte.trimmingCharacters(in: .whitespacesAndNewlines)
        let separators = trimmed.filter { $0 == ":" || $0 == ";" }
        guard separators.count == 3 else { return nil }
        let sepArray = Array(separators)
        guard sepArray[0] == ":", sepArray[1] == ":" else { return nil }
        if !timebase.isDropFrame && sepArray[2] == ";" {
            return nil
        }
        let parts = trimmed.split(
            omittingEmptySubsequences: false,
            whereSeparator: { $0 == ":" || $0 == ";" }
        ).map(String.init)
        guard parts.count == 4,
              parts.allSatisfy({ !$0.isEmpty && $0.count <= 2 && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
              let hh = Int(parts[0]),
              let mm = Int(parts[1]),
              let ss = Int(parts[2]),
              let ff = Int(parts[3]),
              (0...23).contains(hh),
              (0...59).contains(mm),
              (0...59).contains(ss),
              (0..<timebase.nominalIntegerFPS).contains(ff) else {
            return nil
        }

        let fps = timebase.nominalIntegerFPS
        let totalMinutes = hh * 60 + mm
        let frameNumber: Int64
        if timebase.isDropFrame {
            let dropFrames = (timebase == .fps59_94DF) ? 4 : 2
            // Reject invalid dropped frame numbers (00, 01 on non-10th minutes at 29.97 DF; 00..03 at 59.94 DF)
            if ss == 0 && (mm % 10) != 0 && ff < dropFrames {
                return nil
            }
            let totalNominal = Int64(hh * 3600 + mm * 60 + ss) * Int64(fps) + Int64(ff)
            let dropped = Int64(dropFrames) * Int64(totalMinutes - (totalMinutes / 10))
            frameNumber = max(0, totalNominal - dropped)
        } else {
            frameNumber = Int64(hh * 3600 + mm * 60 + ss) * Int64(fps) + Int64(ff)
        }
        return ExportTimecodeConfig(timebase: timebase, startFrameOffset: frameNumber)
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
    private static let maxExportSeconds: Double = 86_400.0 * 365.0

    private static func safeFrameIndex(_ seconds: Double, fps: Int) -> Int {
        let clamped = seconds.isFinite ? min(max(0, seconds), maxExportSeconds) : 0
        return max(0, Int((clamped * Double(max(1, fps))).rounded()))
    }

    static func chapterPriority(for kind: TakeMarkerKind) -> Int {
        switch kind {
        case .hookVariant, .mainBodyStart: return 4
        case .chapter:                     return 3
        case .pageBreak:                   return 2
        case .goodTakeStart:               return 1
        default:                           return 0
        }
    }

    /// Legacy integer-FPS FCPXML overload preserving exact `TakeExportTests` compatibility.
    static func exportFCPXML(from record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        let fps = TakeExportFormat.normalizedFrameRate(frameRate)
        let prepared = record.markers.enumerated()
            .filter { $0.element.timestampSeconds.isFinite }
            .map { idx, marker in
                (
                    marker: marker,
                    startFrames: safeFrameIndex(marker.timestampSeconds, fps: fps),
                    priority: chapterPriority(for: marker.kind),
                    order: idx
                )
            }
            .sorted { lhs, rhs in
                if lhs.marker.timestampSeconds != rhs.marker.timestampSeconds {
                    return lhs.marker.timestampSeconds < rhs.marker.timestampSeconds
                }
                if lhs.priority != rhs.priority {
                    return lhs.priority > rhs.priority
                }
                return lhs.order < rhs.order
            }

        // Determine the single winning chapter-marker per quantized start frame
        // (priority: .hookVariant/.mainBodyStart > .chapter > .pageBreak > .goodTakeStart)
        // so FCP never receives duplicate chapter-markers at 0s.
        var winningChapterIDByFrame: [Int: UUID] = [:]
        var winningPriorityByFrame: [Int: Int] = [:]
        var maxMarkerEndFrames = 0

        for item in prepared {
            maxMarkerEndFrames = max(maxMarkerEndFrames, item.startFrames + 1)
            if item.priority > 0 {
                let existingPrio = winningPriorityByFrame[item.startFrames] ?? 0
                if item.priority > existingPrio {
                    winningPriorityByFrame[item.startFrames] = item.priority
                    winningChapterIDByFrame[item.startFrames] = item.marker.id
                }
            }
        }

        let durationFrames = safeFrameIndex(record.durationSeconds, fps: fps)
        let totalFrames = max(fps, max(durationFrames, maxMarkerEndFrames))
        let titleEscaped = xmlEscape(record.scriptTitle)

        var markerLines: [String] = []
        markerLines.reserveCapacity(prepared.count)
        for item in prepared {
            let valueEscaped = xmlEscape(item.marker.label)
            let noteEscaped = xmlEscape(item.marker.kind.displayLabel)
            let isWinningChapter = winningChapterIDByFrame[item.startFrames] == item.marker.id
            if isWinningChapter {
                markerLines.append(
                    "                    <chapter-marker start=\"\(item.startFrames)/\(fps)s\" duration=\"1/\(fps)s\" value=\"\(valueEscaped)\" posterOffset=\"0s\" note=\"\(noteEscaped)\"/>"
                )
            } else {
                markerLines.append(
                    "                    <marker start=\"\(item.startFrames)/\(fps)s\" duration=\"1/\(fps)s\" value=\"\(valueEscaped)\" note=\"\(noteEscaped)\"/>"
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
        shotMarkers: [FCPXMLShotMarker] = [],
        startTimecodeSeconds: Double = 0
    ) -> String {
        let maxAudioDur = linkedAudioTracks.map(\.durationSeconds).filter(\.isFinite).max() ?? 0
        let safeRecordDur = record.durationSeconds.isFinite ? record.durationSeconds : 0
        let totalDurationSec = max(safeRecordDur, maxAudioDur, 1.0)
        let totalFrames = max(Int64(timebase.nominalIntegerFPS), timebase.snappedFrameCount(seconds: totalDurationSec))
        let startFrames = ExportTimecodeConfig(timebase: timebase, startTimecodeSeconds: startTimecodeSeconds).startFrameOffset
        let tcStartStr = timebase.fcpxmlTime(forFrameCount: startFrames)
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
                "                    <asset-clip ref=\"\(rid)\" lane=\"\(track.lane)\" offset=\"\(tcStartStr)\" name=\"\(safeName)\" duration=\"\(trackDurStr)\" audioRole=\"\(safeRole)\"/>"
            )
        }

        let maxStartFrame = max(0, totalFrames - 1)
        let prepared = record.markers.enumerated()
            .filter { $0.element.timestampSeconds.isFinite }
            .map { idx, marker in
                (
                    marker: marker,
                    clampedStart: min(maxStartFrame, timebase.snappedFrameCount(seconds: marker.timestampSeconds)),
                    priority: chapterPriority(for: marker.kind),
                    order: idx
                )
            }
            .sorted { lhs, rhs in
                if lhs.marker.timestampSeconds != rhs.marker.timestampSeconds {
                    return lhs.marker.timestampSeconds < rhs.marker.timestampSeconds
                }
                if lhs.priority != rhs.priority {
                    return lhs.priority > rhs.priority
                }
                return lhs.order < rhs.order
            }

        // Single winning chapter-marker per quantized start frame (.hookVariant/.mainBodyStart > .chapter > .pageBreak > .goodTakeStart)
        var winningChapterIDByFrame: [Int64: UUID] = [:]
        var winningPriorityByFrame: [Int64: Int] = [:]
        for item in prepared {
            if item.priority > 0 {
                let existingPrio = winningPriorityByFrame[item.clampedStart] ?? 0
                if item.priority > existingPrio {
                    winningPriorityByFrame[item.clampedStart] = item.priority
                    winningChapterIDByFrame[item.clampedStart] = item.marker.id
                }
            }
        }

        var markerLines: [String] = []
        markerLines.reserveCapacity(prepared.count + shotMarkers.count)
        let oneFrameStr = timebase.fcpxmlTime(forFrameCount: 1)
        for item in prepared {
            let startStr = timebase.fcpxmlTime(forFrameCount: startFrames + item.clampedStart)
            let valueEscaped = xmlEscape(item.marker.label)
            let noteEscaped = xmlEscape(item.marker.kind.displayLabel)
            if winningChapterIDByFrame[item.clampedStart] == item.marker.id {
                markerLines.append(
                    "                    <chapter-marker start=\"\(startStr)\" duration=\"\(oneFrameStr)\" value=\"\(valueEscaped)\" posterOffset=\"0s\" note=\"\(noteEscaped)\"/>"
                )
            } else {
                markerLines.append(
                    "                    <marker start=\"\(startStr)\" duration=\"\(oneFrameStr)\" value=\"\(valueEscaped)\" note=\"\(noteEscaped)\"/>"
                )
            }
        }

        for shot in shotMarkers.filter({ $0.startSeconds.isFinite }).sorted(by: { $0.startSeconds < $1.startSeconds }) {
            let clampedStart = min(max(0, totalFrames - 1), timebase.snappedFrameCount(seconds: shot.startSeconds))
            let maxRemainingFrames = max(1, totalFrames - clampedStart)
            let rawDurFrames = max(1, timebase.snappedFrameCount(seconds: shot.durationSeconds))
            let clampedDur = min(rawDurFrames, maxRemainingFrames)
            let startStr = timebase.fcpxmlTime(forFrameCount: startFrames + clampedStart)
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
                        <sequence format="r1" duration="\(totalTimeStr)" tcStart="\(tcStartStr)" tcFormat="\(tcFormat)">
                            <spine>
                                <gap name="\(titleEscaped)" offset="\(tcStartStr)" duration="\(totalTimeStr)" start="\(tcStartStr)">\(childrenBlock)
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
        exportDaVinciEDL(from: record, timebase: timebase(forIntegerFPS: TakeExportFormat.normalizedFrameRate(frameRate)))
    }

    /// CMX 3600 / DaVinci Resolve EDL exporter with exact SMPTE ST 12-1 drop-frame timecode (`;`, `FCM: DROP FRAME`),
    /// quantized-frame priority deduplication, integer `outFrame = inFrame + 1`, newline-stripped `TITLE:` / `|M:`, and 999-event CMX limit guard (`#105`).
    static func exportDaVinciEDL(
        from record: TakeTranscriptRecord,
        timebase: VideoTimebase,
        startTimecodeSeconds: Double = 0
    ) -> String {
        let startFrames = Int(clamping: ExportTimecodeConfig(timebase: timebase, startTimecodeSeconds: startTimecodeSeconds).startFrameOffset)
        let safeTitle = sanitizeEDLField(record.scriptTitle, maxLength: 120).uppercased()
        let fcm = timebase.isDropFrame ? "DROP FRAME" : "NON-DROP FRAME"
        var lines: [String] = [
            "TITLE: \(safeTitle.isEmpty ? "UNTITLED TAKE" : safeTitle)",
            "FCM: \(fcm)",
            ""
        ]
        lines.reserveCapacity(3 + min(record.markers.count, 999) * 3)

        // Two-pass frame allocation:
        // 1. Reserve primary frames for non-sponsor markers first (highest priority wins per frame,
        //    and filmed `.hookVariant` / `.mainBodyStart` markers bump rather than silently dropping)
        //    so a bumped `.sponsorRead` marker can never evict an adjacent `.chapter` or `.retake`.
        // 2. Place `.sponsorRead` markers on their snapped frame or the next unoccupied frame,
        //    then sort all placed events chronologically before emitting (up to CMX 999 limit).
        let preparedNonSponsor = record.markers.enumerated()
            .filter { $0.element.kind != .sponsorRead && $0.element.timestampSeconds.isFinite }
            .map { idx, marker in
                (
                    marker: marker,
                    frame: Int(timebase.snappedFrameCount(seconds: marker.timestampSeconds)),
                    priority: chapterPriority(for: marker.kind),
                    order: idx
                )
            }
            .sorted { lhs, rhs in
                if lhs.frame != rhs.frame { return lhs.frame < rhs.frame }
                if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                if lhs.marker.timestampSeconds != rhs.marker.timestampSeconds {
                    return lhs.marker.timestampSeconds < rhs.marker.timestampSeconds
                }
                return lhs.order < rhs.order
            }
        let sortedSponsor = record.markers
            .filter { $0.kind == .sponsorRead && $0.timestampSeconds.isFinite }
            .sorted { lhs, rhs in
                if lhs.timestampSeconds != rhs.timestampSeconds {
                    return lhs.timestampSeconds < rhs.timestampSeconds
                }
                return lhs.wordIndex < rhs.wordIndex
            }

        var emittedFrames = Set<Int>()
        var placedEvents: [(frame: Int, marker: TakeMarker)] = []
        placedEvents.reserveCapacity(record.markers.count)

        for item in preparedNonSponsor {
            let marker = item.marker
            var targetFrame = item.frame
            if marker.kind == .hookVariant || marker.kind == .mainBodyStart {
                // Never silently drop a filmed hook or Main Body marker when two transitions
                // quantize to the same frame (e.g., instant manual skip or 24fps rounding).
                while !emittedFrames.insert(targetFrame).inserted {
                    targetFrame += 1
                }
            } else {
                guard emittedFrames.insert(targetFrame).inserted else { continue }
            }
            placedEvents.append((frame: targetFrame, marker: marker))
        }
        for marker in sortedSponsor {
            var targetFrame = Int(timebase.snappedFrameCount(seconds: marker.timestampSeconds))
            while !emittedFrames.insert(targetFrame).inserted {
                targetFrame += 1
            }
            placedEvents.append((frame: targetFrame, marker: marker))
        }
        placedEvents.sort { $0.frame < $1.frame }

        let maxEDLInFrame = Int(clamping: ExportTimecodeConfig.maxFrameCount24Hours(for: timebase) - 2)
        var emittedAbsoluteInFrames = Set<Int>()
        var eventIndex = 0
        for placed in placedEvents {
            if eventIndex >= 999 { break }
            let rawIn = startFrames + placed.frame
            if rawIn > maxEDLInFrame { break }
            let clampedIn = max(0, rawIn)
            guard emittedAbsoluteInFrames.insert(clampedIn).inserted else { continue }
            let marker = placed.marker
            eventIndex += 1

            let eventNum = String(format: "%03d", eventIndex)
            let tcIn = formatSMPTE(frameNumber: clampedIn, timebase: timebase)
            let tcOut = formatSMPTE(frameNumber: clampedIn + 1, timebase: timebase)
            let color: String
            switch marker.kind {
            case .retake:        color = "ResolveColorRed"
            case .goodTakeStart: color = "ResolveColorGreen"
            case .chapter:       color = "ResolveColorBlue"
            case .pageBreak:     color = "ResolveColorBlue"
            case .stageCue:      color = "ResolveColorYellow"
            case .sponsorRead:   color = "ResolveColorSand"
            case .manual:        color = "ResolveColorCyan"
            case .hookVariant:   color = "ResolveColorPurple"
            case .mainBodyStart: color = "ResolveColorGreen"
            }
            let sanitized = sanitizeEDLField(marker.label, maxLength: 120)
            let safeLabel = sanitized.isEmpty ? marker.kind.displayLabel : sanitized
            lines.append("\(eventNum)  001      V     C        \(tcIn) \(tcOut) \(tcIn) \(tcOut)")
            lines.append(" |C:\(color) |M:\(safeLabel) |D:1")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func exportPremiereCSV(from record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        exportPremiereCSV(from: record, timebase: timebase(forIntegerFPS: TakeExportFormat.normalizedFrameRate(frameRate)))
    }

    static func exportPremiereCSV(
        from record: TakeTranscriptRecord,
        timebase: VideoTimebase,
        startTimecodeSeconds: Double = 0
    ) -> String {
        let startFrames = Int(clamping: ExportTimecodeConfig(timebase: timebase, startTimecodeSeconds: startTimecodeSeconds).startFrameOffset)
        var lines: [String] = ["Marker Name,Description,In,Out,Duration,Marker Type"]
        lines.reserveCapacity(1 + record.markers.count)
        let zeroTC = timebase.isDropFrame ? "00:00:00;00" : "00:00:00:00"
        let sorted = record.markers.enumerated()
            .filter { $0.element.timestampSeconds.isFinite }
            .sorted { lhs, rhs in
                if lhs.element.timestampSeconds != rhs.element.timestampSeconds {
                    return lhs.element.timestampSeconds < rhs.element.timestampSeconds
                }
                let lhsPrio = chapterPriority(for: lhs.element.kind)
                let rhsPrio = chapterPriority(for: rhs.element.kind)
                if lhsPrio != rhsPrio {
                    return lhsPrio > rhsPrio
                }
                return lhs.offset < rhs.offset
            }
        for (_, marker) in sorted {
            let frameNum = startFrames + Int(timebase.snappedFrameCount(seconds: marker.timestampSeconds))
            let tc = formatSMPTE(frameNumber: frameNum, timebase: timebase)
            let name = csvEscape(marker.label)
            let desc = csvEscape(marker.kind.displayLabel)
            let isChapterLike = marker.kind == .chapter
                || marker.kind == .pageBreak
                || marker.kind == .hookVariant
                || marker.kind == .mainBodyStart
            let markerType = isChapterLike ? "Chapter" : "Comment"
            lines.append("\(name),\(desc),\(tc),\(tc),\(zeroTC),\(markerType)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func timebase(forIntegerFPS frameRate: Int) -> VideoTimebase {
        VideoTimebase.forIntegerFPS(frameRate)
    }

    static func formatSMPTE(_ seconds: Double, fps: Int) -> String {
        let safeFPS = max(1, fps)
        let totalFrames = safeFrameIndex(seconds, fps: safeFPS)
        return formatSMPTE(totalFrames: totalFrames, fps: safeFPS)
    }

    static func formatSMPTE(totalFrames: Int, fps: Int) -> String {
        let safeFPS = max(1, fps)
        let clampedFrames = max(0, totalFrames)
        let frames = clampedFrames % safeFPS
        let totalSeconds = clampedFrames / safeFPS
        let secs = totalSeconds % 60
        let minutes = (totalSeconds / 60) % 60
        let hours = (totalSeconds / 3600) % 24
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
            let hours = (totalSeconds / 3600) % 24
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

    private static func isBidiOrNonCharacter(_ v: UInt32) -> Bool {
        if v == 0xFFFE || v == 0xFFFF { return true }
        if v == 0x061C || v == 0x200E || v == 0x200F { return true }
        if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return true }
        return false
    }

    private static func flattenLineBreaksAndStripControls(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\u{0085}", with: " ")
            .replacingOccurrences(of: "\u{2028}", with: " ")
            .replacingOccurrences(of: "\u{2029}", with: " ")
        let cleaned = normalized.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) { return false }
            if v == 0xFEFF || v == 0x061C { return false }
            if (0x200B...0x200F).contains(v) { return false }
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return false }
            return true
        }
        return String(String.UnicodeScalarView(cleaned))
    }

    /// Strips XML 1.0 illegal control characters (`0x00-0x08`, `0x0B`, `0x0C`, `0x0E-0x1F`, `U+FFFE`, `U+FFFF`),
    /// strips Unicode bidi override/isolate controls, and escapes all 5 XML entities (`&`, `"`, `'`, `<`, `>`).
    static func xmlEscape(_ text: String) -> String {
        let flattened = flattenLineBreaksAndStripControls(text)
        var cleaned = ""
        cleaned.reserveCapacity(flattened.count)
        for scalar in flattened.unicodeScalars {
            let v = scalar.value
            if isBidiOrNonCharacter(v) { continue }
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

    static func sanitizeEDLField(_ text: String, maxLength: Int = 120) -> String {
        let filtered = flattenLineBreaksAndStripControls(text).unicodeScalars.filter {
            !isBidiOrNonCharacter($0.value)
        }
        let compact = String(String.UnicodeScalarView(filtered))
            .replacingOccurrences(of: "|", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if compact.count > maxLength {
            return String(compact.prefix(maxLength))
        }
        return compact
    }

    private static func isPlainNumericLiteral(_ text: String) -> Bool {
        guard text.count >= 2 else { return false }
        let body = text.dropFirst()
        var sawDigit = false
        var sawDot = false
        for ch in body {
            if ch.isASCII && ch.isNumber {
                sawDigit = true
            } else if ch == "." && !sawDot {
                sawDot = true
            } else {
                return false
            }
        }
        return sawDigit
    }

    /// Quotes `,`, `"`, `\n`, `\r` and neutralizes leading spreadsheet formula triggers (`=`, `+`, `-`, `@`, `\t`, `\r`, `\n`, or leading Unicode whitespace before them, `#105`),
    /// while allowing plain signed numeric literals (e.g. `"-3.5"`, `"+1.5"`).
    static func csvEscape(_ text: String) -> String {
        let leadingControl = text.first == "\t" || text.first == "\r" || text.first == "\n"
        var sanitized = flattenLineBreaksAndStripControls(text)
        let trimmedLeading = sanitized.drop(while: { $0.isWhitespace })
        if leadingControl {
            sanitized = "'" + sanitized
        } else if let first = trimmedLeading.first,
                  first == "=" || first == "+" || first == "-" || first == "@" {
            let candidate = String(trimmedLeading).trimmingCharacters(in: .whitespaces)
            if first == "=" || first == "@" || !isPlainNumericLiteral(candidate) {
                sanitized = "'" + sanitized
            }
        }
        let escaped = sanitized.replacingOccurrences(of: "\"", with: "\"\"")
        if escaped.contains(",") || escaped.contains("\"") {
            return "\"\(escaped)\""
        }
        return escaped
    }
}

// MARK: - Sidecar Persistence (Shared by iOS SavedRecordingsStore, macOS TakeHistoryPersistence & Tests)

nonisolated struct TakeSidecarPersistence: Sendable {
    static let maxSidecarBytes = 16 * 1024 * 1024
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
        // Preserve exact existing iOS PHAsset mapping ("/", ":", ".." -> "_") while blocking
        // backslashes, NUL/control characters, whitespace, leading dots, and NAME_MAX overflow.
        var sanitized = key
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        sanitized = String(sanitized.unicodeScalars.map { scalar -> Character in
            if scalar.value < 0x20 || scalar.value == 0x7F || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return "_"
            }
            return Character(scalar)
        })
        while sanitized.hasPrefix(".") {
            sanitized.removeFirst()
        }

        let finalStem: String
        if sanitized.isEmpty || sanitized.utf8.count > 200 {
            finalStem = Self.hashedStem(for: key)
        } else {
            finalStem = sanitized
        }

        let candidate = directoryURL.appendingPathComponent("\(finalStem).json")
        if candidate.standardizedFileURL.deletingLastPathComponent() != directoryURL.standardizedFileURL {
            return directoryURL.appendingPathComponent("\(Self.hashedStem(for: key)).json")
        }
        return candidate
    }

    func exists(for key: String) -> Bool {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let url = fileURL(for: key)
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]),
              values.isSymbolicLink != true,
              values.isRegularFile == true,
              let size = values.fileSize,
              size >= 0,
              size <= Self.maxSidecarBytes else {
            return false
        }
        return true
    }

    @discardableResult
    func save(_ record: TakeTranscriptRecord, for key: String) -> Bool {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(record)
            let destination = fileURL(for: key)
            #if os(iOS)
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: destination, options: .atomic)
            #endif
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            return true
        } catch {
            return false
        }
    }

    func load(for key: String) -> TakeTranscriptRecord? {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let url = fileURL(for: key)
        // Fail closed: require a regular non-symlink file within maxSidecarBytes before reading into memory.
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]),
              values.isSymbolicLink != true,
              values.isRegularFile == true,
              let size = values.fileSize,
              size >= 0,
              size <= Self.maxSidecarBytes else {
            return nil
        }
        guard let data = try? Data(contentsOf: url),
              data.count <= Self.maxSidecarBytes else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(TakeTranscriptRecord.self, from: data)
    }

    func delete(for key: String) {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try? FileManager.default.removeItem(at: fileURL(for: key))
    }

    /// Writes a temporary export into a unique per-export `UUID()` directory to prevent cross-export collisions (`#100`).
    func writeTemporaryExport(
        record: TakeTranscriptRecord,
        format: TakeExportFormat,
        frameRate: Int = 30,
        roughCutOptions: RoughCutOptions? = nil,
        transcriptOptions: TranscriptExportOptions? = nil,
        rootDirectory: URL? = nil
    ) -> URL? {
        let filename = format.suggestedFilename(baseTitle: record.scriptTitle)
        let rootDir = rootDirectory ?? Self.temporaryExportsRootDirectory
        let exportDir = rootDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: rootDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootDir.path)
            try FileManager.default.createDirectory(
                at: exportDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let destination = exportDir.appendingPathComponent(filename)
            let data = format.renderData(
                record: record,
                frameRate: frameRate,
                roughCutOptions: roughCutOptions,
                transcriptOptions: transcriptOptions
            )
            #if os(iOS)
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: destination, options: .atomic)
            #endif
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: exportDir)
            return nil
        }
    }

    static var temporaryExportsRootDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteTakeExports", isDirectory: true)
    }

    /// Prunes stale temporary export directories older than `maxAge` seconds so abandoned shares never accumulate.
    static func pruneStaleTemporaryExports(
        olderThan maxAge: TimeInterval = 3_600,
        now: Date = Date(),
        in root: URL? = nil
    ) {
        let targetRoot = root ?? temporaryExportsRootDirectory
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: targetRoot,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = now.addingTimeInterval(-max(0, maxAge))
        for child in children {
            let values = try? child.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let modified = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            if modified < cutoff {
                try? FileManager.default.removeItem(at: child)
            }
        }
    }

    private static func hashedStem(for key: String) -> String {
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: Data(key.utf8))
        return "key-" + digest.map { String(format: "%02x", $0) }.joined()
        #else
        return "key-\(abs(key.hashValue))"
        #endif
    }
}
