//
//  MultiTakeSessionStore.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Crash-safe, backup-excluded, Class C file-protected staging store for
//  multi-take scene recordings and temporary stitched MP4 exports.
//

import Foundation
import Observation

nonisolated enum MultiTakeStoreError: LocalizedError, Sendable {
    case unavailableApplicationSupportDirectory
    case invalidFilename(String)
    case unsafePathResolution
    case persistenceFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailableApplicationSupportDirectory:
            return "Could not access local staging storage."
        case .invalidFilename(let name):
            return "Rejected invalid take filename: \(name)"
        case .unsafePathResolution:
            return "Rejected staged take path outside the session directory."
        case .persistenceFailed(let detail):
            return "Could not save multi-take session metadata: \(detail)"
        }
    }
}

@Observable
@MainActor
final class MultiTakeSessionStore {
    private(set) var lastPersistenceError: String?

    @ObservationIgnored private let baseDirectoryURL: URL?
    @ObservationIgnored private let exportTemporaryDirectoryURL: URL
    @ObservationIgnored private let fileManager: FileManager

    init(
        baseDirectory: URL? = nil,
        exportTemporaryDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        if let baseDirectory {
            self.baseDirectoryURL = baseDirectory
        } else if let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            self.baseDirectoryURL = appSupport.appendingPathComponent("DanteMultiTake", isDirectory: true)
        } else {
            self.baseDirectoryURL = nil
        }

        if let exportTemporaryDirectory {
            self.exportTemporaryDirectoryURL = exportTemporaryDirectory
        } else {
            self.exportTemporaryDirectoryURL = fileManager.temporaryDirectory
                .appendingPathComponent("DanteStitchedExports", isDirectory: true)
        }

