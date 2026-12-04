//
//  TakeHistoryPersistence.swift
//  Dante for Creators
//
//  Versioned, crash-safe take history index persistence composing
//  TakeSidecarPersistence under Application Support (macOS & iOS shared core).
//

import Foundation

struct PersistedTakeEntry: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let scriptID: UUID?
    let scriptTitle: String
    let createdAt: Date
    let summary: TakeSummary
    let wordTimingCount: Int
    let markerCount: Int
    let obsAnchored: Bool
    var obsOutputFilename: String?

    /// Canonical sidecar key derived strictly from `id` (never trusted from mutable JSON).
    nonisolated static func canonicalSidecarKey(
        for id: UUID,
        prefix: String = TakeHistoryPersistence.macTakeKeyPrefix
    ) -> String {
        let resolvedPrefix = prefix.isEmpty ? TakeHistoryPersistence.macTakeKeyPrefix : prefix
        return "\(resolvedPrefix)\(id.uuidString)"
    }

    nonisolated var sidecarKey: String {
        Self.canonicalSidecarKey(for: id)
    }

    var hasCaptions: Bool {
        wordTimingCount > 0
    }

    var hasMarkers: Bool {
        markerCount > 0
    }

    init(
        id: UUID,
        scriptID: UUID?,
        scriptTitle: String,
        createdAt: Date,
        summary: TakeSummary,
        wordTimingCount: Int,
        markerCount: Int,
        obsAnchored: Bool = false,
        obsOutputFilename: String? = nil
    ) {
        self.id = id
        self.scriptID = scriptID
        self.scriptTitle = scriptTitle
        self.createdAt = createdAt
        self.summary = summary
        self.wordTimingCount = max(0, wordTimingCount)
        self.markerCount = max(0, markerCount)
        self.obsAnchored = obsAnchored
        self.obsOutputFilename = obsOutputFilename
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let scriptID = try container.decodeIfPresent(UUID.self, forKey: .scriptID)
        let scriptTitle = try container.decodeIfPresent(String.self, forKey: .scriptTitle) ?? "Untitled Take"
        let createdAt = try container.decode(Date.self, forKey: .createdAt)
        let summary = try container.decode(TakeSummary.self, forKey: .summary)
        let wordTimingCount = try container.decodeIfPresent(Int.self, forKey: .wordTimingCount) ?? 0
        let markerCount = try container.decodeIfPresent(Int.self, forKey: .markerCount) ?? 0
        let obsAnchored = try container.decodeIfPresent(Bool.self, forKey: .obsAnchored) ?? false
        let rawFilename = try container.decodeIfPresent(String.self, forKey: .obsOutputFilename)
        let obsOutputFilename = OBSWebSocketProtocol.sanitizeOutputFilename(rawFilename)
        self.init(
            id: id,
            scriptID: scriptID,
            scriptTitle: scriptTitle,
            createdAt: createdAt,
            summary: summary,
            wordTimingCount: wordTimingCount,
            markerCount: markerCount,
            obsAnchored: obsAnchored,
            obsOutputFilename: obsOutputFilename
        )
    }
}

struct TakeHistoryIndexEnvelope: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    var entries: [PersistedTakeEntry]

    init(version: Int = Self.currentVersion, entries: [PersistedTakeEntry]) {
        self.version = version
        self.entries = entries
    }

    private struct FailableEntry: Decodable {
        let value: PersistedTakeEntry?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            self.value = try? container.decode(PersistedTakeEntry.self)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decode(Int.self, forKey: .version)
        // Lossy per-element decoding ensures a single corrupted entry never wipes valid takes.
        // FailableEntry never throws, so decode(FailableEntry.self) always advances the cursor by 1 element.
        var entriesContainer = try container.nestedUnkeyedContainer(forKey: .entries)
        var decoded: [PersistedTakeEntry] = []
        while !entriesContainer.isAtEnd {
            guard let wrapped = try? entriesContainer.decode(FailableEntry.self) else {
                break
            }
            if let item = wrapped.value {
                decoded.append(item)
            }
        }
        self.entries = decoded
    }
}

enum TakeHistoryLoadResult: Equatable, Sendable {
    case loaded([PersistedTakeEntry])
    case missing
    case unsupportedVersion(Int)
    case corrupted
}

