//
//  ScriptLanguageVariants.swift
//  Dante for Creators
//
//  Shared pure domain model for multi-language linked script variants (`#43`):
//  - Strict regex-free O(n) ASCII BCP-47 locale normalization & sentinel UUID defense.
//  - Structural compact pill badges (`EN` | `ES` | `FR`, `ES-ES` | `ES-MX`, `ZH-CN` | `ZH-TW`,
//    and deterministic `ES 1` | `ES 2` disambiguation for offline-created duplicates).
//  - Single-pass O(N) grouped project-card partitioning (`pinned`, `unpinned`, `all`).
//  - Unified pure array-level CRUD & sibling-fallback mutations shared by macOS and iOS.
//  Strictly Foundation-only, Swift 5.9 / macOS 14+ & Swift 6 `nonisolated` compatible.
//

import Foundation

nonisolated struct ScriptLanguagePreset: Identifiable, Equatable, Hashable, Sendable {
    let localeIdentifier: String
    let shortCode: String
    let displayName: String

    var id: String { localeIdentifier }
}

nonisolated enum ScriptLibraryCardID: Hashable, Sendable {
    case group(UUID)
    case single(UUID)
}

nonisolated struct ScriptLibraryVariantGroup: Identifiable, Equatable, Sendable {
    let id: ScriptLibraryCardID
    let representative: DanteScript
    let variants: [DanteScript]
    let badgeLabelsByID: [UUID: String]
    let isPinned: Bool

    var isGrouped: Bool {
        variants.count > 1
    }

    func badge(for scriptID: UUID, fallbackLocale: String = "en-US") -> String {
        if let label = badgeLabelsByID[scriptID] {
            return label
        }
        if let variant = variants.first(where: { $0.id == scriptID }) {
            return ScriptLanguageVariants.compactBadge(
                for: variant.localeIdentifier,
                fallbackLocale: fallbackLocale
            )
        }
        return ScriptLanguageVariants.compactBadge(for: nil, fallbackLocale: fallbackLocale)
    }
}

nonisolated struct ScriptLibraryGroupedSections: Equatable, Sendable {
    let pinned: [ScriptLibraryVariantGroup]
    let unpinned: [ScriptLibraryVariantGroup]
    let all: [ScriptLibraryVariantGroup]
}

nonisolated enum ScriptVariantCreateOutcome: Equatable, Sendable {
    case created(variant: DanteScript, sourceStampedLocale: String)
    case existing(DanteScript)
    case groupLimitReached
    case invalidLocale
    case sourceNotFound

    var script: DanteScript? {
        switch self {
        case .created(let variant, _), .existing(let variant):
            return variant
        case .groupLimitReached, .invalidLocale, .sourceNotFound:
            return nil
        }
    }
}

nonisolated enum ScriptLocaleUpdateOutcome: Equatable, Sendable {
    case updated(DanteScript)
    case unchanged(DanteScript)
    case conflictingSibling(DanteScript)
    case invalidLocale
    case scriptNotFound
}

