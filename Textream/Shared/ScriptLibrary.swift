//
//  ScriptLibrary.swift
//  Dante for Creators
//

import Foundation

struct ScriptMetrics: Equatable, Sendable {
    nonisolated static let defaultWPM = 150
    nonisolated static let minWPM = 90
    nonisolated static let maxWPM = 240

    let spokenWordCount: Int
    let characterCount: Int
    let estimatedSeconds: Int
    let targetWPM: Int

    var formattedDuration: String {
        Self.formattedDuration(seconds: estimatedSeconds)
    }

    var summaryLabel: String {
        let wordUnit = spokenWordCount == 1 ? "word" : "words"
        if spokenWordCount == 0 {
            return "0 words"
        }
        return "\(spokenWordCount) \(wordUnit) · ~\(formattedDuration)"
    }

    nonisolated static func clampedWPM(_ wpm: Int) -> Int {
        min(max(wpm, minWPM), maxWPM)
    }

    static func measure(text: String, wordsPerMinute: Int = defaultWPM) -> ScriptMetrics {
        let safeWPM = clampedWPM(wordsPerMinute)
        let prompt = PromptScript(text)
        var spokenCount = 0
        var effectiveWordEquivalents = 0.0
        for word in prompt.words where !word.isAnnotation {
            spokenCount += 1
            if word.text.count == 1, word.text.unicodeScalars.first?.isPromptCJK == true {
                // CJK speech averages ~300 characters/min (~0.5 word-equivalents at 150 WPM) (#99)
                effectiveWordEquivalents += 0.5
            } else {
                effectiveWordEquivalents += 1.0
            }
        }
        let seconds: Int
        if spokenCount == 0 {
            seconds = 0
        } else {
            seconds = max(1, Int((effectiveWordEquivalents / Double(safeWPM) * 60.0).rounded()))
        }
        return ScriptMetrics(
            spokenWordCount: spokenCount,
            characterCount: text.count,
            estimatedSeconds: seconds,
            targetWPM: safeWPM
        )
    }

    static func measure(pages: [String], wordsPerMinute: Int = defaultWPM) -> ScriptMetrics {
        measure(text: pages.joined(separator: "\n\n"), wordsPerMinute: wordsPerMinute)
    }

    nonisolated static func formattedDuration(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let remainder = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainder)
        }
        return String(format: "%d:%02d", minutes, remainder)
    }
}

