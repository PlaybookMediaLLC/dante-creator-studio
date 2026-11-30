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

    nonisolated var id: String { rawValue }

    nonisolated var label: String {
        switch self {
        case .srt:         return "SubRip Captions (.srt)"
        case .vtt:         return "WebVTT Captions (.vtt)"
        case .fcpxml:      return "Final Cut Pro Markers (.fcpxml)"
        case .edl:         return "DaVinci Resolve Markers (.edl)"
        case .premiereCSV: return "Premiere Pro Markers (.csv)"
        }
    }

    nonisolated var shortLabel: String {
        switch self {
        case .srt:         return ".SRT"
        case .vtt:         return ".VTT"
        case .fcpxml:      return "FCPXML"
        case .edl:         return "EDL"
        case .premiereCSV: return "CSV"
        }
    }

    nonisolated var fileExtension: String {
        switch self {
        case .srt:         return "srt"
        case .vtt:         return "vtt"
        case .fcpxml:      return "fcpxml"
        case .edl:         return "edl"
        case .premiereCSV: return "csv"
        }
    }

    nonisolated func suggestedFilename(baseTitle: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let filtered = baseTitle.unicodeScalars
            .map { allowed.contains($0) ? Character($0) : "-" }
        let collapsed = String(filtered)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
        let stem = collapsed.isEmpty ? "dante-take" : String(collapsed.prefix(48))
        return "\(stem).\(fileExtension)"
    }

    nonisolated func render(record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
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

// MARK: - Caption Exporter (.srt / .vtt)

struct CaptionCue: Equatable, Sendable {
    let index: Int
    let startSeconds: Double
    let endSeconds: Double
    let lines: [String]
}

enum CaptionExporter {
    nonisolated static func buildCues(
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
            let start = max(0, first.startSeconds.isFinite ? first.startSeconds : 0)
            let endRaw = last.endSeconds.isFinite ? last.endSeconds : start
            let end = max(start + 0.4, endRaw)
            cues.append(CaptionCue(index: cues.count + 1, startSeconds: start, endSeconds: end, lines: wrapped))
            bucket.removeAll(keepingCapacity: true)
            bucketCharCount = 0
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

        // Ensure consecutive cues never overlap in time
        var normalized: [CaptionCue] = []
        normalized.reserveCapacity(cues.count)
        for i in 0..<cues.count {
            var cue = cues[i]
            if i + 1 < cues.count, cue.endSeconds > cues[i + 1].startSeconds {
                let adjustedEnd = max(cue.startSeconds + 0.2, cues[i + 1].startSeconds - 0.02)
                cue = CaptionCue(index: cue.index, startSeconds: cue.startSeconds, endSeconds: adjustedEnd, lines: cue.lines)
            }
            normalized.append(cue)
        }
        return normalized
    }

    nonisolated static func exportSRT(from record: TakeTranscriptRecord, cleanPassOnly: Bool = true) -> String {
        let cues = buildCues(from: record, cleanPassOnly: cleanPassOnly)
        return cues.map { cue in
            """
            \(cue.index)
            \(formatSRTTimestamp(cue.startSeconds)) --> \(formatSRTTimestamp(cue.endSeconds))
            \(cue.lines.joined(separator: "\n"))
            """
        }.joined(separator: "\n\n") + (cues.isEmpty ? "" : "\n")
    }

    nonisolated static func exportVTT(from record: TakeTranscriptRecord, cleanPassOnly: Bool = true) -> String {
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

    nonisolated static func formatSRTTimestamp(_ seconds: Double) -> String {
        formatSubtitleTimestamp(seconds, millisecondSeparator: ",")
    }

    nonisolated static func formatVTTTimestamp(_ seconds: Double) -> String {
        formatSubtitleTimestamp(seconds, millisecondSeparator: ".")
    }

    private nonisolated static func formatSubtitleTimestamp(_ seconds: Double, millisecondSeparator: String) -> String {
        let safeSeconds = seconds.isFinite ? max(0, min(seconds, 359_999.0)) : 0
        let totalMillis = max(0, Int((safeSeconds * 1000.0).rounded()))
        let hours = totalMillis / 3_600_000
        let minutes = (totalMillis % 3_600_000) / 60_000
        let secs = (totalMillis % 60_000) / 1_000
        let millis = totalMillis % 1_000
        return String(format: "%02d:%02d:%02d%@%03d", hours, minutes, secs, millisecondSeparator, millis)
    }

    private nonisolated static func wrapWords(_ words: [String], maxCharsPerLine: Int, maxLines: Int) -> [String] {
        var lines: [String] = []
        var current = ""
        for word in words {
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

    private nonisolated static func endsSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]")).last else {
            return false
        }
        return last == "." || last == "!" || last == "?" || last == "。" || last == "！" || last == "？"
    }
}

// MARK: - NLE Marker Exporter (Final Cut Pro XML, DaVinci Resolve EDL, Premiere Pro CSV)

enum NLEMarkerExporter {
    private nonisolated static let supportedFCPXMLRates = [24, 25, 30, 50, 60]

    private nonisolated static func snappedFCPXMLFrameRate(_ frameRate: Int) -> Int {
        supportedFCPXMLRates.min { abs($0 - frameRate) < abs($1 - frameRate) } ?? 30
    }

    private nonisolated static func safeFrameCount(seconds: Double, fps: Int) -> Int {
        guard seconds.isFinite else { return 0 }
        let clampedSeconds = max(0, min(seconds, 86_399.0))
        return max(0, Int((clampedSeconds * Double(max(1, fps))).rounded()))
    }

    private nonisolated static func chapterPriority(for kind: TakeMarkerKind) -> Int {
        switch kind {
        case .chapter:       return 3
        case .pageBreak:     return 2
        case .goodTakeStart: return 1
        default:             return 0
        }
    }

    nonisolated static func exportFCPXML(from record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        let fps = snappedFCPXMLFrameRate(frameRate)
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
            let startFrames = safeFrameCount(seconds: marker.timestampSeconds, fps: fps)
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

        let durationFrames = safeFrameCount(seconds: record.durationSeconds, fps: fps)
        let totalFrames = max(fps, max(durationFrames, maxMarkerEndFrames))
        let titleEscaped = xmlEscape(record.scriptTitle)

        var markerLines: [String] = []
        for marker in sortedMarkers {
            let startFrames = safeFrameCount(seconds: marker.timestampSeconds, fps: fps)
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

    nonisolated static func exportDaVinciEDL(from record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        let fps = max(24, min(60, frameRate))
        let safeTitle = sanitizeEDLText(record.scriptTitle, maxLength: 120).uppercased()
        var lines: [String] = [
            "TITLE: \(safeTitle.isEmpty ? "UNTITLED TAKE" : safeTitle)",
            "FCM: NON-DROP FRAME",
            ""
        ]

        // Sort chronologically and deduplicate colliding markers at the same quantized frame (highest priority wins)
        let sortedMarkers = record.markers.sorted { lhs, rhs in
            if lhs.timestampSeconds != rhs.timestampSeconds {
                return lhs.timestampSeconds < rhs.timestampSeconds
            }
            return chapterPriority(for: lhs.kind) > chapterPriority(for: rhs.kind)
        }
        var emittedFrames = Set<Int>()
        var eventIndex = 0

        for marker in sortedMarkers {
            let inFrame = safeFrameCount(seconds: marker.timestampSeconds, fps: fps)
            guard emittedFrames.insert(inFrame).inserted else { continue }
            eventIndex += 1
            if eventIndex > 999 { break }

            let eventNum = String(format: "%03d", eventIndex)
            let tcIn = formatSMPTEFrames(inFrame, fps: fps)
            let tcOut = formatSMPTEFrames(inFrame + 1, fps: fps)
            let color: String
            switch marker.kind {
            case .retake:        color = "ResolveColorRed"
            case .goodTakeStart: color = "ResolveColorGreen"
            case .chapter:       color = "ResolveColorBlue"
            case .pageBreak:     color = "ResolveColorBlue"
            case .stageCue:      color = "ResolveColorYellow"
            case .manual:        color = "ResolveColorCyan"
            }
            let safeLabel = sanitizeEDLText(marker.label, maxLength: 120)
            lines.append("\(eventNum)  001      V     C        \(tcIn) \(tcOut) \(tcIn) \(tcOut)")
            lines.append(" |C:\(color) |M:\(safeLabel) |D:1")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    nonisolated static func exportPremiereCSV(from record: TakeTranscriptRecord, frameRate: Int = 30) -> String {
        let fps = max(24, min(60, frameRate))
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

    nonisolated static func formatSMPTE(_ seconds: Double, fps: Int) -> String {
        let safeFPS = max(1, fps)
        let totalFrames = safeFrameCount(seconds: seconds, fps: safeFPS)
        return formatSMPTEFrames(totalFrames, fps: safeFPS)
    }

    private nonisolated static func formatSMPTEFrames(_ totalFrames: Int, fps: Int) -> String {
        let safeFPS = max(1, fps)
        let clampedFrames = max(0, totalFrames)
        let frames = clampedFrames % safeFPS
        let totalSeconds = clampedFrames / safeFPS
        let secs = totalSeconds % 60
        let minutes = (totalSeconds / 60) % 60
        let hours = (totalSeconds / 3600) % 24
        return String(format: "%02d:%02d:%02d:%02d", hours, minutes, secs, frames)
    }

    private nonisolated static func xmlEscape(_ text: String) -> String {
        // Strip XML 1.0 illegal control characters before entity escaping
        let filteredScalars = text.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v == 0x09 || v == 0x0A || v == 0x0D
                || (v >= 0x20 && v <= 0xD7FF)
                || (v >= 0xE000 && v <= 0xFFFD)
                || (v >= 0x10000 && v <= 0x10FFFF)
        }
        return String(String.UnicodeScalarView(filteredScalars))
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private nonisolated static func sanitizeEDLText(_ text: String, maxLength: Int) -> String {
        let cleaned = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "|", with: "-")
        let scalars = cleaned.unicodeScalars.filter { $0.value >= 0x20 }
        let compact = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if compact.count > maxLength {
            return String(compact.prefix(maxLength))
        }
        return compact
    }

    private nonisolated static func isPlainNumericLiteral(_ text: String) -> Bool {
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

    private nonisolated static func csvEscape(_ text: String) -> String {
        let normalizedWhitespace = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        let safeScalars = normalizedWhitespace.unicodeScalars.filter { $0.value >= 0x20 }
        var sanitized = String(String.UnicodeScalarView(safeScalars))
            .trimmingCharacters(in: .whitespaces)
        if let first = sanitized.first, first == "=" || first == "@" || first == "+" || first == "-" {
            // Neutralize spreadsheet CSV formula injection across all four trigger prefixes
            // while allowing plain signed numeric literals (e.g. "-3", "+1.5").
            if first == "=" || first == "@" || !isPlainNumericLiteral(sanitized) {
                sanitized = "'" + sanitized
            }
        }
        let escaped = sanitized.replacingOccurrences(of: "\"", with: "\"\"")
        if escaped.contains(",") || escaped.contains("\"") || escaped.contains("\n") || escaped.contains("\r") {
            return "\"\(escaped)\""
        }
        return escaped
    }
}

// MARK: - Sidecar Persistence (Shared by iOS SavedRecordingsStore & Tests)

struct TakeSidecarPersistence: Sendable {
    let directoryURL: URL

    nonisolated init(directoryURL: URL? = nil) {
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

    nonisolated func fileURL(for key: String) -> URL {
        let safeName = key
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        return directoryURL.appendingPathComponent("\(safeName).json")
    }

    @discardableResult
    nonisolated func save(_ record: TakeTranscriptRecord, for key: String) -> Bool {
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

    nonisolated func load(for key: String) -> TakeTranscriptRecord? {
        guard !key.isEmpty, let data = try? Data(contentsOf: fileURL(for: key)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(TakeTranscriptRecord.self, from: data)
    }

    nonisolated func delete(for key: String) {
        guard !key.isEmpty else { return }
        try? FileManager.default.removeItem(at: fileURL(for: key))
    }

    nonisolated func writeTemporaryExport(
        record: TakeTranscriptRecord,
        format: TakeExportFormat,
        frameRate: Int = 30
    ) -> URL? {
        let filename = format.suggestedFilename(baseTitle: record.scriptTitle)
        let exportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteTakeExports", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
            let destination = exportDir.appendingPathComponent(filename)
            let content = format.render(record: record, frameRate: frameRate)
            try content.write(to: destination, atomically: true, encoding: .utf8)
            return destination
        } catch {
            return nil
        }
    }
}
