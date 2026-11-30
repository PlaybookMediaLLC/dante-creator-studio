//
//  ScriptQueue.swift
//  Dante for Creators
//
//  Unified Script Queue model (`#31` shoot-day queues + `#104` batch audio & listening playlists):
//  Single source of truth surfaced through one Script Library queue builder so creators never
//  manage duplicate queue UX across Batch Shoot, Generate Audio Batch, and Listen as Playlist.
//

import Foundation

nonisolated enum ScriptQueueLaunchAction: String, CaseIterable, Identifiable, Codable, Sendable {
    case batchShoot
    case generateAudioBatch
    case listenAsPlaylist

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .batchShoot:         return "Start Batch Shoot"
        case .generateAudioBatch: return "Generate Audio Batch"
        case .listenAsPlaylist:   return "Listen as Playlist"
        }
    }

    var systemImage: String {
        switch self {
        case .batchShoot:         return "video.fill"
        case .generateAudioBatch: return "waveform.badge.plus"
        case .listenAsPlaylist:   return "headphones"
        }
    }
}

nonisolated struct ScriptQueue: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var title: String
    var scriptIDs: [UUID]
    var includeHookVariants: Bool
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        title: String,
        scriptIDs: [UUID],
        includeHookVariants: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled Queue" : title
        self.scriptIDs = scriptIDs
        self.includeHookVariants = includeHookVariants
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

@MainActor
extension ScriptQueue {
    /// Resolves ordered scripts from the provided library, dropping deleted/missing IDs cleanly.
    func resolvedScripts(from library: [DanteScript]) -> [DanteScript] {
        let byID = Dictionary(
            library.filter { !$0.isDeleted }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return scriptIDs.compactMap { byID[$0] }
    }
}

nonisolated struct ScriptQueuePersistence: Sendable {
    let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = appSupport
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("ScriptQueues", isDirectory: true)
                .appendingPathComponent("queues.json")
        }
    }

    func loadAll() -> [ScriptQueue] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let queues = (try? decoder.decode([ScriptQueue].self, from: data)) ?? []
        return queues.sorted { $0.updatedAt > $1.updatedAt }
    }

    @discardableResult
    func saveAll(_ queues: [ScriptQueue]) -> Bool {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(queues)
            #if os(iOS)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: fileURL, options: .atomic)
            #endif
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func upsert(_ queue: ScriptQueue) -> Bool {
        var all = loadAll()
        all.removeAll { $0.id == queue.id }
        all.insert(queue, at: 0)
        return saveAll(all)
    }

    @discardableResult
    func delete(queueID: UUID) -> Bool {
        let filtered = loadAll().filter { $0.id != queueID }
        return saveAll(filtered)
    }
}
