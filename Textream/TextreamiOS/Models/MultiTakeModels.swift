//
//  MultiTakeModels.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Scene-by-scene multi-take recording models, filename allowlist validation,
//  and deterministic per-page scene splitting for Teleprompter & Talking Points.
//

import Foundation

nonisolated enum MultiTakeFilenameValidator {
    /// Strict allowlist for staged take filenames: UUID-style hex/hyphen stem + lowercase `.mov`.
    /// Rejects path separators (`/`, `\`, `:`), null bytes, relative traversal (`..`), and any other extension.
    static func isValid(_ filename: String) -> Bool {
        guard !filename.isEmpty,
              filename.hasSuffix(".mov"),
              !filename.contains("/"),
              !filename.contains("\\"),
              !filename.contains(":"),
              !filename.contains("\0"),
              !filename.contains("..") else {
            return false
        }
        let stem = String(filename.dropLast(4))
        guard !stem.isEmpty, stem.count <= 64 else { return false }
        return stem.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x46) // A-F
                || (v >= 0x61 && v <= 0x66) // a-f
                || v == 0x2D                // -
        }
    }
}

nonisolated struct RecordingScene: Identifiable, Equatable, Codable, Hashable, Sendable {
    let id: UUID
    let index: Int
    let title: String
    let rawText: String
    let spokenText: String
    let targetDurationSeconds: Int?
    let sourcePageIndex: Int
    let sourceRangeInPage: Range<Int>

    init(
        id: UUID = UUID(),
        index: Int,
        title: String,
        rawText: String,
        spokenText: String,
        targetDurationSeconds: Int? = nil,
        sourcePageIndex: Int = 0,
        sourceRangeInPage: Range<Int>
    ) {
        self.id = id
        self.index = index
        self.title = title
        self.rawText = rawText
        self.spokenText = spokenText
        self.targetDurationSeconds = targetDurationSeconds
        self.sourcePageIndex = sourcePageIndex
        self.sourceRangeInPage = sourceRangeInPage
    }
}

nonisolated struct RecordedSceneTake: Identifiable, Equatable, Codable, Hashable, Sendable {
    let id: UUID
    let sceneID: UUID
    let takeNumber: Int
    let relativeFilename: String
    let recordedAt: Date
    let durationSeconds: Double
    let transcriptRecord: TakeTranscriptRecord?
    var isKeeper: Bool

    init(
        id: UUID = UUID(),
        sceneID: UUID,
        takeNumber: Int,
        relativeFilename: String,
        recordedAt: Date = Date(),
        durationSeconds: Double,
        transcriptRecord: TakeTranscriptRecord? = nil,
        isKeeper: Bool = true
    ) throws {
        guard MultiTakeFilenameValidator.isValid(relativeFilename) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "Invalid staged take filename: \(relativeFilename)"
                )
            )
        }
        self.id = id
        self.sceneID = sceneID
        self.takeNumber = max(1, takeNumber)
        self.relativeFilename = relativeFilename
        self.recordedAt = recordedAt
        self.durationSeconds = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        self.transcriptRecord = transcriptRecord
        self.isKeeper = isKeeper
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case sceneID
        case takeNumber
        case relativeFilename
        case recordedAt
        case durationSeconds
        case transcriptRecord
        case isKeeper
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let sceneID = try container.decode(UUID.self, forKey: .sceneID)
        let takeNumber = try container.decode(Int.self, forKey: .takeNumber)
        let relativeFilename = try container.decode(String.self, forKey: .relativeFilename)
        guard MultiTakeFilenameValidator.isValid(relativeFilename) else {
            throw DecodingError.dataCorruptedError(
                forKey: .relativeFilename,
                in: container,
                debugDescription: "Rejected unsafe staged take filename."
            )
        }
        let recordedAt = try container.decode(Date.self, forKey: .recordedAt)
        let durationSeconds = try container.decode(Double.self, forKey: .durationSeconds)
        let transcriptRecord = try container.decodeIfPresent(TakeTranscriptRecord.self, forKey: .transcriptRecord)
        let isKeeper = try container.decode(Bool.self, forKey: .isKeeper)

        self.id = id
        self.sceneID = sceneID
        self.takeNumber = max(1, takeNumber)
        self.relativeFilename = relativeFilename
        self.recordedAt = recordedAt
        self.durationSeconds = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        self.transcriptRecord = transcriptRecord
        self.isKeeper = isKeeper
    }
}

