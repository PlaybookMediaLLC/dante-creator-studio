//
//  PronunciationDictionary.swift
//  Dante for Creators
//
//  Unified custom pronunciation dictionary serving Smart Follow ASR aliases (`#39`),
//  teleprompter phonetic reading guides (`#39`), and on-device TTS spoken aliases / IPA
//  overrides (`#97`). Supports personal + per-project (script-scoped) precedence,
//  per-segment selective cache hashing, hardened local JSON persistence (100% Developer ID
//  parity), and sibling `PronunciationSyncTransport` (`DantePronunciationRecord`) without
//  modifying `ScriptSyncTransport`.
//

import CoreGraphics
import Foundation
import Observation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(CloudKit)
@preconcurrency import CloudKit
#endif

// MARK: - Sanitization & Resource Bounds

nonisolated enum PronunciationEntryLimits {
    static let maxTermLength = 120
    static let maxTermWords = 8
    static let maxSplitTermTokens = 24
    static let maxDisplayPhoneticHintLength = 80
    static let maxSynthesisSpokenAliasLength = 200
    static let maxSynthesisIPALength = 200
    static let maxAliasesPerEntry = 20
    static let maxAliasLength = 120
    static let maxAliasTokens = 8
    static let maxSyllablesPerField = 32
    static let maxSyllableLength = 32
    static let maxLocaleIdentifierLength = 32
    static let maxDictionaryEntries = 2_000
    static let maxEntryEncodedBytes = 32 * 1024
    static let maxRemotePayloadBytes = 64 * 1024
    static let maxPersistenceFileBytes = 5 * 1024 * 1024
    static let maxContextualStringLength = 64

    /// Strips ASCII/Unicode control characters, line/paragraph separators, bidi overrides/isolates,
    /// private-use, surrogates, and unassigned scalars while preserving legitimate combining marks
    /// (IPA/accents/furigana) and capping Unicode scalar amplification.
    static func sanitizeText(_ raw: String, maxLength: Int) -> String {
        guard !raw.isEmpty, maxLength > 0 else { return "" }
        let maxScalars = maxLength * 4
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLength * 2))
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            // Map CR/LF/Tab and Unicode line/paragraph separators to single whitespace
            if v == 0x09 || v == 0x0A || v == 0x0D || v == 0x2028 || v == 0x2029 {
                pendingSpace = !scalars.isEmpty
                continue
            }
            // Strip C0/C1 control chars
            if v < 0x20 || (v >= 0x7F && v <= 0x9F) {
                continue
            }
            // Strip bidi override/isolate/directional formatting marks (spoofing defense)
            if v == 0x061C || v == 0x200E || v == 0x200F
                || (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069) {
                continue
            }
            // Strip general control/format/private-use/surrogate/unassigned categories
            switch scalar.properties.generalCategory {
            case .control, .format, .privateUse, .surrogate, .unassigned:
                continue
            default:
                break
            }
            if scalar.properties.isWhitespace {
                pendingSpace = !scalars.isEmpty
                continue
            }
            if pendingSpace {
                guard scalars.count < maxScalars else { break }
                scalars.append(" ")
                pendingSpace = false
            }
            guard scalars.count < maxScalars else { break }
            scalars.append(scalar)
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > maxLength else { return cleaned }
        return String(cleaned.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func sanitizeTerm(_ raw: String) -> String {
        let cleaned = sanitizeText(raw, maxLength: maxTermLength)
        guard !cleaned.isEmpty else { return "" }
        let words = cleaned.split(whereSeparator: \.isWhitespace)
        guard words.count > maxTermWords else { return cleaned }
        return words.prefix(maxTermWords).joined(separator: " ")
    }

    static func sanitizeSyllableList(
        _ raw: [String]?,
        maxCount: Int = maxSyllablesPerField,
        maxItemLength: Int = maxSyllableLength
    ) -> [String]? {
        guard let raw, !raw.isEmpty else { return nil }
        var result: [String] = []
        result.reserveCapacity(min(raw.count, maxCount))
        for item in raw {
            let cleaned = sanitizeText(item, maxLength: maxItemLength)
            guard !cleaned.isEmpty else { continue }
            result.append(cleaned)
            if result.count >= maxCount { break }
        }
        return result.isEmpty ? nil : result
    }

    static func sanitizeAliases(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(min(raw.count, maxAliasesPerEntry))
        for item in raw {
            let cleaned = sanitizeText(item, maxLength: maxAliasLength)
            guard !cleaned.isEmpty else { continue }
            let words = cleaned.split(whereSeparator: \.isWhitespace)
            guard !words.isEmpty else { continue }
            let bounded = words.count > maxAliasTokens
                ? words.prefix(maxAliasTokens).joined(separator: " ")
                : cleaned
            let key = bounded.lowercased()
            if seen.insert(key).inserted {
                result.append(bounded)
                if result.count >= maxAliasesPerEntry { break }
            }
        }
        return result
    }

    static func sanitizeLocale(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            return (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || (v >= 0x30 && v <= 0x39) // 0-9
                || v == 0x2D // -
                || v == 0x5F // _
        }
        let cleaned = String(String.UnicodeScalarView(filtered).prefix(maxLocaleIdentifierLength))
        return cleaned.isEmpty ? "en-US" : cleaned
    }
}

// MARK: - Unified Phonetic Hint Typography & Contrast Contract

nonisolated enum PhoneticHintTypography {
    static let minimumFontSize: CGFloat = 10.5
    static let maximumFontSize: CGFloat = 32.0
    static let bodyScaleRatio: CGFloat = 0.44
    static let verticalGap: CGFloat = 2.0
    static let horizontalGutter: CGFloat = 6.0

    /// Clamped ruby font size readable at camera distance on Notch (10.5pt+) and never oversized on External Display (<=32pt).
    static func fontSize(forBodyPointSize bodyPointSize: CGFloat) -> CGFloat {
        guard bodyPointSize.isFinite, bodyPointSize > 0 else { return minimumFontSize }
        let scaled = (bodyPointSize * bodyScaleRatio * 2.0).rounded() / 2.0
        return min(maximumFontSize, max(minimumFontSize, scaled))
    }

    /// Reserved vertical headroom above a line bearing at least one phonetic hint.
    static func headroom(forBodyPointSize bodyPointSize: CGFloat) -> CGFloat {
        ceil(fontSize(forBodyPointSize: bodyPointSize) * 1.25 + verticalGap + 2.0)
    }

    /// Subordinate opacity hierarchy matching teleprompter read/active/unread contrast.
    static func opacity(isRead: Bool, isCurrentWord: Bool, isTracking: Bool) -> Double {
        guard isTracking else { return 0.78 }
        if isCurrentWord { return 0.92 }
        if isRead { return 0.28 }
        return 0.75
    }

    /// High-contrast surface-adapted RGB ink for ruby labels across Dark, Light, and translucent Glass/Camera overlays.
    static func resolvedRGB(isDarkSurface: Bool, isTranslucentSurface: Bool) -> (red: Double, green: Double, blue: Double) {
        if isDarkSurface {
            return isTranslucentSurface
                ? (red: 0.94, green: 0.97, blue: 1.0)
                : (red: 0.78, green: 0.87, blue: 0.99)
        } else {
            return (red: 0.12, green: 0.16, blue: 0.23) // Slate-900 class ink for WCAG AA on Light/Glass
        }
    }
}

// MARK: - Models

nonisolated enum PronunciationScope: Equatable, Hashable, Codable, Sendable {
    case personal
    case project(UUID)

    var sortPriority: Int {
        switch self {
        case .project: return 0
        case .personal: return 1
        }
    }

    var canonicalKey: String {
        switch self {
        case .personal: return "personal"
        case .project(let id): return "project:\(id.uuidString)"
        }
    }
}

