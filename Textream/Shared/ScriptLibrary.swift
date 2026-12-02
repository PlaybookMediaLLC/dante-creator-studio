//
//  ScriptLibrary.swift
//  Dante for Creators
//

import Foundation

nonisolated struct ScriptMetrics: Equatable, Sendable {
    static let defaultWPM = 150
    static let minWPM = 90
    static let maxWPM = 240

    let spokenWordCount: Int
    let characterCount: Int
    let estimatedSeconds: Int
    let targetWPM: Int

    nonisolated var formattedDuration: String {
        Self.formattedDuration(seconds: estimatedSeconds)
    }

    nonisolated var summaryLabel: String {
        let wordUnit = spokenWordCount == 1 ? "word" : "words"
        if spokenWordCount == 0 {
            return "0 words"
        }
        return "\(spokenWordCount) \(wordUnit) · ~\(formattedDuration)"
    }

    static func clampedWPM(_ wpm: Int) -> Int {
        min(max(wpm, minWPM), maxWPM)
    }

    nonisolated static func measure(text: String, wordsPerMinute: Int = defaultWPM) -> ScriptMetrics {
        let safeWPM = clampedWPM(wordsPerMinute)
        let stats = SectionRuntimeScanner.measureSpokenWords(in: text)
        let seconds = SectionRuntimeScanner.estimatedSeconds(
            spokenWordCount: stats.spokenWordCount,
            effectiveWordEquivalents: stats.effectiveWordEquivalents,
            wordsPerMinute: safeWPM
        )
        return ScriptMetrics(
            spokenWordCount: stats.spokenWordCount,
            characterCount: stats.characterCount,
            estimatedSeconds: seconds,
            targetWPM: safeWPM
        )
    }

    nonisolated static func measure(pages: [String], wordsPerMinute: Int = defaultWPM) -> ScriptMetrics {
        let safeWPM = clampedWPM(wordsPerMinute)
        guard !pages.isEmpty else {
            return ScriptMetrics(
                spokenWordCount: 0,
                characterCount: 0,
                estimatedSeconds: 0,
                targetWPM: safeWPM
            )
        }
        var totalWords = 0
        var totalEquiv = 0.0
        var totalChars = 0
        for page in pages {
            let stats = SectionRuntimeScanner.measureSpokenWords(in: page)
            totalWords += stats.spokenWordCount
            totalEquiv += stats.effectiveWordEquivalents
            totalChars += stats.characterCount
        }
        if pages.count > 1 {
            totalChars += (pages.count - 1) * 2
        }
        let seconds = SectionRuntimeScanner.estimatedSeconds(
            spokenWordCount: totalWords,
            effectiveWordEquivalents: totalEquiv,
            wordsPerMinute: safeWPM
        )
        return ScriptMetrics(
            spokenWordCount: totalWords,
            characterCount: totalChars,
            estimatedSeconds: seconds,
            targetWPM: safeWPM
        )
    }

    static func formattedDuration(seconds: Int) -> String {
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

// MARK: - Folders / Projects

nonisolated enum FolderColorToken: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case blue
    case purple
    case emerald
    case amber
    case rose
    case slate

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .blue:    return "Blue"
        case .purple:  return "Purple"
        case .emerald: return "Emerald"
        case .amber:   return "Amber"
        case .rose:    return "Rose"
        case .slate:   return "Slate"
        }
    }

    nonisolated var label: String { displayName }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? Self.blue.rawValue
        self = FolderColorToken(rawValue: raw) ?? .blue
    }
}

