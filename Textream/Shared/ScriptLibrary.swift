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

    /// Compact per-hook readout formatted as `0:06 · 16 words`.
    nonisolated var compactDurationWordLabel: String {
        let wordUnit = spokenWordCount == 1 ? "word" : "words"
        return "\(formattedDuration) · \(spokenWordCount) \(wordUnit)"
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
        measure(activeHook: nil, pages: pages, wordsPerMinute: wordsPerMinute)
    }

    /// Measures total runtime using ONLY the optional active hook plus body pages,
    /// avoiding joined-string allocations and adding zero characters when `activeHook` is empty.
    nonisolated static func measure(
        activeHook: String?,
        pages: [String],
        wordsPerMinute: Int = defaultWPM
    ) -> ScriptMetrics {
        let safeWPM = clampedWPM(wordsPerMinute)
        var totalWords = 0
        var totalEquiv = 0.0
        var totalChars = 0
        var segmentCount = 0

        if let activeHook, activeHook.contains(where: { !$0.isWhitespace }) {
            let hookStats = SectionRuntimeScanner.measureSpokenWords(in: activeHook)
            totalWords += hookStats.spokenWordCount
            totalEquiv += hookStats.effectiveWordEquivalents
            totalChars += hookStats.characterCount
            segmentCount += 1
        }

        for page in pages {
            let pageStats = SectionRuntimeScanner.measureSpokenWords(in: page)
            totalWords += pageStats.spokenWordCount
            totalEquiv += pageStats.effectiveWordEquivalents
            totalChars += pageStats.characterCount
            segmentCount += 1
        }

        if segmentCount > 1 {
            totalChars += (segmentCount - 1) * 2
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
    var linkedVariantGroupID: UUID?
    var hookVariants: [String]
    var activeHookVariantIndex: Int
    var purgedAt: Date?
    var packaging: ScriptPackaging?

    nonisolated static let maxTagsCount = 20
    nonisolated static let maxTagLength = 40
    nonisolated static let maxHookVariantsCount = HookVariantLabels.maxCount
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
        speakerVoiceAssignments: [String: SpeakerVoiceAssignment]? = nil,
        linkedVariantGroupID: UUID? = nil,
        hookVariants: [String] = [],
        activeHookVariantIndex: Int = 0,
        purgedAt: Date? = nil,
        packaging: ScriptPackaging? = nil
    ) {
        self.id = id
        self.purgedAt = purgedAt
        if let purgedAt {
            self.title = ""
            self.pages = [""]
            self.presetID = nil
            self.targetWPM = ScriptMetrics.defaultWPM
            self.isPinned = false
            self.createdAt = createdAt
            self.updatedAt = max(updatedAt, purgedAt)
            self.deletedAt = deletedAt ?? purgedAt
            self.folderID = nil
            self.tags = []
            self.pageTitles = []
            self.localeIdentifier = nil
            self.speakerVoiceAssignments = nil
            self.linkedVariantGroupID = nil
            self.hookVariants = []
            self.activeHookVariantIndex = 0
            self.packaging = nil
        } else {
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
            self.localeIdentifier = ScriptLanguageVariants.normalizeLocaleIdentifier(localeIdentifier)
            self.speakerVoiceAssignments = speakerVoiceAssignments
            self.linkedVariantGroupID = ScriptLanguageVariants.validatedGroupID(linkedVariantGroupID)
            self.hookVariants = hookVariants
            self.activeHookVariantIndex = Self.clampedHookVariantIndex(activeHookVariantIndex, count: hookVariants.count)
            self.packaging = packaging.flatMap { $0.isCompletelyEmpty ? nil : $0 }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, pages, presetID, targetWPM, isPinned
        case createdAt, updatedAt, deletedAt, purgedAt
        case folderID, tags, pageTitles
        case localeIdentifier, speakerVoiceAssignments
        case linkedVariantGroupID
        case hookVariants, activeHookVariantIndex
        case packaging
    }

    /// Opt-in `CodingUserInfoKey` set by `StudioRemoteCodec.makeDecoder()` so untrusted LAN frames
    /// decode up to `maxHookVariantsCount + 1` elements and can be explicitly rejected by
    /// `StudioRemotePayloadValidator`, while local disk/UserDefaults decoding strictly caps at 5.
    nonisolated static let allowHookVariantOverflowSentinelKey = CodingUserInfoKey(
        rawValue: "com.playbookmedia.dante.allowHookVariantOverflowSentinel"
    )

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
        let purgedAt = try? container.decodeIfPresent(Date.self, forKey: .purgedAt)
        let folderID = try? container.decodeIfPresent(UUID.self, forKey: .folderID)
        let tags = (try? container.decodeIfPresent([String].self, forKey: .tags)) ?? []
        let pageTitles = (try? container.decodeIfPresent([String].self, forKey: .pageTitles)) ?? []
        let localeIdentifier = try? container.decodeIfPresent(String.self, forKey: .localeIdentifier)
        let speakerVoiceAssignments = try? container.decodeIfPresent([String: SpeakerVoiceAssignment].self, forKey: .speakerVoiceAssignments)
        let linkedVariantGroupID = try? container.decodeIfPresent(UUID.self, forKey: .linkedVariantGroupID)
        let packaging = try? container.decodeIfPresent(ScriptPackaging.self, forKey: .packaging)

        // Bound BOTH stored strings and total visited JSON elements so malformed/non-string
        // arrays (e.g. `[0, 0, ...]`) cannot cause O(n) CPU amplification during decode.
        let allowOverflowSentinel: Bool = {
            guard let key = Self.allowHookVariantOverflowSentinelKey else { return false }
            return (decoder.userInfo[key] as? Bool) == true
        }()
        let decodeLimit = allowOverflowSentinel ? (Self.maxHookVariantsCount + 1) : Self.maxHookVariantsCount
        var hookVariants: [String] = []
        if container.contains(.hookVariants),
           var hooksContainer = try? container.nestedUnkeyedContainer(forKey: .hookVariants) {
            var visited = 0
            while !hooksContainer.isAtEnd && visited < decodeLimit {
                visited += 1
                let before = hooksContainer.currentIndex
                if let value = try? hooksContainer.decode(String.self) {
                    hookVariants.append(value)
                } else {
                    _ = try? hooksContainer.decode(AnyDecodableElement.self)
                }
                if hooksContainer.currentIndex == before { break }
            }
        }
        let activeHookVariantIndex = (try? container.decodeIfPresent(Int.self, forKey: .activeHookVariantIndex)) ?? 0

        let allowPackagingOverflowSentinel: Bool = {
            guard let key = ScriptPackaging.allowPackagingOverflowSentinelKey else { return false }
            return (decoder.userInfo[key] as? Bool) == true
        }()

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
            speakerVoiceAssignments: speakerVoiceAssignments,
            linkedVariantGroupID: linkedVariantGroupID,
            hookVariants: hookVariants,
            activeHookVariantIndex: activeHookVariantIndex,
            purgedAt: purgedAt,
            packaging: packaging
        )
        if allowPackagingOverflowSentinel, purgedAt == nil, let rawPackaging = packaging {
            self.packaging = rawPackaging
        }
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(pages, forKey: .pages)
        try container.encodeIfPresent(presetID, forKey: .presetID)
        try container.encode(targetWPM, forKey: .targetWPM)
        try container.encode(isPinned, forKey: .isPinned)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(deletedAt, forKey: .deletedAt)
        try container.encodeIfPresent(purgedAt, forKey: .purgedAt)
        try container.encodeIfPresent(folderID, forKey: .folderID)
        try container.encode(tags, forKey: .tags)
        try container.encode(pageTitles, forKey: .pageTitles)
        try container.encodeIfPresent(localeIdentifier, forKey: .localeIdentifier)
        try container.encodeIfPresent(speakerVoiceAssignments, forKey: .speakerVoiceAssignments)
        try container.encodeIfPresent(linkedVariantGroupID, forKey: .linkedVariantGroupID)
        try container.encode(hookVariants, forKey: .hookVariants)
        try container.encode(activeHookVariantIndex, forKey: .activeHookVariantIndex)
        try container.encodeIfPresent(normalizedPackaging, forKey: .packaging)
    }

    /// Returns sanitized, non-empty packaging metadata (or `nil` when empty or permanently purged) (`#44` COR-1).
    nonisolated var normalizedPackaging: ScriptPackaging? {
        guard purgedAt == nil else { return nil }
        return packaging?.normalizedOrNil()
    }

    nonisolated static func clampedHookVariantIndex(_ index: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(0, index), count - 1)
    }

    nonisolated var clampedActiveHookVariantIndex: Int {
        Self.clampedHookVariantIndex(activeHookVariantIndex, count: min(hookVariants.count, Self.maxHookVariantsCount))
    }

    /// Returns the currently selected hook variant text if non-whitespace, otherwise `nil`.
    nonisolated var activeHookText: String? {
        let effectiveCount = min(hookVariants.count, Self.maxHookVariantsCount)
        guard effectiveCount > 0 else { return nil }
        let text = hookVariants[clampedActiveHookVariantIndex]
        return text.contains(where: { !$0.isWhitespace }) ? text : nil
    }

    /// Count of non-whitespace hook variants (capped to `maxHookVariantsCount`).
    nonisolated var nonEmptyHookVariantCount: Int {
        hookVariants.prefix(Self.maxHookVariantsCount).reduce(0) { acc, hook in
            acc + (hook.contains(where: { !$0.isWhitespace }) ? 1 : 0)
        }
    }

    /// Canonical UTF-8 payload byte estimate shared across macOS store, iOS store,
    /// CloudKit batch chunking, and LAN Bonjour payload validation.
    nonisolated var estimatedPayloadUTF8Bytes: Int {
        let titleBytes = title.utf8.count
        let pageBytes = pages.reduce(0) { $0 + $1.utf8.count }
        let hookBytes = hookVariants.reduce(0) { $0 + $1.utf8.count }
        let tagBytes = Self.normalizedTags(tags).reduce(0) { $0 + $1.utf8.count }
        let pageTitleBytes = pageTitles.prefix(pages.count).reduce(0) { $0 + $1.utf8.count }
        let localeBytes = localeIdentifier?.utf8.count ?? 0
        let groupBytes = linkedVariantGroupID == nil ? 0 : 36
        var assignmentsBytes = 0
        if let assignments = speakerVoiceAssignments {
            for (role, assignment) in assignments {
                assignmentsBytes += role.utf8.count
                switch assignment {
                case .humanRole:
                    assignmentsBytes += 8
                case .syntheticStockVoice(let voiceID, let displayName):
                    assignmentsBytes += voiceID.utf8.count + displayName.utf8.count
                }
            }
        }
        let packagingBytes = normalizedPackaging?.estimatedUTF8Bytes ?? 0
        return titleBytes + pageBytes + hookBytes + tagBytes + pageTitleBytes + localeBytes + groupBytes + assignmentsBytes + packagingBytes
    }

    nonisolated var hasPlayableContent: Bool {
        HookVariantSessionPlan.hasPlayableContent(hookVariants: hookVariants, pages: pages)
    }

    @discardableResult
    nonisolated mutating func addHookVariant(_ text: String = "") -> Int? {
        guard hookVariants.count < Self.maxHookVariantsCount else { return nil }
        hookVariants.append(text)
        let newIndex = hookVariants.count - 1
        activeHookVariantIndex = newIndex
        return newIndex
    }

    @discardableResult
    nonisolated mutating func updateHookVariant(at index: Int, text: String) -> Bool {
        guard index >= 0 && index < hookVariants.count else { return false }
        guard hookVariants[index] != text else { return false }
        hookVariants[index] = text
        return true
    }

    @discardableResult
    nonisolated mutating func removeHookVariant(at index: Int) -> Bool {
        guard index >= 0 && index < hookVariants.count else { return false }
        hookVariants.remove(at: index)
        if hookVariants.isEmpty {
            activeHookVariantIndex = 0
        } else if activeHookVariantIndex > index {
            activeHookVariantIndex -= 1
        } else {
            activeHookVariantIndex = Self.clampedHookVariantIndex(activeHookVariantIndex, count: hookVariants.count)
        }
        return true
    }

    @discardableResult
    nonisolated mutating func selectHookVariant(at index: Int) -> Bool {
        guard index >= 0 && index < hookVariants.count else { return false }
        guard activeHookVariantIndex != index else { return false }
        activeHookVariantIndex = index
        return true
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

    nonisolated var isPermanentlyDeleted: Bool {
        purgedAt != nil
    }

    nonisolated var isInRecentlyDeleted: Bool {
        deletedAt != nil && purgedAt == nil
    }

    /// Monotonic revision timestamp used for last-write-wins cross-device conflict resolution.
    nonisolated var syncTimestamp: Date {
        var latest = updatedAt
        if let deletedAt {
            latest = max(latest, deletedAt)
        }
        if let purgedAt {
            latest = max(latest, purgedAt)
        }
        return latest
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
              speakerVoiceAssignments == other.speakerVoiceAssignments,
              linkedVariantGroupID == other.linkedVariantGroupID,
              hookVariants == other.hookVariants,
              clampedActiveHookVariantIndex == other.clampedActiveHookVariantIndex,
              normalizedPackaging == other.normalizedPackaging else {
            return false
        }
        let tol = Self.syncDateToleranceSeconds
        guard abs(createdAt.timeIntervalSince(other.createdAt)) <= tol,
              abs(updatedAt.timeIntervalSince(other.updatedAt)) <= tol else {
            return false
        }
        switch (deletedAt, other.deletedAt) {
        case (nil, nil):
            break
        case (let a?, let b?):
            guard abs(a.timeIntervalSince(b)) <= tol else { return false }
        default:
            return false
        }
        switch (purgedAt, other.purgedAt) {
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
    /// Preserves exact legacy digest for hookless/unpackaged standalone scripts so upgrades never trigger full-library CloudKit push storms.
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
        var base = "\(title)\u{1E}\(joinedPages)\u{1E}\(targetWPM)\u{1E}\(isPinned ? "1" : "0")\u{1E}\(presetID?.rawValue ?? "")\u{1E}\(folderID?.uuidString ?? "")\u{1E}\(joinedTags)\u{1E}\(joinedTitles)\u{1E}\(localeIdentifier ?? "")\u{1E}\(assignmentsKey)"
        // Omit linkedVariantGroupID suffix when nil so pre-upgrade SyncedScriptFingerprint
        // baselines remain byte-for-byte identical for existing standalone scripts (`#43`).
        if let groupID = linkedVariantGroupID {
            base += "\u{1E}vg:\(groupID.uuidString)"
        }
        // Omit purgedAt suffix when nil so pre-upgrade SyncedScriptFingerprint baselines stay byte-identical (`#146`).
        if let purgedAt {
            let millis = Int64((purgedAt.timeIntervalSince1970 * 1000).rounded())
            base += "\u{1E}pg:\(millis)"
        }
        if !hookVariants.isEmpty {
            let joinedHooks = hookVariants.joined(separator: "\u{1F}")
            base += "\u{1E}\(joinedHooks)\u{1E}\(clampedActiveHookVariantIndex)"
        }
        // Omit packaging suffix when nil so pre-upgrade SyncedScriptFingerprint baselines stay byte-identical,
        // and append strictly AFTER hookVariants so packaged copies always win equal-timestamp tie-breaks against v1.16 (`#44` COR-1).
        if let pkg = normalizedPackaging {
            base += "\u{1E}pkg:\(pkg.canonicalKey)"
        }
        return base
    }

    /// Resolves a single-script LWW conflict between two snapshots of the same script ID.
    nonisolated static func preferred(_ incoming: DanteScript, over existing: DanteScript) -> DanteScript {
        if incoming.syncTimestamp > existing.syncTimestamp {
            return incoming
        } else if incoming.syncTimestamp == existing.syncTimestamp {
            if incoming.isDeleted != existing.isDeleted {
                return incoming.isDeleted ? incoming : existing
            } else if incoming.isPermanentlyDeleted != existing.isPermanentlyDeleted {
                return incoming.isPermanentlyDeleted ? incoming : existing
            } else if incoming.canonicalTieBreakerKey > existing.canonicalTieBreakerKey {
                return incoming
            }
        }
        return existing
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
            if let existing = byID[script.id] {
                byID[script.id] = preferred(script, over: existing)
            } else {
                byID[script.id] = script
            }
        }
        for incoming in remote {
            if let existing = byID[incoming.id] {
                byID[incoming.id] = preferred(incoming, over: existing)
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
        ScriptMetrics.measure(activeHook: activeHookText, pages: pages, wordsPerMinute: targetWPM)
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
        var byID: [UUID: DanteScript] = [:]
        byID.reserveCapacity(scripts.count)
        for script in scripts {
            if let existing = byID[script.id] {
                byID[script.id] = DanteScript.preferred(script, over: existing)
            } else {
                byID[script.id] = script
            }
        }
        return Self.sorted(Array(byID.values))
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
                if let packaging = script.normalizedPackaging {
                    if !packaging.workingTitles.isEmpty,
                       packaging.workingTitles.contains(where: { !$0.isEmpty && $0.localizedCaseInsensitiveContains(trimmedQuery) }) {
                        return true
                    }
                    if !packaging.viewerPromise.isEmpty,
                       packaging.viewerPromise.localizedCaseInsensitiveContains(trimmedQuery) {
                        return true
                    }
                }
                return false
            }

            return true
        }
        return sorted(matched)
    }
}