nonisolated struct PronunciationEntry: Identifiable, Equatable, Hashable, Codable, Sendable {
    static let syncDateToleranceSeconds: TimeInterval = 0.002

    var id: UUID
    var term: String
    var displayPhoneticHint: String?
    /// Alternate recognizer spellings fed to `PromptMatcher` (`#39`).
    var asrRecognitionAliases: [String]
    /// Plain-text spoken rewrite used before G2P or by Apple Speech fallback.
    var synthesisSpokenAlias: String?
    /// Misaki / IPA string validated against the loaded Kokoro variant's `vocab.json`.
    var synthesisIPA: String?
    var mandarinPinyin: [String]?
    var mandarinBopomofo: [String]?
    var localeIdentifier: String
    var scope: PronunciationScope
    var updatedAt: Date
    var deletedAt: Date?

    init(
        id: UUID = UUID(),
        term: String,
        displayPhoneticHint: String? = nil,
        asrRecognitionAliases: [String] = [],
        synthesisSpokenAlias: String? = nil,
        synthesisIPA: String? = nil,
        mandarinPinyin: [String]? = nil,
        mandarinBopomofo: [String]? = nil,
        localeIdentifier: String = "en-US",
        scope: PronunciationScope = .personal,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.term = PronunciationEntryLimits.sanitizeTerm(term)
        let cleanedHint = displayPhoneticHint.map {
            PronunciationEntryLimits.sanitizeText($0, maxLength: PronunciationEntryLimits.maxDisplayPhoneticHintLength)
        }
        self.displayPhoneticHint = (cleanedHint?.isEmpty == false) ? cleanedHint : nil
        self.asrRecognitionAliases = PronunciationEntryLimits.sanitizeAliases(asrRecognitionAliases)
        let cleanedSpoken = synthesisSpokenAlias.map {
            PronunciationEntryLimits.sanitizeText($0, maxLength: PronunciationEntryLimits.maxSynthesisSpokenAliasLength)
        }
        self.synthesisSpokenAlias = (cleanedSpoken?.isEmpty == false) ? cleanedSpoken : nil
        let cleanedIPA = synthesisIPA.map {
            PronunciationEntryLimits.sanitizeText($0, maxLength: PronunciationEntryLimits.maxSynthesisIPALength)
        }
        self.synthesisIPA = (cleanedIPA?.isEmpty == false) ? cleanedIPA : nil
        self.mandarinPinyin = PronunciationEntryLimits.sanitizeSyllableList(mandarinPinyin)
        self.mandarinBopomofo = PronunciationEntryLimits.sanitizeSyllableList(mandarinBopomofo)
        self.localeIdentifier = PronunciationEntryLimits.sanitizeLocale(localeIdentifier)
        self.scope = scope
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    func sanitized() -> PronunciationEntry {
        PronunciationEntry(
            id: id,
            term: term,
            displayPhoneticHint: displayPhoneticHint,
            asrRecognitionAliases: asrRecognitionAliases,
            synthesisSpokenAlias: synthesisSpokenAlias,
            synthesisIPA: synthesisIPA,
            mandarinPinyin: mandarinPinyin,
            mandarinBopomofo: mandarinBopomofo,
            localeIdentifier: localeIdentifier,
            scope: scope,
            updatedAt: updatedAt,
            deletedAt: deletedAt
        )
    }

    var isDeleted: Bool { deletedAt != nil }

    var syncTimestamp: Date {
        if let deletedAt {
            return max(updatedAt, deletedAt)
        }
        return updatedAt
    }

    var normalizedTermKey: String {
        term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var baseLanguageCode: String {
        localeIdentifier
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map { String($0).lowercased() } ?? "en"
    }

    /// Monotonic local mutation timestamp strictly newer than `existing` (mirrors `DanteScript.nextMonotonicTimestamp`).
    static func nextMonotonicTimestamp(after existing: Date?, now: Date = Date()) -> Date {
        guard let existing else { return now }
        let minimumNext = existing.addingTimeInterval(0.001)
        return max(now, minimumNext)
    }

    /// Tolerance-aware equivalence check used by dirty-push detection to prevent sub-millisecond JSON rounding loops.
    func isSyncEquivalent(to other: PronunciationEntry) -> Bool {
        guard id == other.id,
              term == other.term,
              displayPhoneticHint == other.displayPhoneticHint,
              asrRecognitionAliases == other.asrRecognitionAliases,
              synthesisSpokenAlias == other.synthesisSpokenAlias,
              synthesisIPA == other.synthesisIPA,
              mandarinPinyin == other.mandarinPinyin,
              mandarinBopomofo == other.mandarinBopomofo,
              localeIdentifier == other.localeIdentifier,
              scope == other.scope else {
            return false
        }
        let tol = Self.syncDateToleranceSeconds
        guard abs(updatedAt.timeIntervalSince(other.updatedAt)) <= tol else {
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

    /// Deterministic tie-breaker ensuring `PronunciationDictionary.merge(local: a, remote: b)` is strictly commutative.
    var canonicalTieBreakerKey: String {
        [
            term,
            displayPhoneticHint ?? "",
            asrRecognitionAliases.joined(separator: "\u{1F}"),
            synthesisSpokenAlias ?? "",
            synthesisIPA ?? "",
            (mandarinPinyin ?? []).joined(separator: "\u{1F}"),
            (mandarinBopomofo ?? []).joined(separator: "\u{1F}"),
            localeIdentifier,
            scope.canonicalKey,
        ].joined(separator: "\u{1E}")
    }
}

nonisolated struct PronunciationDictionary: Equatable, Codable, Sendable {
    var entries: [PronunciationEntry]

    init(entries: [PronunciationEntry] = []) {
        self.entries = entries
    }

    var activeEntries: [PronunciationEntry] {
        entries.filter { !$0.isDeleted && !$0.term.isEmpty }
    }

    /// Upserts an entry scoped by `(normalizedTermKey, scope, baseLanguageCode)` while preserving
    /// its existing UUID (for CloudKit LWW sync) and optionally merging ASR aliases without
    /// clobbering existing phonetic hints or TTS spoken alias / IPA settings.
    /// When `replacingID` is provided (explicit edit-in-place), updates that record's UUID in place
    /// (supporting term renames and scope changes) and soft-deletes any colliding active entry so
    /// CloudKit never resurrects duplicate UUIDs.
    mutating func upsert(
        _ rawEntry: PronunciationEntry,
        replacingID: UUID? = nil,
        mergeAliasesOnly: Bool = false,
        now: Date = Date()
    ) {
        let entry = rawEntry.sanitized()
        let key = entry.normalizedTermKey
        guard !key.isEmpty else { return }

        let targetIndex: Int?
        if let replacingID, let idx = entries.firstIndex(where: { $0.id == replacingID }) {
            targetIndex = idx
        } else if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
            targetIndex = idx
        } else {
            // Prefer matching an active entry over an older tombstone for the same semantic key.
            let matchingIndices = entries.indices.filter { idx in
                let candidate = entries[idx]
                return candidate.normalizedTermKey == key
                    && candidate.scope == entry.scope
                    && candidate.baseLanguageCode == entry.baseLanguageCode
            }
            targetIndex = matchingIndices
                .sorted { lhs, rhs in
                    let a = entries[lhs]
                    let b = entries[rhs]
                    if a.isDeleted != b.isDeleted { return !a.isDeleted }
                    return a.syncTimestamp > b.syncTimestamp
                }
                .first
        }

        let targetID: UUID
        if let idx = targetIndex {
            var existing = entries[idx]
            targetID = existing.id
            let nextTimestamp = PronunciationEntry.nextMonotonicTimestamp(after: existing.syncTimestamp, now: now)
            if mergeAliasesOnly {
                var mergedAliases = existing.asrRecognitionAliases
                for alias in entry.asrRecognitionAliases where !mergedAliases.contains(where: { $0.caseInsensitiveCompare(alias) == .orderedSame }) {
                    mergedAliases.append(alias)
                }
                existing.asrRecognitionAliases = PronunciationEntryLimits.sanitizeAliases(mergedAliases)
                existing.deletedAt = nil
                existing.updatedAt = nextTimestamp
            } else {
                existing.term = entry.term
                existing.displayPhoneticHint = entry.displayPhoneticHint
                existing.asrRecognitionAliases = entry.asrRecognitionAliases
                existing.synthesisSpokenAlias = entry.synthesisSpokenAlias
                existing.synthesisIPA = entry.synthesisIPA
                existing.mandarinPinyin = entry.mandarinPinyin
                existing.mandarinBopomofo = entry.mandarinBopomofo
                existing.localeIdentifier = entry.localeIdentifier
                existing.scope = entry.scope
                existing.deletedAt = nil
                existing.updatedAt = nextTimestamp
            }
            entries[idx] = existing
        } else {
            var inserted = entry
            inserted.deletedAt = nil
            inserted.updatedAt = max(inserted.updatedAt, now)
            targetID = inserted.id
            entries.append(inserted)
        }

        // Soft-delete any other active entries colliding on the same semantic key so CloudKit never resurrects duplicates.
        for idx in entries.indices where entries[idx].id != targetID && !entries[idx].isDeleted {
            let candidate = entries[idx]
            if candidate.normalizedTermKey == key
                && candidate.scope == entry.scope
                && candidate.baseLanguageCode == entry.baseLanguageCode {
                let ts = PronunciationEntry.nextMonotonicTimestamp(after: candidate.syncTimestamp, now: now)
                entries[idx].deletedAt = ts
                entries[idx].updatedAt = ts
            }
        }

        enforceEntryBound()
    }

    /// Soft-deletes an entry by ID with a monotonic tombstone timestamp.
    mutating func deleteEntry(id: UUID, at now: Date = Date()) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        let ts = PronunciationEntry.nextMonotonicTimestamp(after: entries[idx].syncTimestamp, now: now)
        entries[idx].deletedAt = ts
        entries[idx].updatedAt = ts
    }

    static func canonicalBounded(_ rawEntries: [PronunciationEntry]) -> [PronunciationEntry] {
        let bounded: [PronunciationEntry]
        if rawEntries.count <= PronunciationEntryLimits.maxDictionaryEntries {
            bounded = rawEntries
        } else {
            let order: (PronunciationEntry, PronunciationEntry) -> Bool = { lhs, rhs in
                if lhs.syncTimestamp != rhs.syncTimestamp {
                    return lhs.syncTimestamp > rhs.syncTimestamp
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            let active = rawEntries.filter { !$0.isDeleted }.sorted(by: order)
            let tombstones = rawEntries.filter(\.isDeleted).sorted(by: order)
            let keptActive = Array(active.prefix(PronunciationEntryLimits.maxDictionaryEntries))
            let remaining = max(0, PronunciationEntryLimits.maxDictionaryEntries - keptActive.count)
            bounded = keptActive + Array(tombstones.prefix(remaining))
        }
        return bounded.sorted { lhs, rhs in
            if lhs.normalizedTermKey != rhs.normalizedTermKey {
                return lhs.normalizedTermKey < rhs.normalizedTermKey
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private mutating func enforceEntryBound() {
        entries = Self.canonicalBounded(entries)
    }

    /// Resolves effective entries for a given `(scriptID, localeIdentifier)` where project-scoped
    /// entries strictly override personal entries for the same normalized term (whole-entry replacement).
    func resolvedEntries(
        for scriptID: UUID?,
        localeIdentifier: String = "en-US"
    ) -> [PronunciationEntry] {
        let baseLang = localeIdentifier
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map { String($0).lowercased() } ?? "en"

        let eligible = activeEntries.filter { entry in
            let scopeMatches: Bool
            switch entry.scope {
            case .personal:
                scopeMatches = true
            case .project(let targetID):
                scopeMatches = (scriptID == targetID)
            }
            guard scopeMatches else { return false }
            return entry.baseLanguageCode == baseLang
        }

        var winnersByTerm: [String: PronunciationEntry] = [:]
        for entry in eligible {
            let key = entry.normalizedTermKey
            guard !key.isEmpty else { continue }
            if let existing = winnersByTerm[key] {
                if entry.scope.sortPriority < existing.scope.sortPriority {
                    winnersByTerm[key] = entry
                } else if entry.scope.sortPriority == existing.scope.sortPriority {
                    if entry.updatedAt > existing.updatedAt
                        || (entry.updatedAt == existing.updatedAt && entry.id.uuidString < existing.id.uuidString) {
                        winnersByTerm[key] = entry
                    }
                }
            } else {
                winnersByTerm[key] = entry
            }
        }

        // Sort longest-term-first so multi-word brands match before substrings
        return winnersByTerm.values.sorted { lhs, rhs in
            if lhs.term.count != rhs.term.count { return lhs.term.count > rhs.term.count }
            return lhs.normalizedTermKey < rhs.normalizedTermKey
        }
    }

    /// Returns `[term: [aliases]]` dictionary ready for `PromptMatcher` ASR recognition boosting (`#39`).
    func asrAliasMap(for scriptID: UUID?, localeIdentifier: String = "en-US") -> [String: [String]] {
        var result: [String: [String]] = [:]
        for entry in resolvedEntries(for: scriptID, localeIdentifier: localeIdentifier) {
            guard !entry.asrRecognitionAliases.isEmpty else { continue }
            result[entry.term] = entry.asrRecognitionAliases
        }
        return result
    }

    // MARK: - O(W + D) Token-Indexed Teleprompter Phonetic Hints & Contextual Strings

    private static let outerWrapperPunctuation: Set<Character> = Set(
        "()[]{}'\"“”‘’,.!?;:—–…«»。，、！？（）「」『』،؛؟"
    )
    private static let internalSentencePunctuation: Set<Character> = Set(
        ".!?;:,。！？；：،؛؟"
    )
    private static let openingWrapperPunctuation: Set<Character> = Set(
        "([{'\"“‘«（（「『"
    )

    /// Strips ONLY outer wrapper/sentence punctuation while preserving meaningful symbols (`#`, `+`, `$`, `&`).
    private static func normalizedHintToken(_ raw: String) -> String {
        var start = raw.startIndex
        var end = raw.endIndex
        while start < end, outerWrapperPunctuation.contains(raw[start]) {
            start = raw.index(after: start)
        }
        while end > start {
            let prev = raw.index(before: end)
            if outerWrapperPunctuation.contains(raw[prev]) {
                end = prev
            } else {
                break
            }
        }
        guard start < end else { return "" }
        return String(raw[start..<end]).lowercased()
    }

    private static func hasTrailingSentencePunctuation(_ raw: String) -> Bool {
        guard let last = raw.last else { return false }
        return internalSentencePunctuation.contains(last)
    }

    private static func hasLeadingOpeningPunctuation(_ raw: String) -> Bool {
        guard let first = raw.first else { return false }
        return openingWrapperPunctuation.contains(first)
    }

    private struct IndexedTermCandidate {
        let normalizedTokens: [String]
        let rawLowerTokens: [String]
        let termLength: Int
        let term: String
        let hint: String?
    }

    private struct MatchedTermSpan {
        let startWordIndex: Int
        let tokenCount: Int
        let termLength: Int
        let startWordID: Int
        let term: String
        let hint: String?
    }

    /// Single-pass $O(W + D)$ token-indexed matcher over `PromptScript.words` (zero `NSRegularExpression`).
    /// Handles CJK single-character `PromptWord` splits, preserves `C#`/`C++`, prevents cross-sentence/paragraph
    /// multi-word false matches, skips `[cues]` and `# Headings`, and accepts longest non-overlapping spans.
    private func matchTermSpans(
        in script: PromptScript,
        scriptID: UUID?,
        localeIdentifier: String,
        requireHint: Bool
    ) -> [MatchedTermSpan] {
        guard !script.words.isEmpty else { return [] }
        let resolved = resolvedEntries(for: scriptID, localeIdentifier: localeIdentifier)
        guard !resolved.isEmpty else { return [] }

        var bucketsByFirstToken: [String: [IndexedTermCandidate]] = [:]
        var hasCandidates = false

        for entry in resolved {
            if requireHint {
                guard let hint = entry.displayPhoneticHint, !hint.isEmpty else { continue }
            }
            let rawTermWords = PromptMarkupParser.splitWordsWithRanges(entry.term).map(\.word)
            guard !rawTermWords.isEmpty, rawTermWords.count <= PronunciationEntryLimits.maxSplitTermTokens else { continue }
            let rawLower = rawTermWords.map { $0.lowercased() }
            let normTokens = rawTermWords.map { word -> String in
                let norm = Self.normalizedHintToken(word)
                return norm.isEmpty ? word.lowercased() : norm
            }
            guard let firstNorm = normTokens.first, !firstNorm.isEmpty else { continue }
            let candidate = IndexedTermCandidate(
                normalizedTokens: normTokens,
                rawLowerTokens: rawLower,
                termLength: entry.term.count,
                term: entry.term,
                hint: entry.displayPhoneticHint
            )
            bucketsByFirstToken[firstNorm, default: []].append(candidate)
            if let firstRaw = rawLower.first, firstRaw != firstNorm {
                bucketsByFirstToken[firstRaw, default: []].append(candidate)
            }
            hasCandidates = true
        }

        guard hasCandidates else { return [] }

        for key in bucketsByFirstToken.keys {
            bucketsByFirstToken[key]?.sort { lhs, rhs in
                if lhs.normalizedTokens.count != rhs.normalizedTokens.count {
                    return lhs.normalizedTokens.count > rhs.normalizedTokens.count
                }
                return lhs.termLength > rhs.termLength
            }
        }

        let words = script.words
        let paragraphBreaks = script.paragraphBreakWordIndices
        let wordCount = words.count

        // Lazily cache normalized/lowercased tokens for script words we inspect
        var normalizedWordCache: [String?] = Array(repeating: nil, count: wordCount)
        var rawLowerWordCache: [String?] = Array(repeating: nil, count: wordCount)

        func rawLowerWord(at idx: Int) -> String {
            if let cached = rawLowerWordCache[idx] { return cached }
            let val = words[idx].text.lowercased()
            rawLowerWordCache[idx] = val
            return val
        }

        func normWord(at idx: Int) -> String {
            if let cached = normalizedWordCache[idx] { return cached }
            let val = Self.normalizedHintToken(words[idx].text)
            normalizedWordCache[idx] = val
            return val
        }

        func tokenMatches(at wordIdx: Int, expectedNorm: String, expectedRawLower: String) -> Bool {
            let raw = rawLowerWord(at: wordIdx)
            if raw == expectedRawLower { return true }
            let norm = normWord(at: wordIdx)
            if !norm.isEmpty && norm == expectedNorm { return true }
            // Match possessive trailing `'s` / `’s` for single-word Latin terms (e.g., `NVIDIA's` -> `NVIDIA`)
            if norm.count == expectedNorm.count + 2,
               (norm.hasSuffix("'s") || norm.hasSuffix("’s")),
               String(norm.dropLast(2)) == expectedNorm {
                return true
            }
            return false
        }

        var rawMatches: [MatchedTermSpan] = []

        for i in 0..<wordCount {
            let startWord = words[i]
            guard !startWord.isAnnotation else { continue }

            let firstRaw = rawLowerWord(at: i)
            let firstNorm = normWord(at: i)
            let possessiveStem: String? = (firstNorm.hasSuffix("'s") || firstNorm.hasSuffix("’s"))
                ? String(firstNorm.dropLast(2))
                : nil

            // Check every distinct bucket among raw, normalized, and possessive stem so a
            // non-matching multi-word entry in `firstRaw` never shadows a valid entry in `firstNorm`/`stem`.
            var lookupKeys: [String] = []
            lookupKeys.reserveCapacity(3)
            if !firstRaw.isEmpty { lookupKeys.append(firstRaw) }
            if !firstNorm.isEmpty && firstNorm != firstRaw { lookupKeys.append(firstNorm) }
            if let stem = possessiveStem, !stem.isEmpty, stem != firstRaw, stem != firstNorm {
                lookupKeys.append(stem)
            }

            var bestCandidate: IndexedTermCandidate? = nil
            for key in lookupKeys {
                guard let candidates = bucketsByFirstToken[key] else { continue }
                for candidate in candidates {
                    let k = candidate.normalizedTokens.count
                    if let currentBest = bestCandidate {
                        if k < currentBest.normalizedTokens.count { break }
                        if k == currentBest.normalizedTokens.count && candidate.termLength <= currentBest.termLength {
                            continue
                        }
                    }
                    guard i + k <= wordCount else { continue }

                    var allMatch = true
                    for j in 0..<k {
                        let wordIdx = i + j
                        let w = words[wordIdx]
                        if w.isAnnotation {
                            allMatch = false
                            break
                        }
                        if j > 0 {
                            if paragraphBreaks.contains(w.id) || Self.hasLeadingOpeningPunctuation(w.text) {
                                allMatch = false
                                break
                            }
                        }
                        if j < k - 1
                            && Self.hasTrailingSentencePunctuation(w.text)
                            && !Self.hasTrailingSentencePunctuation(candidate.rawLowerTokens[j]) {
                            allMatch = false
                            break
                        }
                        if !tokenMatches(
                            at: wordIdx,
                            expectedNorm: candidate.normalizedTokens[j],
                            expectedRawLower: candidate.rawLowerTokens[j]
                        ) {
                            allMatch = false
                            break
                        }
                    }

                    if allMatch {
                        bestCandidate = candidate
                        break
                    }
                }
            }

            if let matched = bestCandidate {
                let k = matched.normalizedTokens.count
                rawMatches.append(
                    MatchedTermSpan(
                        startWordIndex: i,
                        tokenCount: k,
                        termLength: matched.termLength,
                        startWordID: startWord.id,
                        term: matched.term,
                        hint: matched.hint
                    )
                )
            }
        }

        guard !rawMatches.isEmpty else { return [] }

        // Global longest-term-first non-overlapping interval selection in O(M log M)
        rawMatches.sort { lhs, rhs in
            if lhs.tokenCount != rhs.tokenCount { return lhs.tokenCount > rhs.tokenCount }
            if lhs.termLength != rhs.termLength { return lhs.termLength > rhs.termLength }
            return lhs.startWordIndex < rhs.startWordIndex
        }

        var occupiedIndices = Set<Int>()
        occupiedIndices.reserveCapacity(rawMatches.count * 2)
        var accepted: [MatchedTermSpan] = []
        accepted.reserveCapacity(rawMatches.count)

        for match in rawMatches {
            let endIdx = match.startWordIndex + match.tokenCount
            var overlaps = false
            for idx in match.startWordIndex..<endIdx {
                if occupiedIndices.contains(idx) {
                    overlaps = true
                    break
                }
            }
            guard !overlaps else { continue }
            for idx in match.startWordIndex..<endIdx {
                occupiedIndices.insert(idx)
            }
            accepted.append(match)
        }

        return accepted.sorted { $0.startWordIndex < $1.startWordIndex }
    }

    /// Maps matched `PromptWord.id` → `displayPhoneticHint` for clean ruby rendering above teleprompter words (`#39`).
    /// Multi-word terms anchor cleanly on the first matched word without duplicating hints across words.
    func phoneticHints(
        for script: PromptScript,
        scriptID: UUID?,
        localeIdentifier: String = "en-US"
    ) -> [Int: String] {
        let spans = matchTermSpans(
            in: script,
            scriptID: scriptID,
            localeIdentifier: localeIdentifier,
            requireHint: true
        )
        guard !spans.isEmpty else { return [:] }
        var result: [Int: String] = [:]
        result.reserveCapacity(spans.count)
        for span in spans {
            if let hint = span.hint, !hint.isEmpty {
                result[span.startWordID] = hint
            }
        }
        return result
    }

    /// Returns sanitized contextual strings strictly scoped to dictionary terms that actually appear
    /// in `script` (never leaking unrelated personal dictionary entries to remote Apple ASR servers).
    func contextualStrings(
        for script: PromptScript,
        scriptID: UUID?,
        localeIdentifier: String = "en-US",
        limit: Int = 50
    ) -> [String] {
        guard limit > 0 else { return [] }
        let spans = matchTermSpans(
            in: script,
            scriptID: scriptID,
            localeIdentifier: localeIdentifier,
            requireHint: false
        )
        var seen = Set<String>()
        var result: [String] = []
        for span in spans {
            let cleaned = PronunciationEntryLimits.sanitizeText(
                span.term,
                maxLength: PronunciationEntryLimits.maxContextualStringLength
            )
            guard !cleaned.isEmpty, seen.insert(cleaned.lowercased()).inserted else { continue }
            result.append(cleaned)
            if result.count >= limit { break }
        }
        return result
    }

    /// Returns only the resolved entries that actually appear as whole-token matches inside `segmentText`.
    /// Used for per-segment selective cache invalidation (`#96`, `#97`).
    func matchedEntries(
        in segmentText: String,
        scriptID: UUID?,
        localeIdentifier: String = "en-US"
    ) -> [PronunciationEntry] {
        guard !segmentText.isEmpty else { return [] }
        let candidates = resolvedEntries(for: scriptID, localeIdentifier: localeIdentifier)
        return candidates.filter { entry in
            Self.containsWholeTerm(entry.term, in: segmentText)
        }
    }

    /// Computes a deterministic SHA-256 hash covering ONLY the TTS pronunciation entries matched in `segmentText`.
    /// Editing an unrelated pronunciation term or display-only phonetic hint leaves this hash unchanged so unchanged segments keep cache hits.
    func segmentLexiconHash(
        for segmentText: String,
        scriptID: UUID?,
        localeIdentifier: String = "en-US"
    ) -> String {
        let matched = matchedEntries(in: segmentText, scriptID: scriptID, localeIdentifier: localeIdentifier)
        guard !matched.isEmpty else { return "none" }
        let canonical = matched
            .sorted { $0.normalizedTermKey < $1.normalizedTermKey }
            .map { e in
                [
                    e.normalizedTermKey,
                    e.synthesisSpokenAlias ?? "",
                    e.synthesisIPA ?? "",
                    (e.mandarinPinyin ?? []).joined(separator: ","),
                    (e.mandarinBopomofo ?? []).joined(separator: ","),
                ].joined(separator: "|")
            }
            .joined(separator: "\n")
        return Self.sha256Hex(canonical)
    }

    /// Deterministic, strictly commutative LWW + tombstone merge matching `DanteScript.merge` semantics.
    static func merge(
        local: [PronunciationEntry],
        remote: [PronunciationEntry],
        now: Date = Date(),
        tombstoneRetentionDays: Int = 30
    ) -> [PronunciationEntry] {
        var byID: [UUID: PronunciationEntry] = [:]
        for raw in local {
            let e = raw.sanitized()
            if let existing = byID[e.id] {
                byID[e.id] = preferredEntry(existing, e)
            } else {
                byID[e.id] = e
            }
        }
        for raw in remote {
            let incoming = raw.sanitized()
            if let existing = byID[incoming.id] {
                byID[incoming.id] = preferredEntry(existing, incoming)
            } else {
                byID[incoming.id] = incoming
            }
        }
        let cutoff = now.addingTimeInterval(-Double(max(1, tombstoneRetentionDays)) * 86_400)
        let filtered = Array(byID.values.filter { entry in
            guard let deletedAt = entry.deletedAt else { return true }
            return deletedAt >= cutoff
        })
        return Self.canonicalBounded(filtered)
    }

    private static func preferredEntry(_ a: PronunciationEntry, _ b: PronunciationEntry) -> PronunciationEntry {
        if a.syncTimestamp != b.syncTimestamp {
            return a.syncTimestamp > b.syncTimestamp ? a : b
        }
        if a.isDeleted != b.isDeleted {
            return a.isDeleted ? a : b
        }
        return a.canonicalTieBreakerKey >= b.canonicalTieBreakerKey ? a : b
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x3040...0x30FF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x4E00...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFF66...0xFF9F).contains(v)
    }

    static func containsWholeTerm(_ term: String, in text: String) -> Bool {
        guard !term.isEmpty, term.utf8.count <= 256 else { return false }
        guard text.localizedCaseInsensitiveContains(term) else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: term)
        let leadingIsCJK = term.unicodeScalars.first.map(Self.isCJKScalar) ?? false
        let trailingIsCJK = term.unicodeScalars.last.map(Self.isCJKScalar) ?? false
        let leadingBoundary = leadingIsCJK ? "" : "(?<![\\p{L}\\p{N}_])"
        let trailingBoundary = trailingIsCJK ? "" : "(?![\\p{L}\\p{N}_])"
        let pattern = "\(leadingBoundary)\(escaped)\(trailingBoundary)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return false // Fail closed on malformed/uncompilable pattern
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func sha256Hex(_ text: String) -> String {
        let data = Data(text.utf8)
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
        #else
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
        #endif
    }
}

// MARK: - Lossy JSON Wrapper

private nonisolated struct LossyPronunciationDictionaryPayload: Decodable {
    let entries: [PronunciationEntry]

    private enum CodingKeys: String, CodingKey {
        case entries
    }

    private struct FailableEntry: Decodable {
        let value: PronunciationEntry?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            self.value = (try? container.decode(PronunciationEntry.self))?.sanitized()
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode([FailableEntry].self, forKey: .entries)
        self.entries = raw.compactMap(\.value)
    }
}

// MARK: - Local JSON Persistence (100% Developer ID Parity)

nonisolated struct PronunciationDictionaryPersistence: Sendable {
    let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = base
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("Pronunciations", isDirectory: true)
                .appendingPathComponent("dictionary.json")
        }
    }

    func load() -> PronunciationDictionary {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            return PronunciationDictionary()
        }
        if let attrs = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]) {
            if attrs.isSymbolicLink == true {
                quarantineCorruptFile()
                return PronunciationDictionary()
            }
            if let size = attrs.fileSize, size > PronunciationEntryLimits.maxPersistenceFileBytes {
                quarantineCorruptFile()
                return PronunciationDictionary()
            }
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            return PronunciationDictionary()
        }
        guard data.count <= PronunciationEntryLimits.maxPersistenceFileBytes else {
            quarantineCorruptFile()
            return PronunciationDictionary()
        }
        let decoder = ScriptLibraryJSONCodec.makeDecoder()
        if let decoded = try? decoder.decode(LossyPronunciationDictionaryPayload.self, from: data) {
            return PronunciationDictionary(entries: PronunciationDictionary.canonicalBounded(decoded.entries))
        }
        // Top-level JSON corrupted: preserve a backup instead of silently wiping on next save.
        quarantineCorruptFile()
        return PronunciationDictionary()
    }

    @discardableResult
    func save(_ dictionary: PronunciationDictionary) -> Bool {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            let bounded = PronunciationDictionary(
                entries: PronunciationDictionary.canonicalBounded(dictionary.entries.map { $0.sanitized() })
            )
            let encoder = ScriptLibraryJSONCodec.makeEncoder()
            let data = try encoder.encode(bounded)
            guard data.count <= PronunciationEntryLimits.maxPersistenceFileBytes else {
                return false
            }
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return true
        } catch {
            return false
        }
    }

    private func quarantineCorruptFile() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let backupURL = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("dictionary.corrupt-\(stamp).json")
        if fm.fileExists(atPath: backupURL.path) {
            try? fm.removeItem(at: backupURL)
        }
        try? fm.moveItem(at: fileURL, to: backupURL)
    }
}