nonisolated struct DanteFolder: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var name: String
    var colorToken: FolderColorToken
    var iconName: String
    var sortOrder: Int
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?

    nonisolated static let defaultIconName = "folder.fill"
    nonisolated static let syncDateToleranceSeconds: TimeInterval = 0.002

    nonisolated init(
        id: UUID = UUID(),
        name: String,
        colorToken: FolderColorToken = .blue,
        iconName: String = DanteFolder.defaultIconName,
        sortOrder: Int = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.colorToken = colorToken
        self.iconName = iconName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.defaultIconName : iconName
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, colorToken, iconName, sortOrder, createdAt, updatedAt, deletedAt
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
        let colorToken = (try? container.decodeIfPresent(FolderColorToken.self, forKey: .colorToken)) ?? .blue
        let iconName = (try? container.decodeIfPresent(String.self, forKey: .iconName)) ?? Self.defaultIconName
        let sortOrder = (try? container.decodeIfPresent(Int.self, forKey: .sortOrder)) ?? 0
        let createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        let updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? createdAt
        let deletedAt = try? container.decodeIfPresent(Date.self, forKey: .deletedAt)
        self.init(
            id: id,
            name: name,
            colorToken: colorToken,
            iconName: iconName,
            sortOrder: sortOrder,
            createdAt: createdAt,
            updatedAt: updatedAt,
            deletedAt: deletedAt
        )
    }

    nonisolated var isDeleted: Bool {
        deletedAt != nil
    }

    nonisolated var syncTimestamp: Date {
        if let deletedAt {
            return max(updatedAt, deletedAt)
        }
        return updatedAt
    }

    nonisolated var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled Project" : trimmed
    }

    nonisolated func isSyncEquivalent(to other: DanteFolder) -> Bool {
        guard id == other.id,
              name == other.name,
              colorToken == other.colorToken,
              iconName == other.iconName,
              sortOrder == other.sortOrder else {
            return false
        }
        let tol = Self.syncDateToleranceSeconds
        guard abs(createdAt.timeIntervalSince(other.createdAt)) <= tol,
              abs(updatedAt.timeIntervalSince(other.updatedAt)) <= tol else {
            return false
        }
        switch (deletedAt, other.deletedAt) {
        case (nil, nil):
            return true
        case (let a?, let b?):
            return abs(a.timeIntervalSince(b)) <= tol
        default:
            return false
        }
    }

    /// Deterministic, commutative LWW merge for cross-device folder sync.
    nonisolated static func merge(
        local: [DanteFolder],
        remote: [DanteFolder],
        now: Date = Date(),
        tombstoneRetentionDays: Int = 30
    ) -> [DanteFolder] {
        var byID: [UUID: DanteFolder] = [:]
        for folder in local {
            byID[folder.id] = folder
        }
        for incoming in remote {
            if let existing = byID[incoming.id] {
                if Self.shouldPrefer(incoming, over: existing) {
                    byID[incoming.id] = incoming
                }
            } else {
                byID[incoming.id] = incoming
            }
        }
        let cutoff = now.addingTimeInterval(-Double(max(1, tombstoneRetentionDays)) * 86_400)
        let retained = byID.values.filter { folder in
            guard let deletedAt = folder.deletedAt else { return true }
            return deletedAt >= cutoff
        }
        return ScriptLibraryPersistence.sortedFolders(Array(retained))
    }

    private nonisolated static func shouldPrefer(_ candidate: DanteFolder, over current: DanteFolder) -> Bool {
        let delta = candidate.syncTimestamp.timeIntervalSince(current.syncTimestamp)
        if delta > syncDateToleranceSeconds { return true }
        if delta < -syncDateToleranceSeconds { return false }
        if candidate.isDeleted != current.isDeleted {
            return candidate.isDeleted
        }
        // Commutative tie-breaker on equal timestamps
        if candidate.name != current.name {
            return candidate.name > current.name
        }
        if candidate.colorToken.rawValue != current.colorToken.rawValue {
            return candidate.colorToken.rawValue > current.colorToken.rawValue
        }
        return candidate.sortOrder > current.sortOrder
    }
}

nonisolated enum ScriptFolderFilter: Equatable, Hashable, Sendable {
    case all
    case unfiled
    case folder(UUID)
}