nonisolated struct DanteScript: Identifiable, Codable, Equatable, Sendable {
    /// Deterministic seed ID for the built-in Welcome script so fresh installs on
    /// Mac, iPhone, and iPad never synthesize duplicate pinned welcome scripts on first sync.
    static let welcomeScriptID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    static let welcomeSeedEpoch = Date(timeIntervalSince1970: 0)

    var id: UUID
    var title: String
    var pages: [String]
    var presetID: CreatorPresetID?
    var targetWPM: Int
    var isPinned: Bool
    var folderID: UUID?
    var localeIdentifier: String?
    var speakerVoiceAssignments: [String: SpeakerVoiceAssignment]?
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?

    init(
        id: UUID = UUID(),
        title: String,
        pages: [String],
        presetID: CreatorPresetID? = nil,
        targetWPM: Int = ScriptMetrics.defaultWPM,
        isPinned: Bool = false,
        folderID: UUID? = nil,
        localeIdentifier: String? = nil,
        speakerVoiceAssignments: [String: SpeakerVoiceAssignment]? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.pages = pages.isEmpty ? [""] : pages
        self.presetID = presetID
        self.targetWPM = min(max(targetWPM, 90), 240)
        self.isPinned = isPinned
        self.folderID = folderID
        self.localeIdentifier = localeIdentifier
        self.speakerVoiceAssignments = speakerVoiceAssignments
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    var isDeleted: Bool {
        deletedAt != nil
    }

    /// Monotonic revision timestamp used for last-write-wins cross-device conflict resolution.
    var syncTimestamp: Date {
        if let deletedAt {
            return max(updatedAt, deletedAt)
        }
        return updatedAt
    }

    /// Returns a monotonic local mutation timestamp that is guaranteed strictly newer than
    /// `existing` even when another device's wall clock is slightly ahead.
    static func nextMonotonicTimestamp(after existing: Date?, now: Date = Date()) -> Date {
        guard let existing else { return now }
        let minimumNext = existing.addingTimeInterval(0.001)
        return max(now, minimumNext)
    }

    /// Canonical tie-breaker key ensuring `DanteScript.merge(local: a, remote: b)` is
    /// strictly commutative when both sides share an identical `syncTimestamp` and deletion state.
    private var canonicalTieBreakerKey: String {
        let joinedPages = pages.joined(separator: "\u{1F}")
        let assignmentsKey: String = (speakerVoiceAssignments ?? [:])
            .sorted(by: { $0.key < $1.key })
            .map { role, assignment in
                switch assignment {
                case .humanRole:
                    return "\(role)=human"
                case .syntheticStockVoice(let voiceID, let displayName):
                    return "\(role)=synth:\(voiceID):\(displayName)"
                }
            }
            .joined(separator: "\u{1F}")
        return "\(title)\u{1E}\(joinedPages)\u{1E}\(targetWPM)\u{1E}\(isPinned ? "1" : "0")\u{1E}\(presetID?.rawValue ?? "")\u{1E}\(folderID?.uuidString ?? "")\u{1E}\(localeIdentifier ?? "")\u{1E}\(assignmentsKey)"
    }

    /// Deterministically merges local and remote script snapshots using last-write-wins
    /// per script ID while preserving soft-delete tombstones within `tombstoneRetentionDays`.
    static func merge(
        local: [DanteScript],
        remote: [DanteScript],
        now: Date = Date(),
        tombstoneRetentionDays: Int = 30
    ) -> [DanteScript] {
        var byID: [UUID: DanteScript] = [:]
        for script in local {
            byID[script.id] = script
        }
        for incoming in remote {
            if let existing = byID[incoming.id] {
                if incoming.syncTimestamp > existing.syncTimestamp {
                    byID[incoming.id] = incoming
                } else if incoming.syncTimestamp == existing.syncTimestamp {
                    if incoming.isDeleted != existing.isDeleted {
                        if incoming.isDeleted {
                            byID[incoming.id] = incoming
                        }
                    } else if incoming.canonicalTieBreakerKey > existing.canonicalTieBreakerKey {
                        byID[incoming.id] = incoming
                    }
                }
            } else {
                byID[incoming.id] = incoming
            }
        }
        let cutoff = now.addingTimeInterval(-Double(max(1, tombstoneRetentionDays)) * 86_400)
        let retained = byID.values.filter { script in
            guard let deletedAt = script.deletedAt else { return true }
            return deletedAt >= cutoff
        }
        return ScriptLibraryPersistence.sorted(Array(retained))
    }

    var combinedText: String {
        pages.joined(separator: "\n\n")
    }

    @MainActor
    var metrics: ScriptMetrics {
        ScriptMetrics.measure(pages: pages, wordsPerMinute: targetWPM)
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let firstLine = pages
            .lazy
            .flatMap { $0.components(separatedBy: .newlines) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        if let firstLine, !firstLine.isEmpty {
            return firstLine.count > 36 ? String(firstLine.prefix(36)) + "…" : firstLine
        }
        return "Untitled Script"
    }

    var previewSnippet: String {
        let joined = pages.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? ""
        let collapsed = joined
            .replacingOccurrences(of: "\n", with: " ")
            .split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            .prefix(14)
            .joined(separator: " ")
        return collapsed.isEmpty ? "Empty script" : collapsed
    }

    static func welcomeScript(forMac: Bool) -> DanteScript {
        if forMac {
            return DanteScript(
                id: welcomeScriptID,
                title: "Welcome to Dante",
                pages: [
                    """
                    Welcome to Dante for Creators! Your studio teleprompter sits right below your camera so you stay connected with your audience. [smile]

                    Smart Follow tracks every word you speak in real time. Pause naturally, ad-lib a quick thought, skip ahead, or re-read a line—Dante finds your place automatically without throwing off your delivery. [pause]

                    Use [brackets] for stage cues like [look at camera] or [pause]. Dante displays them for you while skipping them during voice tracking.

                    Switch between YouTube Studio, Shorts / Reels, Podcast, and Keynote presets anytime, or enable On-Device AI models in Settings for 100% offline speech tracking. [nod]
                    """
                ],
                presetID: .youtubeStudio,
                targetWPM: 150,
                isPinned: true,
                createdAt: welcomeSeedEpoch,
                updatedAt: welcomeSeedEpoch
            )
        } else {
            return DanteScript(
                id: welcomeScriptID,
                title: "Welcome to Dante",
                pages: [
                    """
                    Welcome to Dante for Creators. [smile]

                    Read naturally and Smart Follow tracks every word you speak—even if you pause, improvise, or re-read a sentence.

                    In Record mode, your camera stays full screen while this script floats right beside the lens. Your script never appears in the saved video. [pause]
                    """
                ],
                presetID: .shortsReels,
                targetWPM: 165,
                isPinned: true,
                createdAt: welcomeSeedEpoch,
                updatedAt: welcomeSeedEpoch
            )
        }
    }
}

nonisolated struct ScriptLibraryPersistence: Sendable {
    let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = base
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("scripts.json")
        }
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let fractional = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string) {
                return fractional
            }
            if let standard = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(string) {
                return standard
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date string: \(string)"
            )
        }
        return decoder
    }

    func load() -> [DanteScript] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = Self.makeDecoder()
        guard let scripts = try? decoder.decode([DanteScript].self, from: data) else {
            return []
        }
        return Self.sorted(scripts)
    }

    @discardableResult
    func save(_ scripts: [DanteScript]) -> Bool {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = Self.makeEncoder()
            let data = try encoder.encode(scripts)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func sorted(_ scripts: [DanteScript]) -> [DanteScript] {
        scripts.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned && !rhs.isPinned
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.createdAt > rhs.createdAt
        }
    }

    static func filtered(_ scripts: [DanteScript], query: String) -> [DanteScript] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return sorted(scripts) }
        let isMultilineQuery = trimmed.contains(where: \.isNewline)
        let matched = scripts.filter { script in
            if script.displayTitle.localizedCaseInsensitiveContains(trimmed) {
                return true
            }
            if isMultilineQuery {
                return script.combinedText.localizedCaseInsensitiveContains(trimmed)
            }
            return script.pages.contains { $0.localizedCaseInsensitiveContains(trimmed) }
        }
        return sorted(matched)
    }
}