nonisolated struct MultiTakeSession: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    let scriptTitle: String
    let createdAt: Date
    var scenes: [RecordingScene]
    var takesBySceneID: [UUID: [RecordedSceneTake]]

    init(
        id: UUID = UUID(),
        scriptTitle: String,
        createdAt: Date = Date(),
        scenes: [RecordingScene],
        takesBySceneID: [UUID: [RecordedSceneTake]] = [:]
    ) {
        self.id = id
        self.scriptTitle = scriptTitle
        self.createdAt = createdAt
        self.scenes = scenes
        self.takesBySceneID = takesBySceneID
    }

    func takes(for sceneID: UUID) -> [RecordedSceneTake] {
        takesBySceneID[sceneID] ?? []
    }

    func keeperTake(for sceneID: UUID) -> RecordedSceneTake? {
        let takes = takes(for: sceneID)
        return takes.first(where: \.isKeeper) ?? takes.last
    }

    func orderedKeeperTakes() -> [(scene: RecordingScene, take: RecordedSceneTake)] {
        scenes.compactMap { scene in
            guard let keeper = keeperTake(for: scene.id) else { return nil }
            return (scene: scene, take: keeper)
        }
    }

    var completedSceneCount: Int {
        scenes.filter { keeperTake(for: $0.id) != nil }.count
    }

    var totalKeeperDurationSeconds: Double {
        orderedKeeperTakes().reduce(0) { $0 + max(0, $1.take.durationSeconds) }
    }

    var nextTakeNumberBySceneID: [UUID: Int] {
        var result: [UUID: Int] = [:]
        for scene in scenes {
            let maxTake = takes(for: scene.id).map(\.takeNumber).max() ?? 0
            result[scene.id] = maxTake + 1
        }
        return result
    }
}

