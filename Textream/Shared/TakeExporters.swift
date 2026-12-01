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

    static let supportedFrameRates: [Int] = [24, 25, 30, 60]

    static func normalizedFrameRate(_ frameRate: Int) -> Int {
        supportedFrameRates.contains(frameRate) ? frameRate : 30
    }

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

    func suggestedFilename(baseTitle: String, takeNumber: Int? = nil) -> String {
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
        let stem = trimmed.isEmpty ? "dante-take" : String(trimmed.prefix(48))
        let suffix: String
        if let takeNumber, takeNumber > 0 {
            suffix = "-Take-\(takeNumber)"
        } else {
            suffix = ""
        }
        return "\(stem)\(suffix).\(fileExtension)"
    }

    func render(record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        let safeFPS = Self.normalizedFrameRate(frameRate)
        switch self {
        case .srt:
            return CaptionExporter.exportSRT(from: record)
        case .vtt:
            return CaptionExporter.exportVTT(from: record)
        case .fcpxml:
            return NLEMarkerExporter.exportFCPXML(from: record, frameRate: safeFPS)
        case .edl:
            return NLEMarkerExporter.exportDaVinciEDL(from: record, frameRate: safeFPS)
        case .premiereCSV:
            return NLEMarkerExporter.exportPremiereCSV(from: record, frameRate: safeFPS)
        }
    }
}

// MARK: - Caption Exporter (.srt / .vtt)

nonisolated struct CaptionCue: Equatable, Sendable {
    let index: Int
    let startSeconds: Double
    let endSeconds: Double
    let lines: [String]
}

nonisolated enum CaptionExporter {
    private static let maxExportSeconds: Double = 86_400.0 * 365.0

    static func buildCues(
        from record: TakeTranscriptRecord,
        maxCharsPerLine: Int = 42,
        maxLines: Int = 2,
        maxCueDuration: Double = 4.5,
        pauseBreakThreshold: Double = 0.9,
        cleanPassOnly: Bool = true
    ) -> [CaptionCue] {
        let words = record.resolvedWordTimings(cleanPassOnly: cleanPassOnly)
        guard !words.isEmpty else { return [] }

        let maxTotalChars = maxCharsPerLine * maxLines
        var cues: [CaptionCue] = []
        var bucket: [WordTimingSample] = []
        var bucketCharCount = 0

        func flushBucket() {
            guard let first = bucket.first, let last = bucket.last else { return }
            let wrapped = wrapWords(bucket.map(\.text), maxCharsPerLine: maxCharsPerLine, maxLines: maxLines)
            bucket.removeAll(keepingCapacity: true)
            bucketCharCount = 0
            guard !wrapped.isEmpty else { return }
            let start = first.startSeconds.isFinite ? max(0, first.startSeconds) : 0
            let rawEnd = last.endSeconds.isFinite ? last.endSeconds : start
            let end = max(start + 0.4, rawEnd)
            cues.append(CaptionCue(index: cues.count + 1, startSeconds: start, endSeconds: end, lines: wrapped))
        }

        for sample in words {
            if let first = bucket.first, let previous = bucket.last {
                let gap = sample.startSeconds - previous.endSeconds
                let projectedChars = bucketCharCount + (bucket.isEmpty ? 0 : 1) + sample.text.count
                let projectedDuration = sample.endSeconds - first.startSeconds
                let previousEndedSentence = endsSentence(previous.text)

                if gap >= pauseBreakThreshold
                    || projectedChars > maxTotalChars
                    || projectedDuration > maxCueDuration
                    || (previousEndedSentence && bucketCharCount >= maxCharsPerLine / 2) {
                    flushBucket()
                }
            }

            bucketCharCount += (bucket.isEmpty ? 0 : 1) + sample.text.count
            bucket.append(sample)
        }
        flushBucket()

        // Ensure consecutive cues are strictly monotonic and never overlap in time.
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
            normalized.append(CaptionCue(index: i + 1, startSeconds: start, endSeconds: end, lines: cue.lines))
            previousEnd = end
        }
        return normalized
    }

    static func exportSRT(from record: TakeTranscriptRecord, cleanPassOnly: Bool = true) -> String {
        let cues = buildCues(from: record, cleanPassOnly: cleanPassOnly)
        return cues.map { cue in
            """
            \(cue.index)
            \(formatSRTTimestamp(cue.startSeconds)) --> \(formatSRTTimestamp(cue.endSeconds))
            \(cue.lines.joined(separator: "\n"))
            """
        }.joined(separator: "\n\n") + (cues.isEmpty ? "" : "\n")
    }

    static func exportVTT(from record: TakeTranscriptRecord, cleanPassOnly: Bool = true) -> String {
        let cues = buildCues(from: record, cleanPassOnly: cleanPassOnly)
        guard !cues.isEmpty else { return "WEBVTT\n" }
        let body = cues.map { cue in
            """
            \(formatVTTTimestamp(cue.startSeconds)) --> \(formatVTTTimestamp(cue.endSeconds))
            \(cue.lines.joined(separator: "\n"))
            """
        }.joined(separator: "\n\n")
        return "WEBVTT\n\n\(body)\n"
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

    private static func wrapWords(_ words: [String], maxCharsPerLine: Int, maxLines: Int) -> [String] {
        var lines: [String] = []
        var current = ""
        for rawWord in words {
            let word = sanitizeCueText(rawWord)
            guard !word.isEmpty else { continue }
            if current.isEmpty {
                current = word
            } else if current.count + 1 + word.count <= maxCharsPerLine || lines.count + 1 >= maxLines {
                current += " " + word
            } else {
                lines.append(current)
                current = word
            }
        }
        if !current.isEmpty {
            lines.append(current)
        }
        return lines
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
        guard let last = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]")).last else {
            return false
        }
        return last == "." || last == "!" || last == "?" || last == "。" || last == "！" || last == "？"
    }
}

