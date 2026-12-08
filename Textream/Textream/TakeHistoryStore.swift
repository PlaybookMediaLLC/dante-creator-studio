//
//  TakeHistoryStore.swift
//  Dante for Creators
//
//  Persistent, observable macOS take history store backed by TakeHistoryPersistence
//  (versioned index.json + TakeSidecarPersistence JSON payloads under Application Support).
//

import Foundation
import Observation
import os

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
    private(set) var roughCutSummariesByID: [UUID: RoughCutSummary] = [:]
    private(set) var cachedRoughCutOptions: RoughCutOptions = .default
    @ObservationIgnored private var roughCutHydrationInFlight: Set<UUID> = []
    @ObservationIgnored private var roughCutUnavailableIDs: Set<UUID> = []
    @ObservationIgnored private let roughCutHydrationEpochLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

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

    func loadRecordOffMainActor(for id: UUID) async -> TakeTranscriptRecord? {
        let sidecarPersistence = persistence.sidecarPersistence
        let key = PersistedTakeEntry.canonicalSidecarKey(for: id)
        let obsFilename = entries.first(where: { $0.id == id })?.obsOutputFilename
        let record = await Task.detached(priority: .userInitiated) {
            sidecarPersistence.load(for: key)
        }.value
        guard let record else { return nil }
        if let obsFilename, !obsFilename.isEmpty, record.obsOutputFilename != obsFilename {
            return record.withOBSOutputFilename(obsFilename)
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
        maxRetainedTakes: Int? = nil,
        roughCutOptions: RoughCutOptions? = nil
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
        let resolvedOptions = roughCutOptions ?? cachedRoughCutOptions
        if resolvedOptions != cachedRoughCutOptions {
            resetRoughCutCache(for: resolvedOptions)
        }
        roughCutHydrationInFlight.remove(merged.entry.id)
        roughCutUnavailableIDs.remove(merged.entry.id)
        if !merged.effectiveRecord.wordTimings.isEmpty {
            let computed = RoughCutBuilder.build(from: merged.effectiveRecord, options: resolvedOptions).summary
            if computed.isAvailable {
                roughCutSummariesByID[merged.entry.id] = computed
            } else {
                roughCutSummariesByID.removeValue(forKey: merged.entry.id)
                roughCutUnavailableIDs.insert(merged.entry.id)
            }
        } else {
            roughCutSummariesByID.removeValue(forKey: merged.entry.id)
        }
        for prunedID in merged.prunedIDs {
            missingSidecarIDs.remove(prunedID)
            roughCutSummariesByID.removeValue(forKey: prunedID)
            roughCutHydrationInFlight.remove(prunedID)
            roughCutUnavailableIDs.remove(prunedID)
            persistence.deleteSidecar(for: prunedID)
        }
        rebuildCaches()
        refreshLatestExportableEntry()
        return merged.entry
    }

    func roughCutSummary(for id: UUID, options: RoughCutOptions = .default) -> RoughCutSummary? {
        guard options == cachedRoughCutOptions else { return nil }
        return roughCutSummariesByID[id]
    }

    private func bumpRoughCutHydrationEpoch() {
        roughCutHydrationEpochLock.withLock { $0 &+= 1 }
    }

    private func resetRoughCutCache(for options: RoughCutOptions) {
        cachedRoughCutOptions = options
        bumpRoughCutHydrationEpoch()
        roughCutSummariesByID.removeAll()
        roughCutHydrationInFlight.removeAll()
        roughCutUnavailableIDs.removeAll()
    }

    /// Lazily hydrates a persisted take's rough-cut summary off `@MainActor` so `TakesHistoryView`
    /// never blocks the UI thread with synchronous sidecar disk reads.
    func hydrateRoughCutSummaryIfNeeded(
        for entry: PersistedTakeEntry,
        options: RoughCutOptions = .default
    ) {
        if options != cachedRoughCutOptions {
            resetRoughCutCache(for: options)
        }
        let id = entry.id
        guard entry.hasCaptions,
              !missingSidecarIDs.contains(id),
              !roughCutUnavailableIDs.contains(id),
              roughCutSummariesByID[id] == nil,
              roughCutHydrationInFlight.insert(id).inserted else {
            return
        }
        let epochLock = roughCutHydrationEpochLock
        let epoch = epochLock.withLock { $0 }
        let sidecarPersistence = persistence.sidecarPersistence
        let key = PersistedTakeEntry.canonicalSidecarKey(for: id)
        backgroundIOQueue.async {
            // Short-circuit obsolete slider-drag / reload jobs before touching disk or running the solver.
            guard epochLock.withLock({ $0 }) == epoch else { return }
            let loadedRecord = sidecarPersistence.load(for: key)
            guard epochLock.withLock({ $0 }) == epoch else { return }
            let computed: RoughCutSummary?
            if let record = loadedRecord, !record.wordTimings.isEmpty {
                let summary = RoughCutBuilder.build(from: record, options: options).summary
                computed = summary.isAvailable ? summary : nil
            } else {
                computed = nil
            }
            let sidecarMissing = (loadedRecord == nil)
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard epoch == self.roughCutHydrationEpochLock.withLock({ $0 }),
                      self.roughCutHydrationInFlight.remove(id) != nil,
                      self.entries.contains(where: { $0.id == id }),
                      self.roughCutSummariesByID[id] == nil else {
                    return
                }
                if let computed {
                    self.roughCutSummariesByID[id] = computed
                } else if sidecarMissing {
                    self.missingSidecarIDs.insert(id)
                    if self.latestExportableEntry?.id == id {
                        self.refreshLatestExportableEntry()
                    }
                } else {
                    self.roughCutUnavailableIDs.insert(id)
                }
            }
        }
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
        roughCutSummariesByID.removeValue(forKey: id)
        roughCutHydrationInFlight.remove(id)
        roughCutUnavailableIDs.remove(id)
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
            roughCutSummariesByID.removeValue(forKey: id)
            roughCutHydrationInFlight.remove(id)
            roughCutUnavailableIDs.remove(id)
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
                roughCutSummariesByID.removeValue(forKey: entry.id)
                roughCutUnavailableIDs.remove(entry.id)
            }
        }
        missingSidecarIDs = missing
        refreshLatestExportableEntry()
    }

    func reloadFromDisk() {
        let result = persistence.loadIndexResult()
        loadResult = result
        bumpRoughCutHydrationEpoch()
        roughCutSummariesByID.removeAll()
        roughCutHydrationInFlight.removeAll()
        roughCutUnavailableIDs.removeAll()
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