struct TakeHistoryPersistence: Sendable {
    static let maxRetainedTakes = 500
    static let maxIndexBytes = 16 * 1024 * 1024
    nonisolated static let macTakeKeyPrefix = "mac-take-"
    nonisolated static let iosReadTakeKeyPrefix = "ios-read-take-"

    private struct VersionHeader: Decodable {
        let version: Int
    }

    let sidecarPersistence: TakeSidecarPersistence
    let indexFileURL: URL
    let keyPrefix: String

    init(
        baseDirectoryURL: URL? = nil,
        keyPrefix: String = TakeHistoryPersistence.macTakeKeyPrefix
    ) {
        let base: URL
        if let baseDirectoryURL {
            base = baseDirectoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            base = appSupport.appendingPathComponent("Dante for Creators", isDirectory: true)
        }
        self.keyPrefix = keyPrefix.isEmpty ? Self.macTakeKeyPrefix : keyPrefix
        self.sidecarPersistence = TakeSidecarPersistence(
            directoryURL: base.appendingPathComponent("TakeSidecars", isDirectory: true)
        )
        self.indexFileURL = base
            .appendingPathComponent("TakeHistory", isDirectory: true)
            .appendingPathComponent("index.json")
    }

    /// Deterministic newest-first sort with `id.uuidString` tie-breaker for sub-millisecond / equal timestamps.
    static func sorted(_ entries: [PersistedTakeEntry]) -> [PersistedTakeEntry] {
        entries.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id.uuidString > rhs.id.uuidString
        }
    }

    func loadIndexResult() -> TakeHistoryLoadResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: indexFileURL.path) else {
            return .missing
        }
        // Check file size before loading into memory.
        if let fileSize = (try? indexFileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           fileSize > Self.maxIndexBytes {
            backupCorruptIndex()
            return .corrupted
        }
        guard let data = try? Data(contentsOf: indexFileURL),
              data.count <= Self.maxIndexBytes else {
            backupCorruptIndex()
            return .corrupted
        }
        let decoder = Self.makeDecoder()
        // Inspect version before decoding entries so future schema changes are never misclassified as corrupt.
        guard let header = try? decoder.decode(VersionHeader.self, from: data) else {
            backupCorruptIndex()
            return .corrupted
        }
        if header.version > TakeHistoryIndexEnvelope.currentVersion {
            return .unsupportedVersion(header.version)
        }
        if header.version < 1 {
            backupCorruptIndex()
            return .corrupted
        }
        guard let envelope = try? decoder.decode(TakeHistoryIndexEnvelope.self, from: data) else {
            backupCorruptIndex()
            return .corrupted
        }
        return .loaded(Self.sorted(envelope.entries))
    }

    func loadIndex() -> [PersistedTakeEntry] {
        switch loadIndexResult() {
        case .loaded(let entries):
            return entries
        case .missing, .unsupportedVersion, .corrupted:
            return []
        }
    }

    @discardableResult
    func saveIndex(_ entries: [PersistedTakeEntry]) -> Bool {
        let directory = indexFileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let envelope = TakeHistoryIndexEnvelope(
                version: TakeHistoryIndexEnvelope.currentVersion,
                entries: Self.sorted(entries)
            )
            let data = try Self.makeEncoder().encode(envelope)
            try data.write(to: indexFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexFileURL.path)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func saveSidecar(_ record: TakeTranscriptRecord, for id: UUID) -> Bool {
        sidecarPersistence.save(record, for: PersistedTakeEntry.canonicalSidecarKey(for: id, prefix: keyPrefix))
    }

    func loadRecord(for id: UUID) -> TakeTranscriptRecord? {
        sidecarPersistence.load(for: PersistedTakeEntry.canonicalSidecarKey(for: id, prefix: keyPrefix))
    }

    func hasSidecar(for id: UUID) -> Bool {
        sidecarPersistence.exists(for: PersistedTakeEntry.canonicalSidecarKey(for: id, prefix: keyPrefix))
    }

    func deleteSidecar(for id: UUID) {
        sidecarPersistence.delete(for: PersistedTakeEntry.canonicalSidecarKey(for: id, prefix: keyPrefix))
    }

    /// Pure upsert transformation preserving `createdAt` and non-nil `obsOutputFilename`
    /// when re-finalizing an existing take ID, and enforcing `maxRetainedTakes`.
    static func mergeUpsert(
        record: TakeTranscriptRecord,
        summary: TakeSummary,
        scriptID: UUID?,
        obsAnchored: Bool,
        obsOutputFilename: String?,
        into existingEntries: [PersistedTakeEntry],
        maxRetainedTakes: Int = TakeHistoryPersistence.maxRetainedTakes
    ) -> (entries: [PersistedTakeEntry], entry: PersistedTakeEntry, effectiveRecord: TakeTranscriptRecord, prunedIDs: [UUID]) {
        var next = existingEntries
        let existing = next.first(where: { $0.id == record.id })
        let preservedCreatedAt = existing?.createdAt ?? record.createdAt
        let sanitizedIncoming = OBSWebSocketProtocol.sanitizeOutputFilename(obsOutputFilename)
        let sanitizedFallback = OBSWebSocketProtocol.sanitizeOutputFilename(
            existing?.obsOutputFilename ?? record.obsOutputFilename
        )
        let resolvedFilename: String? = sanitizedIncoming ?? sanitizedFallback
        let resolvedOBSAnchored = obsAnchored || (existing?.obsAnchored ?? false)

        let effectiveRecord = TakeTranscriptRecord(
            id: record.id,
            scriptTitle: record.scriptTitle,
            createdAt: preservedCreatedAt,
            durationSeconds: record.durationSeconds,
            targetWPM: record.targetWPM,
            wordTimings: record.wordTimings,
            markers: record.markers,
            scriptID: scriptID,
            obsAnchored: resolvedOBSAnchored ? true : nil,
            obsOutputFilename: resolvedFilename,
            localeIdentifier: record.localeIdentifier
        )

        let entry = PersistedTakeEntry(
            id: effectiveRecord.id,
            scriptID: scriptID,
            scriptTitle: effectiveRecord.scriptTitle,
            createdAt: preservedCreatedAt,
            summary: summary,
            wordTimingCount: effectiveRecord.wordTimings.count,
            markerCount: effectiveRecord.markers.count,
            obsAnchored: resolvedOBSAnchored,
            obsOutputFilename: resolvedFilename
        )

        next.removeAll { $0.id == entry.id }
        next.append(entry)
        next = sorted(next)

        let limit = max(1, maxRetainedTakes)
        var prunedIDs: [UUID] = []
        if next.count > limit {
            prunedIDs = next[limit...].map(\.id)
            next = Array(next.prefix(limit))
        }
        return (next, entry, effectiveRecord, prunedIDs)
    }

    /// Removes orphaned `<keyPrefix>*.json` sidecars older than `olderThan` seconds that are not
    /// referenced by `knownIDs`. Strictly ignores unprefixed / foreign sidecars (including iOS
    /// `PHAsset` sidecars) and fails closed if `keyPrefix` is empty or mtime is unreadable.
    nonisolated static func pruneOrphanSidecars(
        in directoryURL: URL,
        knownIDs: Set<UUID>,
        keyPrefix: String = TakeHistoryPersistence.macTakeKeyPrefix,
        olderThan graceSeconds: TimeInterval = 300
    ) {
        guard !keyPrefix.isEmpty else { return }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let knownFilenames = Set(knownIDs.map {
            "\(PersistedTakeEntry.canonicalSidecarKey(for: $0, prefix: keyPrefix)).json"
        })
        let cutoff = Date().addingTimeInterval(-max(0, graceSeconds))

        for url in urls {
            let name = url.lastPathComponent
            guard name.hasPrefix(keyPrefix),
                  name.hasSuffix(".json"),
                  !knownFilenames.contains(name) else { continue }
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate else {
                continue
            }
            if modified > cutoff {
                continue
            }
            try? fm.removeItem(at: url)
        }
    }

    private func backupCorruptIndex() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: indexFileURL.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let backupURL = indexFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("index.corrupt-\(stamp).json")
        if !fm.fileExists(atPath: backupURL.path) {
            try? fm.copyItem(at: indexFileURL, to: backupURL)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                return date
            }
            if let date = try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: false)) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date string: \(string)"
            )
        }
        return decoder
    }
}