// MARK: - Sibling Pronunciation Sync Transport (Zero Changes to ScriptSyncTransport)

@MainActor
protocol PronunciationSyncTransport: Sendable {
    func isAvailable() async -> Bool
    func fetchAllEntries() async throws -> [PronunciationEntry]
    func push(entries: [PronunciationEntry]) async throws
    func deleteExpiredRecords(ids: [UUID]) async throws
    func resetAccountState() async
}

extension PronunciationSyncTransport {
    func deleteExpiredRecords(ids: [UUID]) async throws {}
    func resetAccountState() async {}
}

@MainActor
final class InMemoryPronunciationSyncTransport: PronunciationSyncTransport {
    private var storage: [UUID: PronunciationEntry] = [:]
    private var available: Bool
    var onBeforeFetch: (() async -> Void)?
    var onBeforePush: (() async -> Void)?
    var shouldFailNextPush = false

    private(set) var pushCallCount = 0
    private(set) var lastPushedEntries: [PronunciationEntry] = []
    private(set) var expiredDeletedIDs: [UUID] = []
    private(set) var accountResetCount = 0

    init(initialEntries: [PronunciationEntry] = [], available: Bool = true) {
        self.available = available
        for entry in initialEntries {
            storage[entry.id] = entry.sanitized()
        }
    }

