//
//  TakeHistoryStore.swift
//  Dante for Creators
//
//  Persistent, observable macOS take history store backed by TakeHistoryPersistence
//  (versioned index.json + TakeSidecarPersistence JSON payloads under Application Support).
//

import Foundation
import Observation

@Observable
@MainActor
final class TakeHistoryStore {
    static let shared: TakeHistoryStore = {
        // Keep hosted XCTest runs completely isolated from the user's real Application Support data.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            let tempBase = FileManager.default.temporaryDirectory
                .appendingPathComponent("DanteTestTakeHistory-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            return TakeHistoryStore(
                persistence: TakeHistoryPersistence(baseDirectoryURL: tempBase),
                pruneOrphansOnLaunch: false
            )
        }
        return TakeHistoryStore()
    }()

    @ObservationIgnored private let persistence: TakeHistoryPersistence
    @ObservationIgnored private var takesByScriptID: [UUID: [PersistedTakeEntry]] = [:]
    @ObservationIgnored private var takeCountsByScriptID: [UUID: Int] = [:]
    @ObservationIgnored private var takeNumbersByID: [UUID: Int] = [:]
    @ObservationIgnored private let backgroundIOQueue = DispatchQueue(
        label: "com.dante.takeHistory.io",
        qos: .utility
    )

    @ObservationIgnored var onDeletedTakeIDs: ((Set<UUID>) -> Void)?

    private(set) var entries: [PersistedTakeEntry] = []
    private(set) var loadResult: TakeHistoryLoadResult = .missing
    private(set) var latestExportableEntry: PersistedTakeEntry? = nil
    private(set) var missingSidecarIDs: Set<UUID> = []

    init(
        persistence: TakeHistoryPersistence? = nil,
        pruneOrphansOnLaunch: Bool = true
    ) {
        let resolvedPersistence = persistence ?? TakeHistoryPersistence()
        self.persistence = resolvedPersistence
        reloadFromDisk()

        if pruneOrphansOnLaunch {
            switch loadResult {
            case .loaded, .missing:
                let dir = resolvedPersistence.sidecarPersistence.directoryURL
                let known = Set(entries.map(\.id))
                backgroundIOQueue.async {
                    TakeHistoryPersistence.pruneOrphanSidecars(in: dir, knownIDs: known)
                }
            case .unsupportedVersion, .corrupted:
                break
            }
        }
    }

    var isReadOnlyFutureVersion: Bool {
        if case .unsupportedVersion = loadResult { return true }
        return false
    }

    func takes(forScriptID scriptID: UUID?) -> [PersistedTakeEntry] {
        // Touch `entries` so SwiftUI @Observable tracks mutations even when reading cached dictionaries.
        let snapshot = entries
        guard let scriptID else { return snapshot }
        return takesByScriptID[scriptID] ?? []
    }

    func takeCount(forScriptID scriptID: UUID) -> Int {
        _ = entries
        return takeCountsByScriptID[scriptID] ?? 0
    }

    /// 1-based chronological take number within the take's `scriptID` group (oldest = Take #1).
    func takeNumber(for id: UUID) -> Int? {
        _ = entries
        return takeNumbersByID[id]
    }

    func hasSidecar(for entry: PersistedTakeEntry) -> Bool {
        !missingSidecarIDs.contains(entry.id)
    }

    func loadRecord(for id: UUID) -> TakeTranscriptRecord? {
        guard let record = persistence.loadRecord(for: id) else {
            missingSidecarIDs.insert(id)
            if latestExportableEntry?.id == id {
                refreshLatestExportableEntry()
            }
            return nil
        }
        missingSidecarIDs.remove(id)
        if let entry = entries.first(where: { $0.id == id }),
           let filename = entry.obsOutputFilename,
           !filename.isEmpty,
           record.obsOutputFilename != filename {
            return record.withOBSOutputFilename(filename)
        }
        return record
    }

    func latestExportableRecord() -> TakeTranscriptRecord? {
        for entry in entries where !missingSidecarIDs.contains(entry.id) {
            if let record = loadRecord(for: entry.id) {
                return record
            }
        }
        return nil
    }

    @discardableResult
    func saveTake(
        record: TakeTranscriptRecord,
        summary: TakeSummary,
        scriptID: UUID?,
        obsAnchored: Bool,
        obsOutputFilename: String? = nil,
        maxRetainedTakes: Int? = nil
    ) -> PersistedTakeEntry? {
        guard !isReadOnlyFutureVersion else { return nil }

        let isNewID = !entries.contains(where: { $0.id == record.id })
        let merged = TakeHistoryPersistence.mergeUpsert(
            record: record,
            summary: summary,
            scriptID: scriptID,
            obsAnchored: obsAnchored,
            obsOutputFilename: obsOutputFilename,
            into: entries,
            maxRetainedTakes: maxRetainedTakes ?? TakeHistoryPersistence.maxRetainedTakes
        )

        // Crash-safe ordering: write full sidecar atomically BEFORE updating index.json.
        guard persistence.saveSidecar(merged.effectiveRecord, for: merged.entry.id) else {
            return nil
        }

        guard persistence.saveIndex(merged.entries) else {
            if isNewID {
                persistence.deleteSidecar(for: merged.entry.id)
            }
            return nil
        }

        entries = merged.entries
        loadResult = .loaded(entries)
        missingSidecarIDs.remove(merged.entry.id)
        for prunedID in merged.prunedIDs {
            missingSidecarIDs.remove(prunedID)
            persistence.deleteSidecar(for: prunedID)
        }
        rebuildCaches()
        refreshLatestExportableEntry()
        return merged.entry
    }

    func attachOBSOutputFilename(_ rawFilename: String, to takeID: UUID) {
        guard !isReadOnlyFutureVersion,
              let sanitized = OBSWebSocketProtocol.sanitizeOutputFilename(rawFilename),
              let index = entries.firstIndex(where: { $0.id == takeID }) else {
            return
        }
        guard entries[index].obsOutputFilename != sanitized else { return }

        var nextEntries = entries
        nextEntries[index].obsOutputFilename = sanitized
        guard persistence.saveIndex(nextEntries) else { return }

        // Also persist the OBS filename into the sidecar payload so standalone exports stay in sync.
        if let existingRecord = persistence.loadRecord(for: takeID),
           existingRecord.obsOutputFilename != sanitized {
            _ = persistence.saveSidecar(existingRecord.withOBSOutputFilename(sanitized), for: takeID)
        }

        entries = nextEntries
        rebuildCaches()
        if latestExportableEntry?.id == takeID {
            latestExportableEntry = entries[index]
        }
    }

    func deleteTake(id: UUID) {
        guard !isReadOnlyFutureVersion else { return }
        guard entries.contains(where: { $0.id == id }) else { return }
        let nextEntries = entries.filter { $0.id != id }

        // Crash-safe ordering: update index.json atomically BEFORE deleting sidecar file.
        guard persistence.saveIndex(nextEntries) else { return }

        entries = nextEntries
        missingSidecarIDs.remove(id)
        persistence.deleteSidecar(for: id)
        rebuildCaches()
        refreshLatestExportableEntry()
        onDeletedTakeIDs?([id])
    }

    func deleteTakes(forScriptID scriptID: UUID) {
        guard !isReadOnlyFutureVersion else { return }
        let removedIDs = Set(entries.filter { $0.scriptID == scriptID }.map(\.id))
        guard !removedIDs.isEmpty else { return }
        let nextEntries = entries.filter { $0.scriptID != scriptID }

        guard persistence.saveIndex(nextEntries) else { return }

        entries = nextEntries
        for id in removedIDs {
            missingSidecarIDs.remove(id)
            persistence.deleteSidecar(for: id)
        }
        rebuildCaches()
        refreshLatestExportableEntry()
        onDeletedTakeIDs?(removedIDs)
    }

    func refreshSidecarAvailability() {
        let sidecarDirPath = persistence.sidecarPersistence.directoryURL.path
        let existingFilenames: Set<String>
        if let contents = try? FileManager.default.contentsOfDirectory(atPath: sidecarDirPath) {
            existingFilenames = Set(contents)
        } else {
            existingFilenames = []
        }

        var missing: Set<UUID> = []
        for entry in entries {
            let expectedFilename = "\(PersistedTakeEntry.canonicalSidecarKey(for: entry.id)).json"
            if !existingFilenames.contains(expectedFilename) {
                missing.insert(entry.id)
            }
        }
        missingSidecarIDs = missing
        refreshLatestExportableEntry()
    }

    func reloadFromDisk() {
        let result = persistence.loadIndexResult()
        loadResult = result
        switch result {
        case .loaded(let loaded):
            entries = loaded
        case .missing, .unsupportedVersion, .corrupted:
            entries = []
        }
        rebuildCaches()
        refreshSidecarAvailability()
    }

    func flushBackgroundIO() {
        backgroundIOQueue.sync {}
    }

    private func rebuildCaches() {
        var byScript: [UUID: [PersistedTakeEntry]] = [:]
        var counts: [UUID: Int] = [:]
        var grouped: [UUID?: [PersistedTakeEntry]] = [:]

        for entry in entries {
            if let scriptID = entry.scriptID {
                byScript[scriptID, default: []].append(entry)
                counts[scriptID, default: 0] += 1
            }
            grouped[entry.scriptID, default: []].append(entry)
        }

        // entries is already sorted newest-first, so reversing each group assigns oldest = Take #1.
        var numbers: [UUID: Int] = [:]
        numbers.reserveCapacity(entries.count)
        for (_, group) in grouped {
            for (offset, entry) in group.reversed().enumerated() {
                numbers[entry.id] = offset + 1
            }
        }

        takesByScriptID = byScript
        takeCountsByScriptID = counts
        takeNumbersByID = numbers
    }

    private func refreshLatestExportableEntry() {
        latestExportableEntry = entries.first { !missingSidecarIDs.contains($0.id) }
    }
}