// MARK: - NLE Marker Exporter (Final Cut Pro XML, DaVinci Resolve EDL, Premiere Pro CSV)

nonisolated enum NLEMarkerExporter {
    private static let maxExportSeconds: Double = 86_400.0 * 365.0

    private static func safeFrameIndex(_ seconds: Double, fps: Int) -> Int {
        let clamped = seconds.isFinite ? min(max(0, seconds), maxExportSeconds) : 0
        return max(0, Int((clamped * Double(max(1, fps))).rounded()))
    }

    private static func chapterPriority(for kind: TakeMarkerKind) -> Int {
        switch kind {
        case .chapter:       return 3
        case .pageBreak:     return 2
        case .goodTakeStart: return 1
        default:             return 0
        }
    }

    static func exportFCPXML(from record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        let fps = TakeExportFormat.normalizedFrameRate(frameRate)
        let sortedMarkers = record.markers.sorted { lhs, rhs in
            if lhs.timestampSeconds != rhs.timestampSeconds {
                return lhs.timestampSeconds < rhs.timestampSeconds
            }
            return chapterPriority(for: lhs.kind) > chapterPriority(for: rhs.kind)
        }

        // Determine the single winning chapter-marker per quantized start frame
        // (priority: .chapter > .pageBreak > .goodTakeStart) so FCP never receives duplicate chapter-markers at 0s.
        var winningChapterIDByFrame: [Int: UUID] = [:]
        var winningPriorityByFrame: [Int: Int] = [:]
        var maxMarkerEndFrames = 0

        for marker in sortedMarkers {
            let startFrames = safeFrameIndex(marker.timestampSeconds, fps: fps)
            maxMarkerEndFrames = max(maxMarkerEndFrames, startFrames + 1)
            let prio = chapterPriority(for: marker.kind)
            if prio > 0 {
                let existingPrio = winningPriorityByFrame[startFrames] ?? 0
                if prio > existingPrio {
                    winningPriorityByFrame[startFrames] = prio
                    winningChapterIDByFrame[startFrames] = marker.id
                }
            }
        }

        let durationFrames = safeFrameIndex(record.durationSeconds, fps: fps)
        let totalFrames = max(fps, max(durationFrames, maxMarkerEndFrames))
        let titleEscaped = xmlEscape(record.scriptTitle)

        var markerLines: [String] = []
        for marker in sortedMarkers {
            let startFrames = safeFrameIndex(marker.timestampSeconds, fps: fps)
            let valueEscaped = xmlEscape(marker.label)
            let noteEscaped = xmlEscape(marker.kind.displayLabel)
            let isWinningChapter = winningChapterIDByFrame[startFrames] == marker.id
            if isWinningChapter {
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

    static func exportDaVinciEDL(from record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        let fps = TakeExportFormat.normalizedFrameRate(frameRate)
        let safeTitle = sanitizeEDLField(record.scriptTitle, maxLength: 120).uppercased()
        var lines: [String] = [
            "TITLE: \(safeTitle.isEmpty ? "UNTITLED TAKE" : safeTitle)",
            "FCM: NON-DROP FRAME",
            ""
        ]

        // Sort chronologically and deduplicate colliding markers at the same quantized frame (highest priority wins)
        let sortedMarkers = record.markers.sorted { lhs, rhs in
            let lhsFrame = safeFrameIndex(lhs.timestampSeconds, fps: fps)
            let rhsFrame = safeFrameIndex(rhs.timestampSeconds, fps: fps)
            if lhsFrame != rhsFrame {
                return lhsFrame < rhsFrame
            }
            let lhsPriority = chapterPriority(for: lhs.kind)
            let rhsPriority = chapterPriority(for: rhs.kind)
            if lhsPriority != rhsPriority {
                return lhsPriority > rhsPriority
            }
            return lhs.timestampSeconds < rhs.timestampSeconds
        }
        var emittedFrames = Set<Int>()
        var eventIndex = 0

        for marker in sortedMarkers {
            let frameIn = safeFrameIndex(marker.timestampSeconds, fps: fps)
            guard emittedFrames.insert(frameIn).inserted else { continue }
            eventIndex += 1
            if eventIndex > 999 { break }

            let eventNum = String(format: "%03d", eventIndex)
            let tcIn = formatSMPTE(totalFrames: frameIn, fps: fps)
            let tcOut = formatSMPTE(totalFrames: frameIn + 1, fps: fps)
            let color: String
            switch marker.kind {
            case .retake:        color = "ResolveColorRed"
            case .goodTakeStart: color = "ResolveColorGreen"
            case .chapter:       color = "ResolveColorBlue"
            case .pageBreak:     color = "ResolveColorBlue"
            case .stageCue:      color = "ResolveColorYellow"
            case .manual:        color = "ResolveColorCyan"
            }
            let safeLabel = sanitizeEDLField(marker.label, maxLength: 120)
                .replacingOccurrences(of: "|", with: "-")
            lines.append("\(eventNum)  001      V     C        \(tcIn) \(tcOut) \(tcIn) \(tcOut)")
            lines.append(" |C:\(color) |M:\(safeLabel) |D:1")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func exportPremiereCSV(from record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        let fps = TakeExportFormat.normalizedFrameRate(frameRate)
        var lines: [String] = ["Marker Name,Description,In,Out,Duration,Marker Type"]
        for marker in record.markers.sorted(by: { $0.timestampSeconds < $1.timestampSeconds }) {
            let tc = formatSMPTE(marker.timestampSeconds, fps: fps)
            let name = csvEscape(marker.label)
            let desc = csvEscape(marker.kind.displayLabel)
            let markerType = (marker.kind == .chapter || marker.kind == .pageBreak) ? "Chapter" : "Comment"
            lines.append("\(name),\(desc),\(tc),\(tc),00:00:00:00,\(markerType)")
        }
        return lines.joined(separator: "\n") + "\n"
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
            return v >= 0x20 && v != 0x7F && !(0x80...0x9F).contains(v)
        }
        return String(String.UnicodeScalarView(cleaned))
    }

    private static func sanitizeEDLField(_ text: String, maxLength: Int = 120) -> String {
        let compact = flattenLineBreaksAndStripControls(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if compact.count > maxLength {
            return String(compact.prefix(maxLength))
        }
        return compact
    }

    private static func xmlEscape(_ text: String) -> String {
        let flattened = flattenLineBreaksAndStripControls(text)
        let cleanedScalars = flattened.unicodeScalars.filter { scalar in
            let v = scalar.value
            // Reject XML 1.0 illegal non-characters U+FFFE and U+FFFF.
            return v != 0xFFFE && v != 0xFFFF
        }
        return String(String.UnicodeScalarView(cleanedScalars))
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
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

    private static func csvEscape(_ text: String) -> String {
        var sanitized = flattenLineBreaksAndStripControls(text)
        // Neutralize spreadsheet formula injection (CWE-1236) on untrusted marker labels
        // while allowing plain signed numeric literals (e.g. "-3.5", "+1.5").
        let trimmedLeading = sanitized.drop(while: { $0.isWhitespace })
        if let first = trimmedLeading.first, first == "=" || first == "+" || first == "-" || first == "@" {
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
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: fileURL(for: key).path, isDirectory: &isDir)
        return exists && !isDir.boolValue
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
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(record)
            let destination = fileURL(for: key)
            try data.write(to: destination, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            return true
        } catch {
            return false
        }
    }

    func load(for key: String) -> TakeTranscriptRecord? {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = try? Data(contentsOf: fileURL(for: key)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(TakeTranscriptRecord.self, from: data)
    }

    func delete(for key: String) {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try? FileManager.default.removeItem(at: fileURL(for: key))
    }

    func writeTemporaryExport(
        record: TakeTranscriptRecord,
        format: TakeExportFormat,
        frameRate: Int = 30
    ) -> URL? {
        let filename = format.suggestedFilename(baseTitle: record.scriptTitle)
        let exportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteTakeExports", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: exportDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let destination = exportDir.appendingPathComponent(filename)
            let content = format.render(record: record, frameRate: frameRate)
            try content.write(to: destination, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            return destination
        } catch {
            return nil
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
