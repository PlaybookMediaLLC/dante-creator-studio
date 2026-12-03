//
//  RehearsalSessionStore.swift
//  Dante for Creators
//
//  Isolated local persistence for Rehearsal Studio sessions (`#98`):
//  Stored strictly under `Application Support/Dante for Creators/Rehearsals/`
//  (never mixed into `TakeSidecarPersistence`, `SavedRecordingsStore`, or published exports).
//  Supports per-session delete, bulk delete, and script cascade deletion.
//

import Foundation

nonisolated enum RehearsalPracticeMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case fullRead
    case sentenceShadowing
    case paragraphLoop
    case presentationNotes
    case interviewRehearsal

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .fullRead:           return "Full Read"
        case .sentenceShadowing:  return "Sentence-by-Sentence"
        case .paragraphLoop:      return "Paragraph Loop"
        case .presentationNotes:  return "Presentation Notes"
        case .interviewRehearsal: return "Interview Rehearsal"
        }
    }
}

nonisolated struct RehearsalSessionRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let scriptID: UUID
    let scriptTitle: String
    let mode: RehearsalPracticeMode
    let createdAt: Date
    let voiceID: String
    let speakingRate: Double
    let listenOnlyFallback: Bool
    let metrics: RehearsalTurnMetrics

    init(
        id: UUID = UUID(),
        scriptID: UUID,
        scriptTitle: String,
        mode: RehearsalPracticeMode,
        createdAt: Date = Date(),
        voiceID: String,
        speakingRate: Double,
        listenOnlyFallback: Bool = false,
        metrics: RehearsalTurnMetrics
    ) {
        self.id = id
        self.scriptID = scriptID
        self.scriptTitle = scriptTitle
        self.mode = mode
        self.createdAt = createdAt
        self.voiceID = voiceID
        self.speakingRate = speakingRate
        self.listenOnlyFallback = listenOnlyFallback
        self.metrics = metrics
    }
}

nonisolated struct RehearsalSessionStore: Sendable {
    let directoryURL: URL

    init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directoryURL = appSupport
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("Rehearsals", isDirectory: true)
        }
    }

    private var indexURL: URL {
        directoryURL.appendingPathComponent("sessions.json")
    }

    private var pendingPurgesURL: URL {
        directoryURL.appendingPathComponent("pending-purges.json")
    }

    private enum LoadError: Error {
        case unreadable
    }

    private static let backgroundPurgeQueue = DispatchQueue(
        label: "com.playbookmedia.dante.rehearsal.purge",
        qos: .utility
    )

    private func loadAllChecked() throws -> [RehearsalSessionRecord] {
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: indexURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let records = try decoder.decode([RehearsalSessionRecord].self, from: data)
            return records.sorted { $0.createdAt > $1.createdAt }
        } catch {
            throw LoadError.unreadable
        }
    }

    func loadAll() -> [RehearsalSessionRecord] {
        (try? loadAllChecked()) ?? []
    }

    func sessions(forScriptID scriptID: UUID) -> [RehearsalSessionRecord] {
        loadAll().filter { $0.scriptID == scriptID }
    }

    @discardableResult
    func save(_ record: RehearsalSessionRecord) -> Bool {
        guard var all = try? loadAllChecked() else { return false }
        all.removeAll { $0.id == record.id }
        all.insert(record, at: 0)
        return persist(all)
    }

    @discardableResult
    func delete(sessionID: UUID) -> Bool {
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return true }
        guard let all = try? loadAllChecked() else { return false }
        let filtered = all.filter { $0.id != sessionID }
        guard filtered.count != all.count else { return true }
        return persist(filtered)
    }

    /// Cascade-deletes all rehearsal sessions associated with a permanently deleted script (`#98`, `#146`).
    @discardableResult
    func deleteSessions(forScriptID scriptID: UUID) -> Bool {
        deleteSessions(forScriptIDs: [scriptID])
    }

    /// Batched cascade delete with strict no-op short-circuits and read-error safety (`#146` PERF-3 / FAIL-2):
    /// returns `true` without disk I/O when `scriptIDs` is empty, `sessions.json` does not exist,
    /// or no stored sessions match; returns `false` without overwriting on transient read/decode failure.
    @discardableResult
    func deleteSessions(forScriptIDs scriptIDs: Set<UUID>) -> Bool {
        guard !scriptIDs.isEmpty else { return true }
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return true }
        guard let all = try? loadAllChecked() else { return false }
        let filtered = all.filter { !scriptIDs.contains($0.scriptID) }
        guard filtered.count != all.count else { return true }
        return persist(filtered)
    }

    /// Schedules batched rehearsal session purging off `@MainActor` with a durable retry ledger
    /// so transient read/write failures never drop pending purges or hitch UI threads (`#146` PERF-3 / FAIL-2).
    static func purgeInBackground(
        scriptIDs: Set<UUID>,
        directoryURL: URL? = nil
    ) {
        let store = RehearsalSessionStore(directoryURL: directoryURL)
        backgroundPurgeQueue.async {
            store.drainPendingPurges(adding: scriptIDs)
        }
    }

    @discardableResult
    func drainPendingPurges(adding newScriptIDs: Set<UUID> = []) -> Bool {
        var combined = loadPendingPurgeIDs()
        combined.formUnion(newScriptIDs)
        guard !combined.isEmpty else { return true }
        if deleteSessions(forScriptIDs: combined) {
            clearPendingPurgeIDs()
            return true
        }
        savePendingPurgeIDs(combined)
        return false
    }

    @discardableResult
    func deleteAllSessions() -> Bool {
        do {
            if FileManager.default.fileExists(atPath: directoryURL.path) {
                try FileManager.default.removeItem(at: directoryURL)
            }
            return true
        } catch {
            return false
        }
    }

    private func loadPendingPurgeIDs() -> Set<UUID> {
        guard FileManager.default.fileExists(atPath: pendingPurgesURL.path),
              let data = try? Data(contentsOf: pendingPurgesURL),
              let decoded = try? JSONDecoder().decode([UUID].self, from: data) else {
            return []
        }
        return Set(decoded)
    }

    private func savePendingPurgeIDs(_ ids: Set<UUID>) {
        guard !ids.isEmpty else {
            clearPendingPurgeIDs()
            return
        }
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Array(ids).sorted { $0.uuidString < $1.uuidString })
            try data.write(to: pendingPurgesURL, options: [.atomic])
        } catch {
            // Retry on next lifecycle drain if disk is unavailable.
        }
    }

    private func clearPendingPurgeIDs() {
        try? FileManager.default.removeItem(at: pendingPurgesURL)
    }

    private func persist(_ records: [RehearsalSessionRecord]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var dirCopy = directoryURL
            try? dirCopy.setResourceValues(values)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(records)
            #if os(iOS)
            try data.write(to: indexURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: indexURL, options: .atomic)
            #endif
            return true
        } catch {
            return false
        }
    }
}