nonisolated enum ScriptLanguageVariants {
    static let maxLocaleIdentifierBytes = 64
    static let maxVariantsPerGroup = 24
    static let maxInlineLibraryBadges = 4
    static let maxBadgeCharacters = 8

    static let nilUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    /// Curated static presets — Foundation-only with zero synchronous Speech framework queries.
    static let curatedPresets: [ScriptLanguagePreset] = [
        ScriptLanguagePreset(localeIdentifier: "en-US", shortCode: "EN", displayName: "English (US)"),
        ScriptLanguagePreset(localeIdentifier: "en-GB", shortCode: "EN-GB", displayName: "English (UK)"),
        ScriptLanguagePreset(localeIdentifier: "es-ES", shortCode: "ES", displayName: "Spanish (Spain)"),
        ScriptLanguagePreset(localeIdentifier: "es-MX", shortCode: "ES-MX", displayName: "Spanish (Mexico)"),
        ScriptLanguagePreset(localeIdentifier: "fr-FR", shortCode: "FR", displayName: "French"),
        ScriptLanguagePreset(localeIdentifier: "de-DE", shortCode: "DE", displayName: "German"),
        ScriptLanguagePreset(localeIdentifier: "pt-BR", shortCode: "PT", displayName: "Portuguese (Brazil)"),
        ScriptLanguagePreset(localeIdentifier: "it-IT", shortCode: "IT", displayName: "Italian"),
        ScriptLanguagePreset(localeIdentifier: "ja-JP", shortCode: "JA", displayName: "Japanese"),
        ScriptLanguagePreset(localeIdentifier: "ko-KR", shortCode: "KO", displayName: "Korean"),
        ScriptLanguagePreset(localeIdentifier: "zh-Hans-CN", shortCode: "ZH-CN", displayName: "Chinese (Simplified)"),
        ScriptLanguagePreset(localeIdentifier: "zh-Hant-TW", shortCode: "ZH-TW", displayName: "Chinese (Traditional)"),
        ScriptLanguagePreset(localeIdentifier: "ar-SA", shortCode: "AR", displayName: "Arabic"),
        ScriptLanguagePreset(localeIdentifier: "hi-IN", shortCode: "HI", displayName: "Hindi"),
        ScriptLanguagePreset(localeIdentifier: "nl-NL", shortCode: "NL", displayName: "Dutch"),
        ScriptLanguagePreset(localeIdentifier: "pl-PL", shortCode: "PL", displayName: "Polish"),
        ScriptLanguagePreset(localeIdentifier: "tr-TR", shortCode: "TR", displayName: "Turkish"),
    ]

    // MARK: - Group ID Validation

    /// Rejects degenerate sentinel UUIDs (`nilUUID`, `DanteScript.welcomeScriptID`) as group IDs.
    static func isValidGroupID(_ id: UUID) -> Bool {
        id != nilUUID && id != DanteScript.welcomeScriptID
    }

    static func validatedGroupID(_ id: UUID?) -> UUID? {
        guard let id, isValidGroupID(id) else { return nil }
        return id
    }

    /// Deterministically derives the group ID for a script's first language variant:
    /// - Reuses an existing valid `linkedVariantGroupID` when present.
    /// - Uses `sourceID` (already a CSPRNG UUIDv4 for user scripts) so two offline devices
    ///   adding variants to the same standalone script converge on the same group ID.
    /// - Mints a fresh UUIDv4 for sentinel source IDs (e.g., `DanteScript.welcomeScriptID`).
    static func resolvedGroupID(forSourceID sourceID: UUID, existingGroupID: UUID?) -> UUID {
        if let existing = validatedGroupID(existingGroupID) {
            return existing
        }
        if isValidGroupID(sourceID) {
            return sourceID
        }
        return UUID()
    }

    // MARK: - Strict O(n) ASCII BCP-47 Normalization & Structural Parsing

    private struct ParsedLocaleTag: Equatable, Sendable {
        let language: String      // lowercase, 2...3 ASCII letters
        let script: String?       // Titlecase, 4 ASCII letters (e.g. "Hans", "Hant")
        let region: String?       // UPPERCASE, 2 ASCII letters or 3 ASCII digits (e.g. "US", "419")
        let canonical: String
    }

    /// Strict regex-free linear O(n) ASCII BCP-47 normalizer:
    /// - Rejects strings > `maxLocaleIdentifierBytes` (64 UTF-8 bytes), non-ASCII scalars,
    ///   Bidi/control characters, empty subtags, or invalid primary language subtags.
    /// - Accepts `[A-Za-z]{2,3}` primary subtag followed by `0...5` `-[A-Za-z0-9]{1,8}` subtags.
    /// - Normalizes `_` -> `-` and canonicalizes subtag casing (`en-US`, `zh-Hans-CN`, `es-419`).
    static func normalizeLocaleIdentifier(_ raw: String?) -> String? {
        parseLocaleTag(raw)?.canonical
    }

    /// Extracts the normalized lowercase primary language subtag (2–3 ASCII letters), or `""`.
    static func primaryLanguageCode(_ identifier: String?) -> String {
        parseLocaleTag(identifier)?.language ?? ""
    }

    /// Canonical deduplication key treating equivalent script-omitted tags as identical
    /// (e.g. `zh-CN` == `zh-Hans-CN`, `zh-TW` == `zh-Hant-TW`, `zh-HK` == `zh-Hant-HK`).
    static func canonicalDeduplicationKey(for identifier: String?) -> String? {
        guard let parsed = parseLocaleTag(identifier) else { return nil }
        if parsed.language == "zh" {
            let inferredScript: String?
            if let explicit = parsed.script {
                inferredScript = explicit
            } else {
                switch parsed.region {
                case "CN", "SG":
                    inferredScript = "Hans"
                case "TW", "HK", "MO":
                    inferredScript = "Hant"
                default:
                    inferredScript = nil
                }
            }
            if let script = inferredScript, let region = parsed.region {
                return "zh-\(script.lowercased())-\(region.lowercased())"
            }
            if let script = inferredScript {
                return "zh-\(script.lowercased())"
            }
        }
        return parsed.canonical.lowercased()
    }

    private static func parseLocaleTag(_ raw: String?) -> ParsedLocaleTag? {
        guard let raw, raw.utf8.count <= maxLocaleIdentifierBytes * 2 else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxLocaleIdentifierBytes else { return nil }

        // Single-pass ASCII validation + `_` -> `-` subtag splitting without regex or Foundation allocation spikes.
        var subtags: [String] = []
        subtags.reserveCapacity(4)
        var current = ""
        current.reserveCapacity(8)

        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v == 0x2D || v == 0x5F { // '-' or '_'
                guard !current.isEmpty else { return nil } // reject leading or consecutive separators
                subtags.append(current)
                if subtags.count > 6 { return nil }
                current.removeAll(keepingCapacity: true)
            } else if (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) {
                current.unicodeScalars.append(scalar)
                if current.utf8.count > 8 { return nil }
            } else {
                return nil // reject non-ASCII, control, bidi, whitespace, punctuation, markup
            }
        }
        guard !current.isEmpty else { return nil } // reject trailing separator
        subtags.append(current)
        guard subtags.count >= 1 && subtags.count <= 6 else { return nil }

        // Primary language subtag: strictly 2...3 ASCII letters
        let rawPrimary = subtags[0]
        guard rawPrimary.utf8.count >= 2, rawPrimary.utf8.count <= 3, isAllASCIILetters(rawPrimary) else {
            return nil
        }
        let language = rawPrimary.lowercased()

        var script: String? = nil
        var region: String? = nil
        var formattedSubtags: [String] = [language]
        formattedSubtags.reserveCapacity(subtags.count)

        for idx in 1..<subtags.count {
            let token = subtags[idx]
            let len = token.utf8.count
            guard len >= 1 && len <= 8 else { return nil }

            if script == nil && region == nil && len == 4 && isAllASCIILetters(token) {
                let titlecased = titlecaseASCII(token)
                script = titlecased
                formattedSubtags.append(titlecased)
            } else if region == nil && ((len == 2 && isAllASCIILetters(token)) || (len == 3 && isAllASCIIDigits(token))) {
                let upper = token.uppercased()
                region = upper
                formattedSubtags.append(upper)
            } else {
                formattedSubtags.append(token.lowercased())
            }
        }

        let canonical = formattedSubtags.joined(separator: "-")
        guard canonical.utf8.count <= maxLocaleIdentifierBytes else { return nil }
        return ParsedLocaleTag(language: language, script: script, region: region, canonical: canonical)
    }

    private static func isAllASCIILetters(_ s: String) -> Bool {
        for b in s.utf8 {
            let isUpper = b >= 0x41 && b <= 0x5A
            let isLower = b >= 0x61 && b <= 0x7A
            if !isUpper && !isLower { return false }
        }
        return !s.isEmpty
    }

    private static func isAllASCIIDigits(_ s: String) -> Bool {
        for b in s.utf8 {
            if b < 0x30 || b > 0x39 { return false }
        }
        return !s.isEmpty
    }

    private static func titlecaseASCII(_ s: String) -> String {
        guard let first = s.first else { return "" }
        return String(first).uppercased() + s.dropFirst().lowercased()
    }

    // MARK: - Structural Compact Badges & Display Names

    /// Pure ASCII compact badge (e.g. `"EN"`, `"ES"`, `"FR"`), zero ICU/Locale lookups,
    /// capped at `maxBadgeCharacters` (8) with static fallback `"LANG"`.
    static func compactBadge(for localeIdentifier: String?, fallbackLocale: String = "en-US") -> String {
        let parsed = parseLocaleTag(localeIdentifier) ?? parseLocaleTag(fallbackLocale)
        guard let parsed else { return "LANG" }
        return cappedBadge(parsed.language.uppercased())
    }

    /// Computes structurally disambiguated compact badges (`EN` | `ES` | `FR`, `ES-ES` | `ES-MX`,
    /// `ES-419`, `ZH-CN` | `ZH-TW`, `ZH-HANS` | `ZH-HANT`, or `ES 1` | `ES 2` for concurrent
    /// offline duplicates) across an ordered variant group. Zero ICU `Locale` allocations.
    static func badgeLabels(
        for variants: [DanteScript],
        fallbackLocale: String = "en-US"
    ) -> [UUID: String] {
        guard !variants.isEmpty else { return [:] }
        let ordered = orderedVariants(variants)

        var parsedByID: [UUID: ParsedLocaleTag] = [:]
        parsedByID.reserveCapacity(ordered.count)
        var languageCounts: [String: Int] = [:]
        var regionCountsByLangRegion: [String: Int] = [:]

        for variant in ordered {
            let parsed = parseLocaleTag(variant.localeIdentifier) ?? parseLocaleTag(fallbackLocale)
            if let parsed {
                parsedByID[variant.id] = parsed
                languageCounts[parsed.language, default: 0] += 1
                if let region = parsed.region {
                    regionCountsByLangRegion["\(parsed.language)-\(region)", default: 0] += 1
                }
            }
        }

        // First pass: structural base label per variant
        var baseLabels: [(UUID, String)] = []
        baseLabels.reserveCapacity(ordered.count)
        var baseLabelCounts: [String: Int] = [:]

        for variant in ordered {
            let base: String
            if let parsed = parsedByID[variant.id] {
                let langUpper = parsed.language.uppercased()
                if (languageCounts[parsed.language] ?? 0) <= 1 {
                    base = cappedBadge(langUpper)
                } else if let region = parsed.region {
                    let langRegionKey = "\(parsed.language)-\(region)"
                    if (regionCountsByLangRegion[langRegionKey] ?? 0) > 1, let script = parsed.script {
                        base = cappedBadge("\(langUpper)-\(script.uppercased())")
                    } else {
                        base = cappedBadge("\(langUpper)-\(region)")
                    }
                } else if let script = parsed.script {
                    base = cappedBadge("\(langUpper)-\(script.uppercased())")
                } else {
                    base = cappedBadge(langUpper)
                }
            } else {
                base = "LANG"
            }
            baseLabels.append((variant.id, base))
            baseLabelCounts[base, default: 0] += 1
        }

        // Second pass: disambiguate concurrent offline duplicates with deterministic 1-based suffix
        var seenDuplicateIndex: [String: Int] = [:]
        var result: [UUID: String] = [:]
        result.reserveCapacity(ordered.count)
        for (id, base) in baseLabels {
            if (baseLabelCounts[base] ?? 0) > 1 {
                let index = (seenDuplicateIndex[base] ?? 0) + 1
                seenDuplicateIndex[base] = index
                let suffix = " \(index)"
                let maxPrefixLen = max(1, maxBadgeCharacters - suffix.count)
                let prefix = base.count > maxPrefixLen ? String(base.prefix(maxPrefixLen)) : base
                result[id] = "\(prefix)\(suffix)"
            } else {
                result[id] = base
            }
        }
        return result
    }

    private static func cappedBadge(_ raw: String) -> String {
        guard !raw.isEmpty else { return "LANG" }
        return raw.count <= maxBadgeCharacters ? raw : String(raw.prefix(maxBadgeCharacters))
    }

    /// Human-readable localized language name for menus, tooltips, and VoiceOver labels
    /// (called on-demand, never inside tight list-row badge loops).
    static func localizedDisplayName(for localeIdentifier: String?, fallbackLocale: String = "en-US") -> String {
        let normalized = normalizeLocaleIdentifier(localeIdentifier)
            ?? normalizeLocaleIdentifier(fallbackLocale)
            ?? "en-US"
        if let preset = curatedPresets.first(where: { $0.localeIdentifier.caseInsensitiveCompare(normalized) == .orderedSame }) {
            return preset.displayName
        }
        return Locale.current.localizedString(forIdentifier: normalized) ?? normalized
    }

    // MARK: - Deterministic Ordering & Single-Pass O(N) Grouping

    /// Stable, deterministic ordering for variants inside a group:
    /// creation time ascending (so original track stays first while editing),
    /// tie-broken by normalized locale identifier and UUID.
    static func orderedVariants(_ variants: [DanteScript]) -> [DanteScript] {
        variants.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            let lhsLoc = lhs.localeIdentifier ?? ""
            let rhsLoc = rhs.localeIdentifier ?? ""
            if lhsLoc != rhsLoc {
                return lhsLoc < rhsLoc
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// Builds an O(1)-lookup dictionary mapping each valid `linkedVariantGroupID` to its
    /// deterministically ordered active siblings (capped at `maxVariantsPerGroup`).
    static func buildVariantIndex(from activeScripts: [DanteScript]) -> [UUID: [DanteScript]] {
        var buckets: [UUID: [DanteScript]] = [:]
        for script in activeScripts where !script.isDeleted {
            guard let groupID = validatedGroupID(script.linkedVariantGroupID) else { continue }
            buckets[groupID, default: []].append(script)
        }
        for (groupID, members) in buckets {
            if members.count > 1 {
                let sorted = orderedVariants(members)
                buckets[groupID] = sorted.count > maxVariantsPerGroup
                    ? Array(sorted.prefix(maxVariantsPerGroup))
                    : sorted
            }
        }
        return buckets
    }

    /// Returns ordered active siblings for `script` using an optional prebuilt index for O(1) lookup.
    /// Overflow scripts beyond `maxVariantsPerGroup` behave as standalone so no script is hidden.
    static func linkedVariants(
        for script: DanteScript?,
        in activeScripts: [DanteScript],
        prebuiltIndex: [UUID: [DanteScript]]? = nil
    ) -> [DanteScript] {
        guard let script, !script.isDeleted else { return [] }
        guard let groupID = validatedGroupID(script.linkedVariantGroupID) else { return [script] }
        if let prebuiltIndex, let indexed = prebuiltIndex[groupID], !indexed.isEmpty {
            return indexed.contains(where: { $0.id == script.id }) ? indexed : [script]
        }
        let matching = activeScripts.filter {
            !$0.isDeleted && validatedGroupID($0.linkedVariantGroupID) == groupID
        }
        guard !matching.isEmpty else { return [script] }
        let sorted = orderedVariants(matching)
        let capped = sorted.count > maxVariantsPerGroup ? Array(sorted.prefix(maxVariantsPerGroup)) : sorted
        return capped.contains(where: { $0.id == script.id }) ? capped : [script]
    }

    /// Finds a linked sibling matching `detectedLocaleIdentifier`, preferring exact script/region
    /// match (e.g. `zh-Hans` vs `zh-Hant`) before falling back to primary language match.
    static func matchingSiblingVariant(
        for activeScript: DanteScript,
        detectedLocaleIdentifier: String,
        in linkedVariants: [DanteScript]
    ) -> DanteScript? {
        let siblings = linkedVariants.filter { $0.id != activeScript.id && !$0.isDeleted }
        guard !siblings.isEmpty else { return nil }
        if let targetKey = canonicalDeduplicationKey(for: detectedLocaleIdentifier),
           let exact = siblings.first(where: { canonicalDeduplicationKey(for: $0.localeIdentifier) == targetKey }) {
            return exact
        }
        guard let targetParsed = parseLocaleTag(detectedLocaleIdentifier) else { return nil }
        if let targetScript = targetParsed.script {
            let scriptToken = "-\(targetScript.lowercased())"
            if let scriptMatch = siblings.first(where: { sibling in
                guard let parsed = parseLocaleTag(sibling.localeIdentifier) else { return false }
                return parsed.language == targetParsed.language
                    && (parsed.script == targetScript
                        || canonicalDeduplicationKey(for: sibling.localeIdentifier)?.contains(scriptToken) == true)
            }) {
                return scriptMatch
            }
        }
        return siblings.first { primaryLanguageCode($0.localeIdentifier) == targetParsed.language }
    }

    /// Returns `true` when `suppressedLanguage` (e.g. `"en"`, `"zh"`, `"zh-Hans"`) suppresses
    /// a language-detection suggestion with `detectedIdentifier` and `languageCode`.
    static func matchesSuppressedLanguage(
        _ suppressedLanguage: String?,
        detectedIdentifier: String,
        languageCode: String
    ) -> Bool {
        guard let suppressed = suppressedLanguage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !suppressed.isEmpty else { return false }
        if suppressed.caseInsensitiveCompare(detectedIdentifier) == .orderedSame
            || suppressed.caseInsensitiveCompare(languageCode) == .orderedSame {
            return true
        }
        let suppressedPrimary = primaryLanguageCode(suppressed)
        if !suppressedPrimary.isEmpty {
            let detectedPrimary = primaryLanguageCode(detectedIdentifier)
            if suppressedPrimary == languageCode.lowercased() || suppressedPrimary == detectedPrimary {
                return true
            }
        }
        return false
    }

    /// Single-pass O(N) grouping of `matchedScripts` into deduplicated project cards, partitioned
    /// into `pinned` and `unpinned` sections BEFORE rendering so mixed-pin groups appear once.
    ///
    /// - Representative prefers `selectedScriptID` if it is in `matchedScripts` for that group,
    ///   otherwise the first (highest-sorted) matched script in that group.
    /// - Sibling badges come from `allActiveScripts` (via `prebuiltIndex`) so searching Spanish text
    ///   still displays all linked tracks (`EN` | `ES` | `FR`) on the grouped project card.
    /// - Uses namespaced `ScriptLibraryCardID` (`.group(groupID)` vs `.single(script.id)`) so
    ///   unlinking an original source script never collides with its former group's `ForEach` ID.
    /// - Overflow scripts beyond `maxVariantsPerGroup` render as standalone cards so none disappear.
    static func groupedSections(
        matchedScripts: [DanteScript],
        allActiveScripts: [DanteScript],
        selectedScriptID: UUID?,
        fallbackLocale: String = "en-US",
        prebuiltIndex: [UUID: [DanteScript]]? = nil
    ) -> ScriptLibraryGroupedSections {
        let index = prebuiltIndex ?? buildVariantIndex(from: allActiveScripts)

        // Pre-pass: locate the selected script's group match in O(N) so representative selection is O(1).
        var selectedMatchByGroup: [UUID: DanteScript] = [:]
        if let selectedScriptID {
            for script in matchedScripts where !script.isDeleted && script.id == selectedScriptID {
                if let groupID = validatedGroupID(script.linkedVariantGroupID),
                   let siblings = index[groupID],
                   siblings.contains(where: { $0.id == script.id }) {
                    selectedMatchByGroup[groupID] = script
                }
                break
            }
        }

        var seenGroups = Set<UUID>()
        seenGroups.reserveCapacity(matchedScripts.count)
        var allGroups: [ScriptLibraryVariantGroup] = []
        allGroups.reserveCapacity(matchedScripts.count)
        var pinnedGroups: [ScriptLibraryVariantGroup] = []
        var unpinnedGroups: [ScriptLibraryVariantGroup] = []

        for script in matchedScripts where !script.isDeleted {
            if let groupID = validatedGroupID(script.linkedVariantGroupID),
               let siblings = index[groupID],
               siblings.count > 1,
               siblings.contains(where: { $0.id == script.id }) {
                guard seenGroups.insert(groupID).inserted else { continue }
                let representative = selectedMatchByGroup[groupID] ?? script
                let badges = badgeLabels(for: siblings, fallbackLocale: fallbackLocale)
                let isGroupPinned = siblings.contains(where: \.isPinned)
                let group = ScriptLibraryVariantGroup(
                    id: .group(groupID),
                    representative: representative,
                    variants: siblings,
                    badgeLabelsByID: badges,
                    isPinned: isGroupPinned
                )
                allGroups.append(group)
                if isGroupPinned {
                    pinnedGroups.append(group)
                } else {
                    unpinnedGroups.append(group)
                }
            } else {
                let badge = compactBadge(for: script.localeIdentifier, fallbackLocale: fallbackLocale)
                let group = ScriptLibraryVariantGroup(
                    id: .single(script.id),
                    representative: script,
                    variants: [script],
                    badgeLabelsByID: [script.id: badge],
                    isPinned: script.isPinned
                )
                allGroups.append(group)
                if script.isPinned {
                    pinnedGroups.append(group)
                } else {
                    unpinnedGroups.append(group)
                }
            }
        }

        return ScriptLibraryGroupedSections(
            pinned: pinnedGroups,
            unpinned: unpinnedGroups,
            all: allGroups
        )
    }

    // MARK: - Unified Pure CRUD & Sibling Fallback Mutations

    /// Atomically creates a linked language variant in `allScripts` (single sort, zero split mutations):
    /// - Normalizes `localeIdentifier` and deduplicates against source's effective locale and active
    ///   siblings BEFORE stamping `linkedVariantGroupID` or bumping `updatedAt`.
    /// - Enforces `maxVariantsPerGroup` cap and validates `folderID` against `validFolderIDs`.
    /// - Copies script structure (`title`, `pages`, `pageTitles`, `presetID`, `targetWPM`, `isPinned`,
    ///   validated `folderID`, `tags`) while clearing `speakerVoiceAssignments = nil`.
    static func createVariant(
        in allScripts: inout [DanteScript],
        sourceID: UUID,
        localeIdentifier: String,
        fallbackSourceLocale: String,
        validFolderIDs: Set<UUID>,
        now: Date = Date()
    ) -> ScriptVariantCreateOutcome {
        guard let normalizedTarget = normalizeLocaleIdentifier(localeIdentifier),
              let targetKey = canonicalDeduplicationKey(for: normalizedTarget) else {
            return .invalidLocale
        }
        guard let sourceIdx = allScripts.firstIndex(where: { $0.id == sourceID && !$0.isDeleted }) else {
            return .sourceNotFound
        }

        let source = allScripts[sourceIdx]
        let sourceEffectiveLocale = normalizeLocaleIdentifier(source.localeIdentifier)
            ?? normalizeLocaleIdentifier(fallbackSourceLocale)
            ?? "en-US"

        // Pre-stamp deduplication: never allocate a groupID or bump updatedAt when target matches source.
        if canonicalDeduplicationKey(for: sourceEffectiveLocale) == targetKey {
            return .existing(source)
        }

        // Check existing active siblings if source already belongs to a group.
        if let existingGroupID = validatedGroupID(source.linkedVariantGroupID) {
            let activeSiblings = allScripts.filter {
                !$0.isDeleted && validatedGroupID($0.linkedVariantGroupID) == existingGroupID
            }
            if let duplicate = activeSiblings.first(where: {
                canonicalDeduplicationKey(for: $0.localeIdentifier ?? sourceEffectiveLocale) == targetKey
            }) {
                return .existing(duplicate)
            }
            if activeSiblings.count >= maxVariantsPerGroup {
                return .groupLimitReached
            }
        }

        let groupID: UUID
        if let existingGroupID = validatedGroupID(source.linkedVariantGroupID) {
            groupID = existingGroupID
        } else if isValidGroupID(source.id),
                  !allScripts.contains(where: { !$0.isDeleted && validatedGroupID($0.linkedVariantGroupID) == source.id }) {
            groupID = source.id
        } else {
            // Former group still owns `source.id` after unlink (or source has a sentinel ID):
            // mint a fresh group ID so creating a new variant never silently re-absorbs into the old group.
            groupID = UUID()
        }

        // Stamp source with groupID and explicit localeIdentifier if missing.
        var latestTimestamp = now
        if allScripts[sourceIdx].linkedVariantGroupID != groupID || allScripts[sourceIdx].localeIdentifier == nil {
            allScripts[sourceIdx].linkedVariantGroupID = groupID
            if allScripts[sourceIdx].localeIdentifier == nil {
                allScripts[sourceIdx].localeIdentifier = sourceEffectiveLocale
            }
            let bumped = DanteScript.nextMonotonicTimestamp(after: source.syncTimestamp, now: now)
            allScripts[sourceIdx].updatedAt = bumped
            latestTimestamp = bumped
        }

        let validFolder = source.folderID.flatMap { validFolderIDs.contains($0) ? $0 : nil }
        let variantTimestamp = DanteScript.nextMonotonicTimestamp(after: latestTimestamp, now: now)
        let newVariant = DanteScript(
            title: source.title,
            pages: source.pages,
            presetID: source.presetID,
            targetWPM: source.targetWPM,
            isPinned: source.isPinned,
            createdAt: variantTimestamp,
            updatedAt: variantTimestamp,
            folderID: validFolder,
            tags: source.tags,
            pageTitles: source.pageTitles,
            localeIdentifier: normalizedTarget,
            speakerVoiceAssignments: nil,
            linkedVariantGroupID: groupID,
            hookVariants: source.hookVariants,
            activeHookVariantIndex: source.clampedActiveHookVariantIndex,
            packaging: source.normalizedPackaging
        )

        allScripts.insert(newVariant, at: 0)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        return .created(variant: newVariant, sourceStampedLocale: sourceEffectiveLocale)
    }

    /// Updates a script's `localeIdentifier` with strict BCP-47 normalization and sibling uniqueness check.
    static func setLocale(
        _ rawLocale: String?,
        for scriptID: UUID,
        in allScripts: inout [DanteScript],
        now: Date = Date()
    ) -> ScriptLocaleUpdateOutcome {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }) else {
            return .scriptNotFound
        }

        let normalized: String?
        if let rawLocale {
            guard let clean = normalizeLocaleIdentifier(rawLocale) else {
                return .invalidLocale
            }
            normalized = clean
        } else {
            normalized = nil
        }

        if let normalized,
           let targetKey = canonicalDeduplicationKey(for: normalized),
           let groupID = validatedGroupID(allScripts[idx].linkedVariantGroupID) {
            if let conflict = allScripts.first(where: {
                $0.id != scriptID
                    && !$0.isDeleted
                    && validatedGroupID($0.linkedVariantGroupID) == groupID
                    && canonicalDeduplicationKey(for: $0.localeIdentifier) == targetKey
            }) {
                return .conflictingSibling(conflict)
            }
        }

        if allScripts[idx].localeIdentifier == normalized {
            return .unchanged(allScripts[idx])
        }

        allScripts[idx].localeIdentifier = normalized
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp, now: now)
        let updated = allScripts[idx]
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        return .updated(updated)
    }

    /// Detaches a single script from its `linkedVariantGroupID` without mutating any siblings.
    @discardableResult
    static func unlinkVariant(
        id scriptID: UUID,
        in allScripts: inout [DanteScript],
        now: Date = Date()
    ) -> Bool {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }),
              allScripts[idx].linkedVariantGroupID != nil else {
            return false
        }
        allScripts[idx].linkedVariantGroupID = nil
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp, now: now)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        return true
    }

    /// Creates an independent standalone duplicate (preserving `localeIdentifier` and `packaging`, clearing `linkedVariantGroupID`).
    static func makeDuplicate(
        of existing: DanteScript,
        validFolderIDs: Set<UUID>
    ) -> DanteScript {
        let validFolder = existing.folderID.flatMap { validFolderIDs.contains($0) ? $0 : nil }
        return DanteScript(
            title: "\(existing.displayTitle) Copy",
            pages: existing.pages,
            presetID: existing.presetID,
            targetWPM: existing.targetWPM,
            isPinned: false,
            folderID: validFolder,
            tags: existing.tags,
            pageTitles: existing.pageTitles,
            localeIdentifier: existing.localeIdentifier,
            speakerVoiceAssignments: existing.speakerVoiceAssignments,
            linkedVariantGroupID: nil,
            hookVariants: existing.hookVariants,
            activeHookVariantIndex: existing.clampedActiveHookVariantIndex,
            packaging: existing.normalizedPackaging
        )
    }

    /// Selects a surviving sibling in the same variant group first when the active script is deleted
    /// (locally or via remote sync), falling back to `remainingVisible.first`.
    static func nextSelectionAfterDeleting(
        deletedScript: DanteScript?,
        remainingVisible: [DanteScript]
    ) -> DanteScript? {
        if let groupID = validatedGroupID(deletedScript?.linkedVariantGroupID) {
            let survivingSiblings = remainingVisible.filter {
                !$0.isDeleted && validatedGroupID($0.linkedVariantGroupID) == groupID
            }
            if let sibling = orderedVariants(survivingSiblings).first {
                return sibling
            }
        }
        return remainingVisible.first
    }

    /// Applies a pin/unpin toggle across all active siblings of a grouped project card (or the single script
    /// when standalone) so mixed-pin cards never get stuck in Pinned.
    @discardableResult
    static func setPinnedForGroup(
        representativeID: UUID,
        isPinned: Bool,
        in allScripts: inout [DanteScript],
        now: Date = Date()
    ) -> Bool {
        guard let rep = allScripts.first(where: { $0.id == representativeID && !$0.isDeleted }) else {
            return false
        }
        let targetGroupID = validatedGroupID(rep.linkedVariantGroupID)
        var didChange = false
        for idx in allScripts.indices where !allScripts[idx].isDeleted {
            let matches: Bool
            if let targetGroupID {
                matches = validatedGroupID(allScripts[idx].linkedVariantGroupID) == targetGroupID
            } else {
                matches = allScripts[idx].id == representativeID
            }
            if matches && allScripts[idx].isPinned != isPinned {
                allScripts[idx].isPinned = isPinned
                allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp, now: now)
                didChange = true
            }
        }
        if didChange {
            allScripts = ScriptLibraryPersistence.sorted(allScripts)
        }
        return didChange
    }

    /// Moves all active siblings of a grouped project card (or the single script when standalone)
    /// into `folderID` so one project card does not split across folders.
    @discardableResult
    static func moveGroupToFolder(
        representativeID: UUID,
        folderID: UUID?,
        validFolderIDs: Set<UUID>,
        in allScripts: inout [DanteScript],
        now: Date = Date()
    ) -> Bool {
        guard let rep = allScripts.first(where: { $0.id == representativeID && !$0.isDeleted }) else {
            return false
        }
        let validatedFolder = folderID.flatMap { validFolderIDs.contains($0) ? $0 : nil }
        let targetGroupID = validatedGroupID(rep.linkedVariantGroupID)
        var didChange = false
        for idx in allScripts.indices where !allScripts[idx].isDeleted {
            let matches: Bool
            if let targetGroupID {
                matches = validatedGroupID(allScripts[idx].linkedVariantGroupID) == targetGroupID
            } else {
                matches = allScripts[idx].id == representativeID
            }
            if matches && allScripts[idx].folderID != validatedFolder {
                allScripts[idx].folderID = validatedFolder
                allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp, now: now)
                didChange = true
            }
        }
        if didChange {
            allScripts = ScriptLibraryPersistence.sorted(allScripts)
        }
        return didChange
    }
}