nonisolated enum RecordingSceneBuilder {
    static func buildScenes(
        pages: [String],
        displayMode: PrompterDisplayMode,
        targetWPM: Int = ScriptMetrics.defaultWPM,
        defaultCardSeconds: Int = 20
    ) -> [RecordingScene] {
        let normalizedPages = pages.map { PromptInlineEditor.normalizeLineEndings($0) }
        let nonEmptyPageIndices = normalizedPages.indices.filter {
            !normalizedPages[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !nonEmptyPageIndices.isEmpty else { return [] }

        switch displayMode {
        case .talkingPoints:
            let deck = TalkingPointsParser.parse(
                pages: normalizedPages,
                targetWPM: targetWPM,
                defaultCardSeconds: defaultCardSeconds
            )
            return deck.cards.enumerated().map { idx, card in
                let pageText = normalizedPages.indices.contains(card.sourcePageIndex)
                    ? normalizedPages[card.sourcePageIndex]
                    : ""
                let clampedStart = max(0, min(card.rawSourceStartOffset, pageText.count))
                let clampedEnd = max(clampedStart, min(card.rawSourceEndOffset, pageText.count))
                let rawSlice: String = {
                    guard clampedEnd > clampedStart else { return card.headline }
                    let sIdx = pageText.index(pageText.startIndex, offsetBy: clampedStart)
                    let eIdx = pageText.index(pageText.startIndex, offsetBy: clampedEnd)
                    return String(pageText[sIdx..<eIdx])
                }()
                let title = card.sectionTitle.map { "\($0) — \(card.headline)" } ?? card.headline
                return RecordingScene(
                    index: idx,
                    title: truncatedTitle(title, fallbackIndex: idx),
                    rawText: rawSlice,
                    spokenText: card.spokenText,
                    targetDurationSeconds: card.targetDurationSeconds,
                    sourcePageIndex: card.sourcePageIndex,
                    sourceRangeInPage: clampedStart..<clampedEnd
                )
            }

        case .teleprompter:
            if nonEmptyPageIndices.count > 1 {
                return nonEmptyPageIndices.enumerated().map { sceneIdx, pageIdx in
                    let page = normalizedPages[pageIdx]
                    let cleanSpoken = cleanSpokenText(from: page)
                    return RecordingScene(
                        index: sceneIdx,
                        title: sceneTitle(for: page, fallbackIndex: sceneIdx),
                        rawText: page,
                        spokenText: cleanSpoken,
                        targetDurationSeconds: nil,
                        sourcePageIndex: pageIdx,
                        sourceRangeInPage: 0..<page.count
                    )
                }
            }

            // Single-page teleprompter: split on blank lines (\n\n+) or horizontal rules (`---`).
            let pageIdx = nonEmptyPageIndices[0]
            let page = normalizedPages[pageIdx]
            let chunks = splitTeleprompterSinglePage(page)
            if chunks.isEmpty {
                return [
                    RecordingScene(
                        index: 0,
                        title: sceneTitle(for: page, fallbackIndex: 0),
                        rawText: page,
                        spokenText: cleanSpokenText(from: page),
                        targetDurationSeconds: nil,
                        sourcePageIndex: pageIdx,
                        sourceRangeInPage: 0..<page.count
                    )
                ]
            }
            return chunks.enumerated().map { idx, chunk in
                let title = chunk.heading ?? sceneTitle(for: chunk.rawText, fallbackIndex: idx)
                return RecordingScene(
                    index: idx,
                    title: truncatedTitle(title, fallbackIndex: idx),
                    rawText: chunk.rawText,
                    spokenText: cleanSpokenText(from: chunk.rawText),
                    targetDurationSeconds: nil,
                    sourcePageIndex: pageIdx,
                    sourceRangeInPage: chunk.range
                )
            }
        }
    }

    private struct PageChunk {
        let heading: String?
        let rawText: String
        let range: Range<Int>
    }

    private static func splitTeleprompterSinglePage(_ normalizedPage: String) -> [PageChunk] {
        // Walk line-by-line tracking exact Swift Character offsets inside normalizedPage.
        struct LineSpan {
            let text: String
            let startOffset: Int
            let endOffset: Int // excludes trailing \n
        }

        var lines: [LineSpan] = []
        var offset = 0
        var lineStartOffset = 0
        var current = ""
        for ch in normalizedPage {
            if ch == "\n" {
                lines.append(LineSpan(text: current, startOffset: lineStartOffset, endOffset: offset))
                offset += 1
                lineStartOffset = offset
                current = ""
            } else {
                current.append(ch)
                offset += 1
            }
        }
        lines.append(LineSpan(text: current, startOffset: lineStartOffset, endOffset: offset))

        var chunks: [PageChunk] = []
        var pendingHeading: String?
        var currentStart: Int?
        var currentEnd: Int = 0
        var currentBodyLines: [String] = []

        func flushChunk() {
            guard let start = currentStart else { return }
            let joined = currentBodyLines.joined(separator: "\n")
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                chunks.append(
                    PageChunk(
                        heading: pendingHeading,
                        rawText: joined,
                        range: start..<max(start, currentEnd)
                    )
                )
            }
            pendingHeading = nil
            currentStart = nil
            currentEnd = 0
            currentBodyLines.removeAll()
        }

        for line in lines {
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || isHorizontalRule(trimmed) {
                flushChunk()
                continue
            }
            if let headingText = parseHeading(trimmed), currentStart == nil {
                pendingHeading = headingText
                // Attach heading line to the start of the upcoming chunk so edits preserve it.
                currentStart = line.startOffset
                currentEnd = line.endOffset
                currentBodyLines.append(line.text)
                continue
            }
            if currentStart == nil {
                currentStart = line.startOffset
            }
            currentEnd = line.endOffset
            currentBodyLines.append(line.text)
        }
        flushChunk()

        return chunks
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        guard let first = trimmed.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        var count = 0
        for ch in trimmed {
            if ch == first {
                count += 1
            } else if ch != " " && ch != "\t" {
                return false
            }
        }
        return count >= 3
    }

    private static func parseHeading(_ trimmed: String) -> String? {
        var hashes = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex, trimmed[idx] == "#", hashes < 6 {
            hashes += 1
            idx = trimmed.index(after: idx)
        }
        guard hashes > 0, idx < trimmed.endIndex, trimmed[idx] == " " else { return nil }
        let title = String(trimmed[trimmed.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : title
    }

    private static func cleanSpokenText(from rawText: String) -> String {
        let stripped = TalkingPointsParser.sanitizeForSpeech(rawText)
        if !stripped.isEmpty { return stripped }
        return PromptScript(rawText).text
    }

    private static func sceneTitle(for text: String, fallbackIndex: Int) -> String {
        let firstNonEmptyLine = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
        if let heading = parseHeading(firstNonEmptyLine) {
            return truncatedTitle(heading, fallbackIndex: fallbackIndex)
        }
        let cleaned = cleanSpokenText(from: firstNonEmptyLine)
        return truncatedTitle(cleaned, fallbackIndex: fallbackIndex)
    }

    private static func truncatedTitle(_ raw: String, fallbackIndex: Int) -> String {
        let compact = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else { return "Scene \(fallbackIndex + 1)" }
        if compact.count <= 42 { return compact }
        return String(compact.prefix(41)).trimmingCharacters(in: .whitespaces) + "…"
    }
}