// MARK: - Scripts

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
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    var folderID: UUID?
    var tags: [String]
    var pageTitles: [String]
    var localeIdentifier: String?
    var speakerVoiceAssignments: [String: SpeakerVoiceAssignment]?

    nonisolated static let maxTagsCount = 20
    nonisolated static let maxTagLength = 40
    nonisolated static let syncDateToleranceSeconds: TimeInterval = 0.002

    nonisolated init(
        id: UUID = UUID(),
        title: String,
        pages: [String],
        presetID: CreatorPresetID? = nil,
        targetWPM: Int = ScriptMetrics.defaultWPM,
        isPinned: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil,
        folderID: UUID? = nil,
        tags: [String] = [],
        pageTitles: [String] = [],
        localeIdentifier: String? = nil,
        speakerVoiceAssignments: [String: SpeakerVoiceAssignment]? = nil
    ) {
        self.id = id
        self.title = title
        self.pages = pages.isEmpty ? [""] : pages
        self.presetID = presetID
        self.targetWPM = min(max(targetWPM, 90), 240)
        self.isPinned = isPinned
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.folderID = folderID
        self.tags = Self.normalizedTags(tags)
        self.pageTitles = pageTitles
        self.localeIdentifier = localeIdentifier
        self.speakerVoiceAssignments = speakerVoiceAssignments
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, pages, presetID, targetWPM, isPinned
        case createdAt, updatedAt, deletedAt
        case folderID, tags, pageTitles
        case localeIdentifier, speakerVoiceAssignments
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let title = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? ""
        let pages = (try? container.decodeIfPresent([String].self, forKey: .pages)) ?? [""]
        // Resilient string-based presetID decoding so unknown future presets decode as nil
        let rawPreset = try? container.decodeIfPresent(String.self, forKey: .presetID)
        let presetID = rawPreset.flatMap(CreatorPresetID.init(rawValue:))
        let targetWPM = (try? container.decodeIfPresent(Int.self, forKey: .targetWPM)) ?? ScriptMetrics.defaultWPM
        let isPinned = (try? container.decodeIfPresent(Bool.self, forKey: .isPinned)) ?? false
        let createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        let updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? createdAt
        let deletedAt = try? container.decodeIfPresent(Date.self, forKey: .deletedAt)
        let folderID = try? container.decodeIfPresent(UUID.self, forKey: .folderID)
        let tags = (try? container.decodeIfPresent([String].self, forKey: .tags)) ?? []
        let pageTitles = (try? container.decodeIfPresent([String].self, forKey: .pageTitles)) ?? []
        let localeIdentifier = try? container.decodeIfPresent(String.self, forKey: .localeIdentifier)
        let speakerVoiceAssignments = try? container.decodeIfPresent([String: SpeakerVoiceAssignment].self, forKey: .speakerVoiceAssignments)

        self.init(
            id: id,
            title: title,
            pages: pages,
            presetID: presetID,
            targetWPM: targetWPM,
            isPinned: isPinned,
            createdAt: createdAt,
            updatedAt: updatedAt,
            deletedAt: deletedAt,
            folderID: folderID,
            tags: tags,
            pageTitles: pageTitles,
            localeIdentifier: localeIdentifier,
            speakerVoiceAssignments: speakerVoiceAssignments
        )
    }

    nonisolated static func normalizedTags(_ rawTags: [String]) -> [String] {
        var seen = Set<String>()
        var cleaned: [String] = []
        for raw in rawTags {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let truncated = trimmed.count > maxTagLength
                ? String(trimmed.prefix(maxTagLength)).trimmingCharacters(in: .whitespacesAndNewlines)
                : trimmed
            guard !truncated.isEmpty else { continue }
            let key = truncated.lowercased()
            if seen.insert(key).inserted {
                cleaned.append(truncated)
                if cleaned.count >= maxTagsCount { break }
            }
        }
        return cleaned
    }

    nonisolated func titleForPage(at index: Int) -> String? {
        guard index >= 0, index < pageTitles.count else { return nil }
        let trimmed = pageTitles[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated var isDeleted: Bool {
        deletedAt != nil
    }

    /// Monotonic revision timestamp used for last-write-wins cross-device conflict resolution.
    nonisolated var syncTimestamp: Date {
        if let deletedAt {
            return max(updatedAt, deletedAt)
        }
        return updatedAt
    }

    nonisolated func isSyncEquivalent(to other: DanteScript) -> Bool {
        guard id == other.id,
              title == other.title,
              pages == other.pages,
              presetID == other.presetID,
              targetWPM == other.targetWPM,
              isPinned == other.isPinned,
              folderID == other.folderID,
              tags == other.tags,
              pageTitles == other.pageTitles,
              localeIdentifier == other.localeIdentifier,
              speakerVoiceAssignments == other.speakerVoiceAssignments else {
            return false
        }
        let tol = Self.syncDateToleranceSeconds
        guard abs(createdAt.timeIntervalSince(other.createdAt)) <= tol,
              abs(updatedAt.timeIntervalSince(other.updatedAt)) <= tol else {
            return false
        }
        switch (deletedAt, other.deletedAt) {
        case (nil, nil):
            return true
        case (let a?, let b?):
            return abs(a.timeIntervalSince(b)) <= tol
        default:
            return false
        }
    }

    /// Returns a monotonic local mutation timestamp that is guaranteed strictly newer than
    /// `existing` even when another device's wall clock is slightly ahead.
    nonisolated static func nextMonotonicTimestamp(after existing: Date?, now: Date = Date()) -> Date {
        guard let existing else { return now }
        let minimumNext = existing.addingTimeInterval(0.001)
        return max(now, minimumNext)
    }

    /// Canonical tie-breaker and content-digest key ensuring `DanteScript.merge(local: a, remote: b)`
    /// and `SyncedScriptFingerprint` stay strictly deterministic and in parity across all synced fields.
    nonisolated var canonicalTieBreakerKey: String {
        let joinedPages = pages.joined(separator: "\u{1F}")
        let joinedTags = tags.joined(separator: "\u{1F}")
        let joinedTitles = pageTitles.joined(separator: "\u{1F}")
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
        return "\(title)\u{1E}\(joinedPages)\u{1E}\(targetWPM)\u{1E}\(isPinned ? "1" : "0")\u{1E}\(presetID?.rawValue ?? "")\u{1E}\(folderID?.uuidString ?? "")\u{1E}\(joinedTags)\u{1E}\(joinedTitles)\u{1E}\(localeIdentifier ?? "")\u{1E}\(assignmentsKey)"
    }

    /// Deterministically and commutatively merges local and remote script snapshots using LWW
    /// per script ID while preserving soft-delete tombstones within `tombstoneRetentionDays`.
    nonisolated static func merge(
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

    nonisolated var combinedText: String {
        pages.joined(separator: "\n\n")
    }

    nonisolated var metrics: ScriptMetrics {
        ScriptMetrics.measure(pages: pages, wordsPerMinute: targetWPM)
    }

    nonisolated var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let firstLine = pages
            .lazy
            .flatMap { $0.components(separatedBy: .newlines) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        if let firstLine, !firstLine.isEmpty {
            let cleaned = firstLine.replacingOccurrences(of: "**", with: "")
            return cleaned.count > 36 ? String(cleaned.prefix(36)) + "…" : cleaned
        }
        return "Untitled Script"
    }

    nonisolated var previewSnippet: String {
        let joined = pages.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? ""
        let bounded = String(joined.prefix(512))
        let stripped = PromptMarkupParser.parse(bounded).plainText
        let collapsed = stripped
            .replacingOccurrences(of: "\n", with: " ")
            .split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            .prefix(14)
            .joined(separator: " ")
        return collapsed.isEmpty ? "Empty script" : collapsed
    }

    nonisolated static func welcomeScript(forMac: Bool) -> DanteScript {
        if forMac {
            return DanteScript(
                id: welcomeScriptID,
                title: "Welcome to Dante",
                pages: [
                    """
                    Welcome to Dante for Creators! Your studio teleprompter sits right below your camera so you stay connected with your audience. [smile]

                    Smart Follow tracks every word you speak in real time. Pause naturally, ad-lib a quick thought, skip ahead, or re-read a line—Dante finds your place automatically without throwing off your delivery. [pause]

                    Use [brackets] for stage cues like [look at camera] or [pause], and wrap **key words** in double asterisks for vocal emphasis.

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

// MARK: - Lossy Per-Element Array Decoder & Fractional ISO-8601 Codec

private struct AnyDecodableElement: Decodable {
    nonisolated init(from decoder: Decoder) throws {
        _ = try decoder.singleValueContainer()
    }
}

private struct LossyDecodableArray<Element: Decodable>: Decodable {
    nonisolated(unsafe) let elements: [Element]

    nonisolated init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [Element] = []
        while !container.isAtEnd {
            let before = container.currentIndex
            if let item = try? container.decode(Element.self) {
                decoded.append(item)
            } else {
                _ = try? container.decode(AnyDecodableElement.self)
            }
            if container.currentIndex == before {
                break
            }
        }
        self.elements = decoded
    }
}

enum ScriptLibraryJSONCodec {
    private nonisolated static let fractionalISO8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private nonisolated static let standardISO8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    nonisolated static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(fractionalISO8601))
        }
        return encoder
    }

    nonisolated static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let str = try? container.decode(String.self) {
                if let date = try? fractionalISO8601.parse(str) {
                    return date
                }
                if let date = try? standardISO8601.parse(str) {
                    return date
                }
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO-8601 date string: \(str)"
                )
            }
            let timestamp = try container.decode(Double.self)
            return Date(timeIntervalSinceReferenceDate: timestamp)
        }
        return decoder
    }

    nonisolated static func encode<T: Encodable>(_ value: T) throws -> Data {
        try makeEncoder().encode(value)
    }

    nonisolated static func decodeLossyArray<T: Decodable>(_ type: T.Type, from data: Data) -> [T]? {
        let decoder = makeDecoder()
        return (try? decoder.decode(LossyDecodableArray<T>.self, from: data))?.elements
    }

    nonisolated static func decodeArrayLossy<T: Decodable>(_ type: T.Type, from data: Data) -> [T] {
        decodeLossyArray(type, from: data) ?? []
    }
}

// MARK: - Persistence

nonisolated enum SnippetLoadResult: Equatable, Sendable {
    case missing
    case loaded([StudioSnippet])
    case corrupt
    case unreadable
}

nonisolated struct ScriptLibraryPersistence: Sendable {
    let fileURL: URL

    nonisolated init(fileURL: URL? = nil) {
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

    nonisolated var foldersFileURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("folders.json")
    }

    nonisolated var snippetsFileURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("snippets.json")
    }

    nonisolated var scriptsFileExists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    nonisolated var foldersFileExists: Bool {
        FileManager.default.fileExists(atPath: foldersFileURL.path)
    }

    nonisolated var snippetsFileExists: Bool {
        FileManager.default.fileExists(atPath: snippetsFileURL.path)
    }

    nonisolated static func makeEncoder() -> JSONEncoder {
        ScriptLibraryJSONCodec.makeEncoder()
    }

    nonisolated static func makeDecoder() -> JSONDecoder {
        ScriptLibraryJSONCodec.makeDecoder()
    }

    private nonisolated func loadJSONArray<T: Decodable>(_ type: T.Type, from url: URL) -> [T]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return ScriptLibraryJSONCodec.decodeLossyArray(type, from: data)
    }

    @discardableResult
    private nonisolated func saveJSONArray<T: Encodable>(_ items: [T], to url: URL) -> Bool {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let data = try ScriptLibraryJSONCodec.makeEncoder().encode(items)
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            #endif
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    nonisolated func load() -> [DanteScript] {
        guard let scripts = loadJSONArray(DanteScript.self, from: fileURL) else {
            return []
        }
        return Self.sorted(scripts)
    }

    @discardableResult
    nonisolated func save(_ scripts: [DanteScript]) -> Bool {
        saveJSONArray(scripts, to: fileURL)
    }

    nonisolated func loadFolders() -> [DanteFolder] {
        guard let folders = loadJSONArray(DanteFolder.self, from: foldersFileURL) else {
            return []
        }
        return Self.sortedFolders(folders)
    }

    @discardableResult
    nonisolated func saveFolders(_ folders: [DanteFolder]) -> Bool {
        saveJSONArray(folders, to: foldersFileURL)
    }

    /// Four-state snippet loader: distinguishes `.missing` (seed starter templates),
    /// `.loaded([])` (preserve intentionally emptied library), `.unreadable` (transient I/O or
    /// iOS pre-first-unlock EPERM — never wipe!), and `.corrupt` (JSON read succeeded but decode failed).
    nonisolated func loadSnippetsResult() -> SnippetLoadResult {
        guard FileManager.default.fileExists(atPath: snippetsFileURL.path) else {
            return .missing
        }
        guard let data = try? Data(contentsOf: snippetsFileURL) else {
            return .unreadable
        }
        if let decoded = ScriptLibraryJSONCodec.decodeLossyArray(StudioSnippet.self, from: data) {
            return .loaded(StudioSnippet.sorted(decoded))
        }
        let stamp = Int(Date().timeIntervalSince1970)
        let backupURL = snippetsFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("snippets.corrupt.\(stamp).json")
        #if os(iOS)
        try? data.write(to: backupURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: backupURL, options: .atomic)
        #endif
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
        return .corrupt
    }

    nonisolated func loadSnippets() -> [StudioSnippet] {
        switch loadSnippetsResult() {
        case .loaded(let snippets):
            return snippets
        case .missing, .corrupt, .unreadable:
            return []
        }
    }

    @discardableResult
    nonisolated func saveSnippets(_ snippets: [StudioSnippet]) -> Bool {
        saveJSONArray(snippets, to: snippetsFileURL)
    }


    nonisolated static func sorted(_ scripts: [DanteScript]) -> [DanteScript] {
        scripts.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned && !rhs.isPinned
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    nonisolated static func sortedFolders(_ folders: [DanteFolder]) -> [DanteFolder] {
        folders.sorted { lhs, rhs in
            if lhs.sortOrder != rhs.sortOrder {
                return lhs.sortOrder < rhs.sortOrder
            }
            let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    nonisolated static func filtered(_ scripts: [DanteScript], query: String) -> [DanteScript] {
        filtered(scripts, query: query, folderFilter: .all, validFolderIDs: nil, tag: nil)
    }

    nonisolated static func filtered(
        _ scripts: [DanteScript],
        query: String,
        folderFilter: ScriptFolderFilter,
        validFolderIDs: Set<UUID>? = nil,
        tag: String? = nil
    ) -> [DanteScript] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTag = tag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if trimmedQuery.isEmpty && trimmedTag.isEmpty && folderFilter == .all {
            return sorted(scripts)
        }

        let isMultilineQuery = trimmedQuery.contains(where: \.isNewline)

        let matched = scripts.filter { script in
            // Folder filter (orphan/deleted folderID resolves as .unfiled)
            if folderFilter != .all {
                let effectiveFolderID: UUID?
                if let fid = script.folderID {
                    if let validFolderIDs {
                        effectiveFolderID = validFolderIDs.contains(fid) ? fid : nil
                    } else {
                        effectiveFolderID = fid
                    }
                } else {
                    effectiveFolderID = nil
                }

                switch folderFilter {
                case .all:
                    break
                case .unfiled:
                    guard effectiveFolderID == nil else { return false }
                case .folder(let targetID):
                    guard effectiveFolderID == targetID else { return false }
                }
            }

            // Tag filter
            if !trimmedTag.isEmpty {
                let matchesTag = script.tags.contains {
                    $0.caseInsensitiveCompare(trimmedTag) == .orderedSame
                }
                guard matchesTag else { return false }
            }

            // Text search across title, pages (avoiding combinedText allocation on single-line queries), pageTitles, and tags
            if !trimmedQuery.isEmpty {
                if script.displayTitle.localizedCaseInsensitiveContains(trimmedQuery) {
                    return true
                }
                if isMultilineQuery {
                    if script.combinedText.localizedCaseInsensitiveContains(trimmedQuery) {
                        return true
                    }
                } else if script.pages.contains(where: { $0.localizedCaseInsensitiveContains(trimmedQuery) }) {
                    return true
                }
                if !script.pageTitles.isEmpty,
                   script.pageTitles.contains(where: { $0.localizedCaseInsensitiveContains(trimmedQuery) }) {
                    return true
                }
                if !script.tags.isEmpty,
                   script.tags.contains(where: { $0.localizedCaseInsensitiveContains(trimmedQuery) }) {
                    return true
                }
                return false
            }

            return true
        }
        return sorted(matched)
    }
}
