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

    func loadAll() -> [RehearsalSessionRecord] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let records = (try? decoder.decode([RehearsalSessionRecord].self, from: data)) ?? []
        return records.sorted { $0.createdAt > $1.createdAt }
    }

    func sessions(forScriptID scriptID: UUID) -> [RehearsalSessionRecord] {
        loadAll().filter { $0.scriptID == scriptID }
    }

    @discardableResult
    func save(_ record: RehearsalSessionRecord) -> Bool {
        var all = loadAll()
        all.removeAll { $0.id == record.id }
        all.insert(record, at: 0)
        return persist(all)
    }

    @discardableResult
    func delete(sessionID: UUID) -> Bool {
        let filtered = loadAll().filter { $0.id != sessionID }
        return persist(filtered)
    }

    /// Cascade-deletes all rehearsal sessions associated with a deleted script (`#98`).
    @discardableResult
    func deleteSessions(forScriptID scriptID: UUID) -> Bool {
        let filtered = loadAll().filter { $0.scriptID != scriptID }
        return persist(filtered)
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
