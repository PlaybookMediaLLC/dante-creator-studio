//
//  PronunciationDictionary.swift
//  Dante for Creators
//
//  Unified custom pronunciation dictionary serving Smart Follow ASR aliases (`#39`)
//  and on-device TTS spoken aliases / IPA overrides (`#97`).
//  Supports personal + per-project (script-scoped) precedence, per-segment selective
//  cache hashing, local JSON persistence (100% Developer ID parity), and sibling
//  `PronunciationSyncTransport` (`DantePronunciationRecord`) without touching `ScriptSyncTransport`.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(CloudKit)
import CloudKit
#endif

nonisolated enum PronunciationScope: Equatable, Hashable, Codable, Sendable {
    case personal
    case project(UUID)

    var sortPriority: Int {
        switch self {
        case .project: return 0
        case .personal: return 1
        }
    }
}

nonisolated struct PronunciationEntry: Identifiable, Equatable, Hashable, Codable, Sendable {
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
        self.term = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHint = displayPhoneticHint?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayPhoneticHint = (trimmedHint?.isEmpty == false) ? trimmedHint : nil
        self.asrRecognitionAliases = asrRecognitionAliases
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let trimmedSpoken = synthesisSpokenAlias?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.synthesisSpokenAlias = (trimmedSpoken?.isEmpty == false) ? trimmedSpoken : nil
        let trimmedIPA = synthesisIPA?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.synthesisIPA = (trimmedIPA?.isEmpty == false) ? trimmedIPA : nil
        self.mandarinPinyin = mandarinPinyin
        self.mandarinBopomofo = mandarinBopomofo
        self.localeIdentifier = localeIdentifier
        self.scope = scope
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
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
    /// clobbering existing TTS spoken alias / IPA settings.
    mutating func upsert(_ entry: PronunciationEntry, mergeAliasesOnly: Bool = false) {
        let key = entry.normalizedTermKey
        guard !key.isEmpty else { return }
        if let idx = entries.firstIndex(where: {
            $0.normalizedTermKey == key
                && $0.scope == entry.scope
                && $0.baseLanguageCode == entry.baseLanguageCode
        }) {
            var existing = entries[idx]
            if mergeAliasesOnly {
                var mergedAliases = existing.asrRecognitionAliases
                for alias in entry.asrRecognitionAliases where !mergedAliases.contains(where: { $0.caseInsensitiveCompare(alias) == .orderedSame }) {
                    mergedAliases.append(alias)
                }
                existing.asrRecognitionAliases = mergedAliases
                existing.deletedAt = nil
                existing.updatedAt = Date()
            } else {
                existing.term = entry.term
                existing.displayPhoneticHint = entry.displayPhoneticHint
                existing.asrRecognitionAliases = entry.asrRecognitionAliases
                existing.synthesisSpokenAlias = entry.synthesisSpokenAlias
                existing.synthesisIPA = entry.synthesisIPA
                existing.mandarinPinyin = entry.mandarinPinyin
                existing.mandarinBopomofo = entry.mandarinBopomofo
                existing.localeIdentifier = entry.localeIdentifier
                existing.deletedAt = nil
                existing.updatedAt = Date()
            }
            entries[idx] = existing
        } else {
            entries.append(entry)
        }
    }

    /// Resolves effective entries for a given `(scriptID, localeIdentifier)` where project-scoped
    /// entries strictly override personal entries for the same normalized term.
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
                } else if entry.scope.sortPriority == existing.scope.sortPriority,
                          entry.updatedAt >= existing.updatedAt {
                    winnersByTerm[key] = entry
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

    /// Computes a deterministic SHA-256 hash covering ONLY the pronunciation entries matched in `segmentText`.
    /// Editing an unrelated pronunciation term leaves this hash unchanged so unchanged segments keep cache hits.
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

    /// Deterministic LWW + tombstone merge matching `DanteScript.merge` semantics.
    static func merge(
        local: [PronunciationEntry],
        remote: [PronunciationEntry],
        now: Date = Date(),
        tombstoneRetentionDays: Int = 30
    ) -> [PronunciationEntry] {
        var byID: [UUID: PronunciationEntry] = [:]
        for e in local { byID[e.id] = e }
        for incoming in remote {
            if let existing = byID[incoming.id] {
                if incoming.syncTimestamp > existing.syncTimestamp {
                    byID[incoming.id] = incoming
                } else if incoming.syncTimestamp == existing.syncTimestamp,
                          incoming.isDeleted && !existing.isDeleted {
                    byID[incoming.id] = incoming
                }
            } else {
                byID[incoming.id] = incoming
            }
        }
        let cutoff = now.addingTimeInterval(-Double(max(1, tombstoneRetentionDays)) * 86_400)
        return byID.values
            .filter { entry in
                guard let deletedAt = entry.deletedAt else { return true }
                return deletedAt >= cutoff
            }
            .sorted { $0.normalizedTermKey < $1.normalizedTermKey }
    }

    static func containsWholeTerm(_ term: String, in text: String) -> Bool {
        guard !term.isEmpty else { return false }
        guard text.localizedCaseInsensitiveContains(term) else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: term)
        let pattern = "(?<![\\p{L}\\p{N}_])\(escaped)(?![\\p{L}\\p{N}_])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return true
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
        guard let data = try? Data(contentsOf: fileURL) else {
            return PronunciationDictionary()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(PronunciationDictionary.self, from: data)) ?? PronunciationDictionary()
    }

    @discardableResult
    func save(_ dictionary: PronunciationDictionary) -> Bool {
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(dictionary)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Sibling Pronunciation Sync Transport (Zero Changes to ScriptSyncTransport)

@MainActor
protocol PronunciationSyncTransport: Sendable {
    func isAvailable() async -> Bool
    func fetchAllEntries() async throws -> [PronunciationEntry]
    func push(entries: [PronunciationEntry]) async throws
}

@MainActor
final class InMemoryPronunciationSyncTransport: PronunciationSyncTransport {
    private var storage: [UUID: PronunciationEntry] = [:]
    private var available: Bool

    init(initialEntries: [PronunciationEntry] = [], available: Bool = true) {
        self.available = available
        for entry in initialEntries {
            storage[entry.id] = entry
        }
    }

    func setAvailable(_ value: Bool) {
        available = value
    }

    func isAvailable() async -> Bool {
        available
    }

    func fetchAllEntries() async throws -> [PronunciationEntry] {
        guard available else {
            throw NSError(domain: "DantePronunciationSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        return Array(storage.values)
    }

    func push(entries: [PronunciationEntry]) async throws {
        guard available else {
            throw NSError(domain: "DantePronunciationSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        let merged = PronunciationDictionary.merge(local: Array(storage.values), remote: entries)
        storage.removeAll(keepingCapacity: true)
        for e in merged {
            storage[e.id] = e
        }
    }
}

#if canImport(CloudKit)
@MainActor
final class CloudKitPronunciationSyncTransport: PronunciationSyncTransport {
    nonisolated static let recordType = "DantePronunciationRecord"
    private static var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "DantePronunciationsZone", ownerName: CKCurrentUserDefaultName)
    }

    private var cachedContainer: CKContainer?

    func isAvailable() async -> Bool {
        guard CloudKitScriptSyncTransport.hasCloudKitEntitlement() else { return false }
        let container = resolvedContainer()
        do {
            let status = try await container.accountStatus()
            return status == .available
        } catch {
            return false
        }
    }

    func fetchAllEntries() async throws -> [PronunciationEntry] {
        guard CloudKitScriptSyncTransport.hasCloudKitEntitlement() else { return [] }
        let db = resolvedContainer().privateCloudDatabase
        try await ensureZoneExists(in: db)

        let query = CKQuery(recordType: Self.recordType, predicate: NSPredicate(value: true))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var decoded: [PronunciationEntry] = []

        var (matchResults, cursor) = try await db.records(matching: query, inZoneWith: Self.zoneID)
        while true {
            for (_, result) in matchResults {
                if case .success(let record) = result,
                   let payload = record["payloadJSON"] as? Data,
                   let entry = try? decoder.decode(PronunciationEntry.self, from: payload) {
                    decoded.append(entry)
                }
            }
            guard let nextCursor = cursor else { break }
            (matchResults, cursor) = try await db.records(continuingMatchFrom: nextCursor)
        }
        return decoded
    }

    func push(entries: [PronunciationEntry]) async throws {
        guard CloudKitScriptSyncTransport.hasCloudKitEntitlement(), !entries.isEmpty else { return }
        let db = resolvedContainer().privateCloudDatabase
        try await ensureZoneExists(in: db)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var recordsToSave: [CKRecord] = []

        // Persist tombstones (`entry.deletedAt != nil`) as records so deletes propagate across devices
        // without resurrecting on merge, using `.allKeys` savePolicy matching `CloudKitScriptSyncTransport`.
        for entry in entries {
            let recordID = CKRecord.ID(recordName: entry.id.uuidString, zoneID: Self.zoneID)
            let record = CKRecord(recordType: Self.recordType, recordID: recordID)
            record["payloadJSON"] = try encoder.encode(entry) as CKRecordValue
            record["updatedAt"] = entry.syncTimestamp as CKRecordValue
            recordsToSave.append(record)
        }
        _ = try await db.modifyRecords(saving: recordsToSave, deleting: [], savePolicy: .allKeys)
    }

    private func ensureZoneExists(in db: CKDatabase) async throws {
        let zone = CKRecordZone(zoneID: Self.zoneID)
        _ = try await db.modifyRecordZones(saving: [zone], deleting: [])
    }

    private func resolvedContainer() -> CKContainer {
        if let cachedContainer { return cachedContainer }
        let container = CKContainer(identifier: CloudKitScriptSyncTransport.containerIdentifier)
        cachedContainer = container
        return container
    }
}
#endif

@MainActor
final class PronunciationSyncCoordinator {
    private let transport: any PronunciationSyncTransport

    init(transport: any PronunciationSyncTransport) {
        self.transport = transport
    }

    func synchronize(local: PronunciationDictionary, enabled: Bool) async -> PronunciationDictionary {
        guard enabled, await transport.isAvailable() else {
            return local
        }
        do {
            let remote = try await transport.fetchAllEntries()
            let merged = PronunciationDictionary.merge(local: local.entries, remote: remote)
            try await transport.push(entries: merged)
            return PronunciationDictionary(entries: merged)
        } catch {
            return local
        }
    }
}