    func setAvailable(_ value: Bool) {
        available = value
    }

    func seedRemote(_ entries: [PronunciationEntry]) {
        for entry in entries {
            storage[entry.id] = entry.sanitized()
        }
    }

    func storedEntries() -> [PronunciationEntry] {
        Array(storage.values)
    }

    func isAvailable() async -> Bool {
        available
    }

    func fetchAllEntries() async throws -> [PronunciationEntry] {
        if let onBeforeFetch {
            await onBeforeFetch()
        }
        guard available else {
            throw NSError(domain: "DantePronunciationSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        return Array(storage.values)
    }

    func push(entries: [PronunciationEntry]) async throws {
        if let onBeforePush {
            await onBeforePush()
        }
        guard available else {
            throw NSError(domain: "DantePronunciationSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        if shouldFailNextPush {
            shouldFailNextPush = false
            throw NSError(domain: "DantePronunciationSync", code: 2, userInfo: [NSLocalizedDescriptionKey: "Simulated push failure"])
        }
        pushCallCount += 1
        lastPushedEntries = entries
        let merged = PronunciationDictionary.merge(local: Array(storage.values), remote: entries)
        storage.removeAll(keepingCapacity: true)
        for e in merged {
            storage[e.id] = e
        }
    }

    func deleteExpiredRecords(ids: [UUID]) async throws {
        guard available else { return }
        expiredDeletedIDs.append(contentsOf: ids)
        for id in ids {
            storage.removeValue(forKey: id)
        }
    }

    func resetAccountState() async {
        accountResetCount += 1
    }
}

#if canImport(CloudKit)
@MainActor
final class CloudKitPronunciationSyncTransport: PronunciationSyncTransport {
    nonisolated static let recordType = "DantePronunciationRecord"
    private static let maxPaginationPages = 50
    private static let maxBatchRecordCount = 100
    private static let maxBatchByteSize = 500_000

    private static var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "DantePronunciationsZone", ownerName: CKCurrentUserDefaultName)
    }

    private var cachedContainer: CKContainer?
    private var hasVerifiedZoneThisLaunch = false
    private var recordSystemFieldsByID: [UUID: Data] = [:]

    private func containerIfEntitled() -> CKContainer? {
        guard !CloudKitScriptSyncTransport.isPreviewOrTestEnvironment(),
              CloudKitScriptSyncTransport.hasCloudKitEntitlement() else {
            return nil
        }
        if let cachedContainer { return cachedContainer }
        let container = CKContainer(identifier: CloudKitScriptSyncTransport.containerIdentifier)
        cachedContainer = container
        return container
    }

    func isAvailable() async -> Bool {
        guard let container = containerIfEntitled() else { return false }
        do {
            let status = try await container.accountStatus()
            return status == .available
        } catch {
            return false
        }
    }

    func fetchAllEntries() async throws -> [PronunciationEntry] {
        guard let container = containerIfEntitled() else { return [] }
        let db = container.privateCloudDatabase
        try await ensureZoneExists(in: db)

        var entriesByID: [UUID: PronunciationEntry] = [:]
        var cursorToken: CKServerChangeToken? = nil
        var pagesFetched = 0

        do {
            while pagesFetched < Self.maxPaginationPages {
                pagesFetched += 1
                let page = try await db.recordZoneChanges(
                    inZoneWith: Self.zoneID,
                    since: cursorToken,
                    resultsLimit: nil
                )
                for (_, modificationResult) in page.modificationResultsByID {
                    if case .success(let modification) = modificationResult {
                        let record = modification.record
                        guard record.recordType == Self.recordType,
                              let entry = Self.entry(from: record) else { continue }
                        entriesByID[entry.id] = entry
                        recordSystemFieldsByID[entry.id] = Self.encodeSystemFields(of: record)
                    }
                }
                for deletion in page.deletions {
                    if deletion.recordType == Self.recordType,
                       let id = UUID(uuidString: deletion.recordID.recordName) {
                        entriesByID.removeValue(forKey: id)
                        recordSystemFieldsByID.removeValue(forKey: id)
                    }
                }
                let nextToken = page.changeToken
                let didAdvance = nextToken != cursorToken
                cursorToken = nextToken
                if !page.moreComing || !didAdvance {
                    break
                }
            }
            return Array(entriesByID.values)
        } catch {
            if Self.isZoneResetError(error) || (error as? CKError)?.code == .unknownItem {
                hasVerifiedZoneThisLaunch = false
                recordSystemFieldsByID.removeAll()
                try await ensureZoneExists(in: db)
                return []
            }
            throw error
        }
    }

    func push(entries: [PronunciationEntry]) async throws {
        guard let container = containerIfEntitled(), !entries.isEmpty else { return }
        let db = container.privateCloudDatabase
        try await ensureZoneExists(in: db)

        let batches = Self.chunkEntriesForCloudKit(entries)
        for batch in batches {
            try await pushBatch(batch, in: db, allowSplit: true, allowZoneRetry: true, allowConflictRetry: true)
        }
    }

    func deleteExpiredRecords(ids: [UUID]) async throws {
        guard let container = containerIfEntitled(), !ids.isEmpty else { return }
        let db = container.privateCloudDatabase
        let recordIDs = ids.map { CKRecord.ID(recordName: $0.uuidString, zoneID: Self.zoneID) }
        var offset = 0
        while offset < recordIDs.count {
            let end = min(offset + Self.maxBatchRecordCount, recordIDs.count)
            let slice = Array(recordIDs[offset..<end])
            _ = try? await db.modifyRecords(saving: [], deleting: slice, atomically: false)
            for id in ids[offset..<end] {
                recordSystemFieldsByID.removeValue(forKey: id)
            }
            offset = end
        }
    }

    func resetAccountState() async {
        hasVerifiedZoneThisLaunch = false
        cachedContainer = nil
        recordSystemFieldsByID.removeAll()
    }

    private func pushBatch(
        _ batch: [(entry: PronunciationEntry, payload: Data)],
        in db: CKDatabase,
        allowSplit: Bool,
        allowZoneRetry: Bool,
        allowConflictRetry: Bool
    ) async throws {
        guard !batch.isEmpty else { return }
        let itemsByRecordID = Dictionary(
            batch.map { (CKRecord.ID(recordName: $0.entry.id.uuidString, zoneID: Self.zoneID), $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let recordsToSave: [CKRecord] = batch.map { item in
            let recordID = CKRecord.ID(recordName: item.entry.id.uuidString, zoneID: Self.zoneID)
            let record = makeRecord(for: item.entry.id, recordID: recordID)
            record["payloadJSON"] = item.payload as CKRecordValue
            record["updatedAt"] = item.entry.syncTimestamp as CKRecordValue
            return record
        }
        do {
            let result = try await db.modifyRecords(
                saving: recordsToSave,
                deleting: [],
                savePolicy: .ifServerRecordUnchanged,
                atomically: false
            )
            var conflictRetries: [(entry: PronunciationEntry, payload: Data)] = []
            var sawZoneReset = false
            var sawLimitExceeded = false
            var firstFailure: Error? = nil

            for (recordID, outcome) in result.saveResults {
                switch outcome {
                case .success(let savedRecord):
                    if let id = UUID(uuidString: recordID.recordName) {
                        recordSystemFieldsByID[id] = Self.encodeSystemFields(of: savedRecord)
                    }
                case .failure(let itemError):
                    if Self.isZoneResetError(itemError) {
                        sawZoneReset = true
                        if !allowZoneRetry && firstFailure == nil {
                            firstFailure = itemError
                        }
                    } else if Self.isLimitExceededError(itemError) {
                        sawLimitExceeded = true
                        if (!allowSplit || batch.count <= 1) && firstFailure == nil {
                            firstFailure = itemError
                        }
                    } else if let ckError = itemError as? CKError,
                              ckError.code == .serverRecordChanged,
                              allowConflictRetry,
                              let serverRecord = ckError.serverRecord,
                              let localItem = itemsByRecordID[recordID] {
                        recordSystemFieldsByID[localItem.entry.id] = Self.encodeSystemFields(of: serverRecord)
                        if let serverEntry = Self.entry(from: serverRecord) {
                            let merged = PronunciationDictionary.merge(local: [localItem.entry], remote: [serverEntry])
                            if let winner = merged.first, !winner.isSyncEquivalent(to: serverEntry),
                               let encoded = try? ScriptLibraryJSONCodec.makeEncoder().encode(winner),
                               encoded.count <= PronunciationEntryLimits.maxEntryEncodedBytes {
                                conflictRetries.append((winner, encoded))
                            }
                        } else {
                            conflictRetries.append(localItem)
                        }
                    } else if firstFailure == nil {
                        firstFailure = itemError
                    }
                }
            }

            if sawLimitExceeded, allowSplit, batch.count > 1 {
                let mid = batch.count / 2
                try await pushBatch(Array(batch[..<mid]), in: db, allowSplit: true, allowZoneRetry: allowZoneRetry, allowConflictRetry: allowConflictRetry)
                try await pushBatch(Array(batch[mid...]), in: db, allowSplit: true, allowZoneRetry: allowZoneRetry, allowConflictRetry: allowConflictRetry)
                return
            }
            if sawZoneReset, allowZoneRetry {
                hasVerifiedZoneThisLaunch = false
                recordSystemFieldsByID.removeAll()
                try await ensureZoneExists(in: db)
                try await pushBatch(batch, in: db, allowSplit: false, allowZoneRetry: false, allowConflictRetry: allowConflictRetry)
                return
            }
            if !conflictRetries.isEmpty, allowConflictRetry {
                try await pushBatch(conflictRetries, in: db, allowSplit: allowSplit, allowZoneRetry: allowZoneRetry, allowConflictRetry: false)
            }
            if let firstFailure {
                throw firstFailure
            }
        } catch {
            if Self.isLimitExceededError(error), allowSplit, batch.count > 1 {
                let mid = batch.count / 2
                try await pushBatch(Array(batch[..<mid]), in: db, allowSplit: true, allowZoneRetry: allowZoneRetry, allowConflictRetry: allowConflictRetry)
                try await pushBatch(Array(batch[mid...]), in: db, allowSplit: true, allowZoneRetry: allowZoneRetry, allowConflictRetry: allowConflictRetry)
                return
            }
            if Self.isZoneResetError(error), allowZoneRetry {
                hasVerifiedZoneThisLaunch = false
                recordSystemFieldsByID.removeAll()
                try await ensureZoneExists(in: db)
                try await pushBatch(batch, in: db, allowSplit: false, allowZoneRetry: false, allowConflictRetry: allowConflictRetry)
                return
            }
            throw error
        }
    }

    private func makeRecord(for id: UUID, recordID: CKRecord.ID) -> CKRecord {
        if let systemFields = recordSystemFieldsByID[id],
           let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: systemFields) {
            unarchiver.requiresSecureCoding = true
            defer { unarchiver.finishDecoding() }
            if let restored = CKRecord(coder: unarchiver), restored.recordID == recordID {
                return restored
            }
        }
        return CKRecord(recordType: Self.recordType, recordID: recordID)
    }

    private static func encodeSystemFields(of record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    private static func isZoneResetError(_ error: Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        if ckError.code == .zoneNotFound || ckError.code == .userDeletedZone {
            return true
        }
        if ckError.code == .partialFailure,
           let partial = ckError.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
            return partial.values.contains { isZoneResetError($0) }
        }
        return false
    }

    private static func isLimitExceededError(_ error: Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        if ckError.code == .limitExceeded { return true }
        if ckError.code == .partialFailure,
           let partial = ckError.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
            return partial.values.contains { isLimitExceededError($0) }
        }
        return false
    }

    private static func chunkEntriesForCloudKit(
        _ entries: [PronunciationEntry]
    ) -> [[(entry: PronunciationEntry, payload: Data)]] {
        let encoder = ScriptLibraryJSONCodec.makeEncoder()
        var batches: [[(entry: PronunciationEntry, payload: Data)]] = []
        var current: [(entry: PronunciationEntry, payload: Data)] = []
        var currentBytes = 0

        for raw in entries {
            let entry = raw.sanitized()
            guard let payload = try? encoder.encode(entry),
                  payload.count <= PronunciationEntryLimits.maxEntryEncodedBytes else {
                continue
            }
            if !current.isEmpty
                && (current.count >= maxBatchRecordCount || currentBytes + payload.count > maxBatchByteSize) {
                batches.append(current)
                current = []
                currentBytes = 0
            }
            current.append((entry, payload))
            currentBytes += payload.count
        }
        if !current.isEmpty {
            batches.append(current)
        }
        return batches
    }

    private static func entry(from record: CKRecord) -> PronunciationEntry? {
        guard let payload = record["payloadJSON"] as? Data,
              payload.count <= PronunciationEntryLimits.maxRemotePayloadBytes else {
            return nil
        }
        let decoder = ScriptLibraryJSONCodec.makeDecoder()
        guard let decoded = try? decoder.decode(PronunciationEntry.self, from: payload) else {
            return nil
        }
        guard decoded.id.uuidString == record.recordID.recordName else {
            return nil
        }
        return decoded.sanitized()
    }

    private func ensureZoneExists(in db: CKDatabase) async throws {
        guard !hasVerifiedZoneThisLaunch else { return }
        let zone = CKRecordZone(zoneID: Self.zoneID)
        let result = try await db.modifyRecordZones(saving: [zone], deleting: [])
        if let saveOutcome = result.saveResults[Self.zoneID] {
            _ = try saveOutcome.get()
        }
        hasVerifiedZoneThisLaunch = true
    }
}
#endif

// MARK: - Single-Flight Pronunciation Sync Coordinator

@MainActor
final class PronunciationSyncCoordinator {
    private enum SyncPassStatus {
        case succeeded
        case unavailable
        case failed
    }

    private struct SyncPassOutcome {
        let dictionary: PronunciationDictionary
        let status: SyncPassStatus
        let hasUnpushedLocalEdits: Bool
    }

    private let transport: any PronunciationSyncTransport
    private var activeTask: Task<SyncPassOutcome, Never>?
    private var queuedSnapshotProvider: (@MainActor () -> PronunciationDictionary)?
    private var queuedEnabled: Bool = true
    private var queuedPullOnly: Bool = true

    init(transport: any PronunciationSyncTransport) {
        self.transport = transport
    }

    static func makeDefault() -> PronunciationSyncCoordinator {
        #if canImport(CloudKit)
        if !CloudKitScriptSyncTransport.isPreviewOrTestEnvironment()
            && CloudKitScriptSyncTransport.hasCloudKitEntitlement() {
            return PronunciationSyncCoordinator(transport: CloudKitPronunciationSyncTransport())
        }
        #endif
        return PronunciationSyncCoordinator(transport: InMemoryPronunciationSyncTransport(available: false))
    }

    /// Forwarding overload preserving backward compatibility for callers passing a static dictionary snapshot.
    func synchronize(local: PronunciationDictionary, enabled: Bool) async -> PronunciationDictionary {
        await synchronize(snapshotProvider: { local }, enabled: enabled)
    }

    /// Single-flight bidirectional sync reading live local dictionary via `snapshotProvider`.
    func synchronize(
        snapshotProvider: @escaping @MainActor () -> PronunciationDictionary,
        enabled: Bool
    ) async -> PronunciationDictionary {
        let outcome = await synchronizeWithOutcome(snapshotProvider: snapshotProvider, enabled: enabled)
        return outcome.dictionary
    }

    /// Single-flight bidirectional sync returning merged dictionary, network success flag, and
    /// whether local edits arrived mid-push requiring an immediate follow-up pass.
    func synchronizeWithOutcome(
        snapshotProvider: @escaping @MainActor () -> PronunciationDictionary,
        enabled: Bool
    ) async -> (dictionary: PronunciationDictionary, didSucceed: Bool, hasUnpushedLocalEdits: Bool) {
        let outcome = await enqueueAndAwait(snapshotProvider: snapshotProvider, enabled: enabled, pullOnly: false)
        return (outcome.dictionary, outcome.status == .succeeded, outcome.hasUnpushedLocalEdits)
    }

    /// Pull-only remote fetch invoked by APNs silent push notifications (zero pushes back -> no push echo loop).
    func pullRemoteChanges(
        snapshotProvider: @escaping @MainActor () -> PronunciationDictionary,
        enabled: Bool
    ) async -> (dictionary: PronunciationDictionary, result: BackgroundPullResult) {
        guard enabled else {
            return (snapshotProvider(), .noData)
        }
        let before = PronunciationDictionary(entries: PronunciationDictionary.canonicalBounded(snapshotProvider().entries))
        let outcome = await enqueueAndAwait(snapshotProvider: snapshotProvider, enabled: enabled, pullOnly: true)
        switch outcome.status {
        case .failed:
            return (outcome.dictionary, .failed)
        case .unavailable:
            return (outcome.dictionary, .noData)
        case .succeeded:
            return (outcome.dictionary, outcome.dictionary != before ? .newData : .noData)
        }
    }

    /// Drains any in-flight sync pass before wiping cached transport state on `CKAccountChanged`.
    func handleAccountChanged() async {
        if let inFlight = activeTask {
            queuedSnapshotProvider = nil
            queuedPullOnly = true
            _ = await inFlight.value
        } else {
            queuedSnapshotProvider = nil
            queuedPullOnly = true
        }
        await transport.resetAccountState()
    }

    private func enqueueAndAwait(
        snapshotProvider: @escaping @MainActor () -> PronunciationDictionary,
        enabled: Bool,
        pullOnly: Bool
    ) async -> SyncPassOutcome {
        if let existingTask = activeTask {
            queuedSnapshotProvider = snapshotProvider
            queuedEnabled = enabled
            queuedPullOnly = queuedPullOnly && pullOnly
            return await existingTask.value
        }

        let task = Task { @MainActor [weak self] () -> SyncPassOutcome in
            guard let self else {
                return SyncPassOutcome(dictionary: snapshotProvider(), status: .failed, hasUnpushedLocalEdits: false)
            }
            var currentProvider = snapshotProvider
            var currentEnabled = enabled
            var currentPullOnly = pullOnly
            var carryover: PronunciationDictionary? = nil
            var latestResult = SyncPassOutcome(dictionary: currentProvider(), status: .succeeded, hasUnpushedLocalEdits: false)

            while true {
                latestResult = await self.performSyncPass(
                    snapshotProvider: currentProvider,
                    carryover: carryover,
                    enabled: currentEnabled,
                    pullOnly: currentPullOnly
                )
                carryover = latestResult.dictionary
                guard let nextProvider = self.queuedSnapshotProvider else { break }
                currentProvider = nextProvider
                currentEnabled = self.queuedEnabled
                currentPullOnly = self.queuedPullOnly
                self.queuedSnapshotProvider = nil
                self.queuedPullOnly = true
            }
            self.activeTask = nil
            return latestResult
        }
        activeTask = task
        return await task.value
    }

    private func performSyncPass(
        snapshotProvider: @escaping @MainActor () -> PronunciationDictionary,
        carryover: PronunciationDictionary?,
        enabled: Bool,
        pullOnly: Bool
    ) async -> SyncPassOutcome {
        let baseEntries: [PronunciationEntry]
        if let carryover {
            baseEntries = PronunciationDictionary.merge(
                local: snapshotProvider().entries,
                remote: carryover.entries
            )
        } else {
            baseEntries = PronunciationDictionary.canonicalBounded(snapshotProvider().entries)
        }
        let baseDictionary = PronunciationDictionary(entries: baseEntries)

        guard enabled, await transport.isAvailable() else {
            return SyncPassOutcome(dictionary: baseDictionary, status: .unavailable, hasUnpushedLocalEdits: false)
        }

        var fetchedMerged: [PronunciationEntry]? = nil
        do {
            let remote = try await transport.fetchAllEntries()

            // Re-read live local snapshot AFTER network await so edits typed during fetch are never lost.
            let liveLocal = snapshotProvider().entries
            let effectiveLocal = carryover.map {
                PronunciationDictionary.merge(local: liveLocal, remote: $0.entries)
            } ?? liveLocal
            let merged = PronunciationDictionary.merge(local: effectiveLocal, remote: remote)
            fetchedMerged = merged

            if !pullOnly {
                let remoteByID = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                let dirtyEntries = merged.filter { entry in
                    guard let remoteEntry = remoteByID[entry.id] else { return true }
                    return !entry.isSyncEquivalent(to: remoteEntry)
                }
                if !dirtyEntries.isEmpty {
                    try await transport.push(entries: dirtyEntries)
                }

                // Prune expired (>30d) tombstones from CloudKit ONLY when that UUID did NOT survive
                // merge (preventing hard-deletion of a freshly revived live entry reusing that UUID).
                let cutoff = Date().addingTimeInterval(-30.0 * 86_400)
                let survivingIDs = Set(merged.map(\.id))
                let expiredRemoteIDs = remote
                    .filter { entry in
                        guard !survivingIDs.contains(entry.id),
                              let deletedAt = entry.deletedAt else { return false }
                        return deletedAt < cutoff
                    }
                    .map(\.id)
                if !expiredRemoteIDs.isEmpty {
                    try? await transport.deleteExpiredRecords(ids: expiredRemoteIDs)
                }
            }

            // Re-merge against live snapshot after push await so concurrent edits during push are preserved,
            // and detect whether any local edit won over `merged` (requiring an immediate follow-up push).
            let finalMerged = PronunciationDictionary.merge(local: snapshotProvider().entries, remote: merged)
            let pushedByID = Dictionary(merged.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            let hasUnpushedLocalEdits = !pullOnly && finalMerged.contains { item in
                guard let pushed = pushedByID[item.id] else { return true }
                return !pushed.isSyncEquivalent(to: item)
            }
            return SyncPassOutcome(
                dictionary: PronunciationDictionary(entries: finalMerged),
                status: .succeeded,
                hasUnpushedLocalEdits: hasUnpushedLocalEdits
            )
        } catch {
            if let fetchedMerged {
                let preserved = PronunciationDictionary.merge(local: snapshotProvider().entries, remote: fetchedMerged)
                return SyncPassOutcome(
                    dictionary: PronunciationDictionary(entries: preserved),
                    status: .failed,
                    hasUnpushedLocalEdits: false
                )
            }
            return SyncPassOutcome(dictionary: baseDictionary, status: .failed, hasUnpushedLocalEdits: false)
        }
    }
}

// MARK: - Shared Observable Pronunciation Dictionary Store (macOS & iOS Single Source of Truth)

@Observable
@MainActor
final class PronunciationDictionaryStore {
    private(set) var dictionary: PronunciationDictionary
    @ObservationIgnored private let filePersistence: PronunciationDictionaryPersistence?
    @ObservationIgnored private let defaultsFallback: UserDefaults?
    @ObservationIgnored private let defaultsFallbackKey: String
    @ObservationIgnored private let syncCoordinator: PronunciationSyncCoordinator

    init(
        persistence: PronunciationDictionaryPersistence? = nil,
        defaultsFallback: UserDefaults? = nil,
        defaultsFallbackKey: String = "dante.pronunciationDictionary.v1",
        syncCoordinator: PronunciationSyncCoordinator? = nil
    ) {
        self.filePersistence = persistence
        self.defaultsFallback = defaultsFallback
        self.defaultsFallbackKey = defaultsFallbackKey
        self.syncCoordinator = syncCoordinator ?? PronunciationSyncCoordinator.makeDefault()

        if let persistence {
            self.dictionary = persistence.load()
        } else if let defaultsFallback,
                  let data = defaultsFallback.data(forKey: defaultsFallbackKey),
                  let payload = try? ScriptLibraryJSONCodec.makeDecoder().decode(LossyPronunciationDictionaryPayload.self, from: data) {
            self.dictionary = PronunciationDictionary(entries: PronunciationDictionary.canonicalBounded(payload.entries))
        } else {
            self.dictionary = PronunciationDictionary()
        }
    }

    func save(_ updated: PronunciationDictionary) {
        let sanitized = PronunciationDictionary(
            entries: PronunciationDictionary.canonicalBounded(updated.entries.map { $0.sanitized() })
        )
        dictionary = sanitized
        persistSynchronously(sanitized)
    }

    func upsert(
        _ entry: PronunciationEntry,
        replacingID: UUID? = nil,
        mergeAliasesOnly: Bool = false
    ) {
        var updated = dictionary
        updated.upsert(entry, replacingID: replacingID, mergeAliasesOnly: mergeAliasesOnly)
        save(updated)
    }

    func deleteEntry(id: UUID) {
        var updated = dictionary
        updated.deleteEntry(id: id)
        save(updated)
    }

    /// Synchronizes with iCloud and re-merges against live local state post-`await`.
    /// Returns `true` ONLY when sync succeeded AND a live local edit arrived during fetch/push
    /// (signaling the caller to schedule one follow-up pass, never spinning offline).
    func syncWithCloud(enabled: Bool) async -> Bool {
        let outcome = await syncCoordinator.synchronizeWithOutcome(
            snapshotProvider: { [weak self] in self?.dictionary ?? PronunciationDictionary() },
            enabled: enabled
        )
        let localWon = applyMerged(outcome.dictionary)
        return outcome.didSucceed && (outcome.hasUnpushedLocalEdits || localWon)
    }

    func pullRemoteChanges(enabled: Bool) async -> BackgroundPullResult {
        let outcome = await syncCoordinator.pullRemoteChanges(
            snapshotProvider: { [weak self] in self?.dictionary ?? PronunciationDictionary() },
            enabled: enabled
        )
        _ = applyMerged(outcome.dictionary)
        return outcome.result
    }

    func handleCloudAccountChanged() async {
        await syncCoordinator.handleAccountChanged()
    }

    @discardableResult
    private func applyMerged(_ incoming: PronunciationDictionary) -> Bool {
        let remerged = PronunciationDictionary.merge(local: dictionary.entries, remote: incoming.entries)
        let incomingByID = Dictionary(incoming.entries.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let localWon = remerged.contains { item in
            guard let inc = incomingByID[item.id] else { return true }
            return !inc.isSyncEquivalent(to: item)
        }
        let next = PronunciationDictionary(entries: remerged)
        if next != dictionary {
            dictionary = next
            persistSynchronously(next)
        }
        return localWon
    }

    private func persistSynchronously(_ value: PronunciationDictionary) {
        if let filePersistence {
            filePersistence.save(value)
        } else if let defaultsFallback,
                  let data = try? ScriptLibraryJSONCodec.makeEncoder().encode(value) {
            defaultsFallback.set(data, forKey: defaultsFallbackKey)
        }
    }
}