        // Sweep stale temporary stitched exports from previous runs only at store init.
        sweepTemporaryExports()
    }

    var exportDirectoryURL: URL {
        exportTemporaryDirectoryURL
    }

    // MARK: - Directory & URL Resolution

    func rootDirectory() throws -> URL {
        guard let root = baseDirectoryURL else {
            throw MultiTakeStoreError.unavailableApplicationSupportDirectory
        }
        try ensureProtectedDirectory(at: root)
        return root
    }

    func sessionDirectory(for sessionID: UUID) throws -> URL {
        let root = try rootDirectory()
        let dir = root.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        try ensureProtectedDirectory(at: dir)
        return dir
    }

    func makeTakeURL(sessionID: UUID, takeID: UUID) throws -> (url: URL, relativeFilename: String) {
        let filename = "\(takeID.uuidString.lowercased()).mov"
        let url = try resolveTakeURL(sessionID: sessionID, relativeFilename: filename)
        return (url: url, relativeFilename: filename)
    }

    func resolveTakeURL(sessionID: UUID, relativeFilename: String) throws -> URL {
        guard MultiTakeFilenameValidator.isValid(relativeFilename) else {
            throw MultiTakeStoreError.invalidFilename(relativeFilename)
        }
        let sessionDir = try sessionDirectory(for: sessionID)
        let candidate = sessionDir.appendingPathComponent(relativeFilename, isDirectory: false)

        let resolvedDir = sessionDir.resolvingSymlinksInPath().standardizedFileURL
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        let dirPrefix = resolvedDir.path.hasSuffix("/") ? resolvedDir.path : (resolvedDir.path + "/")
        guard resolvedCandidate.path.hasPrefix(dirPrefix) else {
            throw MultiTakeStoreError.unsafePathResolution
        }
        return resolvedCandidate
    }

    func makeStitchedExportURL(scriptTitle: String) throws -> URL {
        // Sweep older temporary exports right before starting a new export (never on sheet dismissal!).
        sweepTemporaryExports()
        try fileManager.createDirectory(
            at: exportTemporaryDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: exportTemporaryDirectoryURL.path
        )
        let sanitizedTitle = Self.sanitizedExportStem(from: scriptTitle)
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let filename = "\(sanitizedTitle)-\(suffix).mp4"
        return exportTemporaryDirectoryURL.appendingPathComponent(filename, isDirectory: false)
    }

    // MARK: - Crash-Safe Persistence

    @discardableResult
    func saveSession(_ session: MultiTakeSession) -> Bool {
        do {
            let dir = try sessionDirectory(for: session.id)
            let metadataURL = dir.appendingPathComponent("session.json", isDirectory: false)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(session)
            try data.write(to: metadataURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try? applyBackupExclusion(to: metadataURL)
            lastPersistenceError = nil
            return true
        } catch {
            lastPersistenceError = MultiTakeStoreError.persistenceFailed(error.localizedDescription).localizedDescription
            return false
        }
    }

    func loadSession(id sessionID: UUID) -> MultiTakeSession? {
        guard let dir = try? sessionDirectory(for: sessionID) else { return nil }
        let metadataURL = dir.appendingPathComponent("session.json", isDirectory: false)
        guard let data = try? Data(contentsOf: metadataURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MultiTakeSession.self, from: data)
    }

    /// Crash-safe take deletion: updates & persists `session.json` FIRST, then unlinks `.mov`.
    @discardableResult
    func deleteTake(
        in session: inout MultiTakeSession,
        sceneID: UUID,
        takeID: UUID
    ) -> Bool {
        let originalTakes = session.takesBySceneID[sceneID]
        var takes = originalTakes ?? []
        guard let removedIndex = takes.firstIndex(where: { $0.id == takeID }) else { return false }
        let removed = takes.remove(at: removedIndex)
        if removed.isKeeper, !takes.isEmpty, !takes.contains(where: \.isKeeper) {
            takes[takes.count - 1].isKeeper = true
        }
        if takes.isEmpty {
            session.takesBySceneID.removeValue(forKey: sceneID)
        } else {
            session.takesBySceneID[sceneID] = takes
        }

        guard saveSession(session) else {
            // Roll back in-memory snapshot exactly so on-disk state and keeper flags stay consistent.
            if let originalTakes {
                session.takesBySceneID[sceneID] = originalTakes
            } else {
                session.takesBySceneID.removeValue(forKey: sceneID)
            }
            return false
        }

        if let fileURL = try? resolveTakeURL(sessionID: session.id, relativeFilename: removed.relativeFilename) {
            try? fileManager.removeItem(at: fileURL)
        }
        return true
    }

    func deleteSession(id sessionID: UUID) {
        guard let root = baseDirectoryURL else { return }
        let dir = root.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        try? fileManager.removeItem(at: dir)
    }

    // MARK: - Orphan & Expiry Sweeps

    /// Sweeps unreferenced `.mov` files inside `<sessionID>/` ONLY when `session.json` decoded cleanly.
    /// Skips `activeRecordingURL` and any file modified within the last `gracePeriodSeconds` (default 60s).
    func sweepOrphanedTakes(
        in sessionID: UUID,
        activeRecordingURL: URL? = nil,
        gracePeriodSeconds: TimeInterval = 60,
        now: Date = Date()
    ) {
        guard let session = loadSession(id: sessionID),
              let dir = try? sessionDirectory(for: sessionID),
              let contents = try? fileManager.contentsOfDirectory(
                  at: dir,
                  includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return
        }

        let referencedNames = Set(
            session.takesBySceneID.values.flatMap { takes in
                takes.map(\.relativeFilename)
            }
        )
        let activePath = activeRecordingURL?.resolvingSymlinksInPath().standardizedFileURL.path

        for item in contents {
            guard item.pathExtension.lowercased() == "mov" else { continue }
            let resolvedItemPath = item.resolvingSymlinksInPath().standardizedFileURL.path
            if let activePath, resolvedItemPath == activePath { continue }
            if referencedNames.contains(item.lastPathComponent) { continue }
            let values = try? item.resourceValues(forKeys: [.contentModificationDateKey])
            if let modDate = values?.contentModificationDate,
               now.timeIntervalSince(modDate) < gracePeriodSeconds {
                continue
            }
            try? fileManager.removeItem(at: item)
        }
    }

    /// Removes abandoned staging directories older than `olderThanDays` (default 7 days),
    /// always excluding `activeSessionID`.
    func sweepExpiredSessions(
        excludingSessionID activeSessionID: UUID? = nil,
        olderThanDays: Int = 7,
        now: Date = Date()
    ) {
        guard let root = baseDirectoryURL,
              fileManager.fileExists(atPath: root.path),
              let entries = try? fileManager.contentsOfDirectory(
                  at: root,
                  includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return
        }
        let maxAgeSeconds = TimeInterval(max(1, olderThanDays)) * 86_400
        for entry in entries {
            if let activeSessionID, entry.lastPathComponent == activeSessionID.uuidString {
                continue
            }
            let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            let metadataURL = entry.appendingPathComponent("session.json", isDirectory: false)
            let metadataMod = (try? metadataURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let effectiveDate = metadataMod ?? values?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(effectiveDate) >= maxAgeSeconds {
                try? fileManager.removeItem(at: entry)
            }
        }
    }

    func sweepTemporaryExports() {
        guard fileManager.fileExists(atPath: exportTemporaryDirectoryURL.path),
              let items = try? fileManager.contentsOfDirectory(
                  at: exportTemporaryDirectoryURL,
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              ) else {
            return
        }
        for item in items {
            try? fileManager.removeItem(at: item)
        }
    }

    // MARK: - Helpers

    private func ensureProtectedDirectory(at url: URL) throws {
        if !fileManager.fileExists(atPath: url.path) {
            try fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
        }
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        try applyBackupExclusion(to: url)
    }

    private func applyBackupExclusion(to url: URL) throws {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutableURL.setResourceValues(values)
    }

    private static func sanitizedExportStem(from title: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let filtered = title.unicodeScalars.map { allowed.contains($0) ? Character($0) : " " }
        let collapsed = String(filtered)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "-")
        let stem = String(collapsed.prefix(36))
        return stem.isEmpty ? "Dante-Stitched-Take" : stem
    }
}
