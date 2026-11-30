import Foundation
import Observation

public enum SynthesisPackInstallState: Equatable, Sendable {
    case notInstalled
    case downloading(progress: Double, bytesReceived: Int64, totalBytes: Int64)
    case verifying
    case compiling
    case installed(installedAt: Date, diskBytes: Int64)
    case failed(String)

    public var isInProgress: Bool {
        switch self {
        case .downloading, .verifying, .compiling:
            return true
        case .notInstalled, .installed, .failed:
            return false
        }
    }

    public var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }
}

/// Manages atomic, resumable, SHA-256-verified on-device Kokoro model pack & voice downloads,
/// isolated from ASR's `ModelDownloadManager` while sharing Sparkle deferral state via `hasActiveDownload`.
@Observable
@MainActor
public final class SynthesisModelManager {
    public static let shared = SynthesisModelManager()

    public let catalog: SynthesisModelCatalog
    public let storage: SynthesisStorageController

    public private(set) var packStates: [String: SynthesisPackInstallState] = [:]
    public private(set) var installedVoiceIDs: Set<String> = []
    public private(set) var modelDiskUsageBytes: Int64 = 0
    public private(set) var audioCacheDiskUsageBytes: Int64 = 0
    public private(set) var availableDiskSpaceBytes: Int64 = 0
    public private(set) var lastErrorMessage: String?

    @ObservationIgnored private var activeTasks: [String: Task<Void, Error>] = [:]
    @ObservationIgnored private var retiringTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let urlSession: URLSession

    public var hasActiveDownload: Bool {
        packStates.values.contains(where: \.isInProgress) || !activeTasks.isEmpty
    }

    public init(
        catalog: SynthesisModelCatalog = .bundled,
        storage: SynthesisStorageController = .shared,
        urlSession: URLSession = .shared
    ) {
        self.catalog = catalog
        self.storage = storage
        self.urlSession = urlSession
        refreshStateFromDisk()
    }

    public func refreshStateFromDisk() {
        try? storage.ensureDirectoriesExist()
        availableDiskSpaceBytes = storage.availableDiskSpaceBytes()
        modelDiskUsageBytes = storage.directorySizeBytes(at: storage.modelsRoot)
        audioCacheDiskUsageBytes = storage.directorySizeBytes(at: storage.narrationCacheRoot)

        var newStates: [String: SynthesisPackInstallState] = [:]
        for pack in catalog.packs {
            if let existing = packStates[pack.id], existing.isInProgress {
                newStates[pack.id] = existing
                continue
            }
            if let route = KokoroRouteProfile(rawValue: pack.routeProfileID),
               pack.kind == .coreModel,
               storage.isOfflineClosureComplete(routeProfile: route, catalog: catalog)
            {
                let size = storage.directorySizeBytes(at: storage.kokoroV3Directory(revision: catalog.kokoroAneV3Pins.revision))
                newStates[pack.id] = .installed(installedAt: Date(), diskBytes: size)
            } else if pack.kind == .g2pLexicon {
                let g2p = storage.englishG2PDirectory()
                let ready = FileManager.default.fileExists(atPath: g2p.appendingPathComponent("us_lexicon_cache.json").path)
                    && FileManager.default.fileExists(atPath: g2p.appendingPathComponent("G2PEncoder.mlmodelc").path)
                    && FileManager.default.fileExists(atPath: g2p.appendingPathComponent("G2PDecoder.mlmodelc").path)
                    && FileManager.default.fileExists(atPath: g2p.appendingPathComponent("g2p_vocab.json").path)
                newStates[pack.id] = ready
                    ? .installed(installedAt: Date(), diskBytes: storage.directorySizeBytes(at: g2p))
                    : .notInstalled
            } else {
                newStates[pack.id] = .notInstalled
            }
        }
        packStates = newStates

        let v3Dir = storage.kokoroV3Directory(revision: catalog.kokoroAneV3Pins.revision)
        var voices = Set<String>()
        for entry in catalog.englishVoices where SpeechVoiceCatalog.isValidKokoroEnglishVoiceID(entry.id) {
            let rootBin = v3Dir.appendingPathComponent("\(entry.id).bin")
            let subBin = v3Dir.appendingPathComponent("voices/\(entry.id).bin")
            if FileManager.default.fileExists(atPath: rootBin.path)
                || FileManager.default.fileExists(atPath: subBin.path)
            {
                voices.insert(entry.id)
            }
        }
        installedVoiceIDs = voices
    }

    public func isCorePackInstalled(for routeProfile: KokoroRouteProfile) -> Bool {
        storage.isOfflineClosureComplete(routeProfile: routeProfile, catalog: catalog)
    }

    public func state(for packID: String) -> SynthesisPackInstallState {
        packStates[packID] ?? .notInstalled
    }

    /// Cancels an active download, drains its task, and cleans staging partial files.
    public func cancelDownload(packID: String) async {
        if let task = activeTasks.removeValue(forKey: packID) {
            task.cancel()
            let drain = Task { _ = try? await task.value }
            retiringTasks[packID] = drain
            await drain.value
            retiringTasks.removeValue(forKey: packID)
        }
        let deterministicStage = storage.stagingRoot.appendingPathComponent(packID, isDirectory: true)
        try? FileManager.default.removeItem(at: deterministicStage)
        if packStates[packID]?.isInProgress == true {
            packStates[packID] = .notInstalled
        }
        refreshStateFromDisk()
    }

    /// Downloads, streams to disk (no full-file RAM buffering), cryptographically verifies SHA-256
    /// (strictly fail-closed on empty/invalid digest), atomically swaps with rollback preserved across
    /// `postMoveCompile`, and re-applies storage protection.
    public func installFiles(
        packID: String,
        files: [SynthesisPackFileEntry],
        destinationRoot: URL,
        requiredFreeBytes: Int64,
        remoteBaseURL: URL = URL(string: "https://huggingface.co")!,
        repository: String,
        postMoveCompile: (@Sendable (URL) async throws -> Void)? = nil
    ) async throws {
        if let retiring = retiringTasks[packID] {
            await retiring.value
        }
        if let existingTask = activeTasks[packID] {
            try await existingTask.value
            return
        }

        let task = Task<Void, Error> { @MainActor in
            try await self.performInstallFiles(
                packID: packID,
                files: files,
                destinationRoot: destinationRoot,
                requiredFreeBytes: requiredFreeBytes,
                remoteBaseURL: remoteBaseURL,
                repository: repository,
                postMoveCompile: postMoveCompile
            )
        }
        activeTasks[packID] = task
        defer { activeTasks.removeValue(forKey: packID) }
        try await task.value
    }

    private func performInstallFiles(
        packID: String,
        files: [SynthesisPackFileEntry],
        destinationRoot: URL,
        requiredFreeBytes: Int64,
        remoteBaseURL: URL,
        repository: String,
        postMoveCompile: (@Sendable (URL) async throws -> Void)?
    ) async throws {
        try Self.validatePackID(packID)
        try storage.ensureDirectoriesExist()
        try storage.checkFreeSpace(requiredBytes: requiredFreeBytes)

        // Deterministic staging directory enables real HTTP Range resume across retries.
        let stageDir = storage.stagingRoot.appendingPathComponent(packID, isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)

        let totalExpected = max(1, files.reduce(Int64(0)) { $0 + max(0, $1.bytes) })
        var receivedTotal: Int64 = 0
        packStates[packID] = .downloading(progress: 0, bytesReceived: 0, totalBytes: totalExpected)

        do {
            for entry in files {
                try Task.checkCancellation()
                try Self.validateRelativePath(entry.relativePath)
                guard Self.isValidSHA256Hex(entry.sha256) else {
                    throw SpeechSynthesisError.inferenceFailed(
                        "Missing or invalid pinned SHA-256 digest for \(entry.relativePath)"
                    )
                }

                let targetFile = stageDir.appendingPathComponent(entry.relativePath)
                try FileManager.default.createDirectory(
                    at: targetFile.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )

                // Reuse already verified staged file if resuming a multi-file pack
                if FileManager.default.fileExists(atPath: targetFile.path),
                   (try? SynthesisModelCatalog.sha256Hex(ofFile: targetFile).lowercased()) == entry.sha256.lowercased()
                {
                    receivedTotal += max(0, entry.bytes)
                    continue
                }

                let partialURL = targetFile.appendingPathExtension("partial")
                let remoteURL = remoteBaseURL
                    .appendingPathComponent(repository)
                    .appendingPathComponent("resolve")
                    .appendingPathComponent(entry.revision)
                    .appendingPathComponent(entry.remotePath)

                var request = URLRequest(url: remoteURL)
                var existingBytes: Int64 = 0
                if let attrs = try? FileManager.default.attributesOfItem(atPath: partialURL.path),
                   let size = attrs[.size] as? NSNumber,
                   size.int64Value > 0
                {
                    existingBytes = size.int64Value
                    request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
                }

                // Stream to disk off-heap via URLSession.download(for:)
                let (tempDownloadURL, response) = try await urlSession.download(for: request)
                defer { try? FileManager.default.removeItem(at: tempDownloadURL) }

                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw SpeechSynthesisError.inferenceFailed("HTTP error downloading \(entry.relativePath)")
                }

                let downloadedAttrs = try? FileManager.default.attributesOfItem(atPath: tempDownloadURL.path)
                let downloadedSize = (downloadedAttrs?[.size] as? NSNumber)?.int64Value ?? 0

                if existingBytes > 0 && http.statusCode == 206 {
                    try Self.appendFile(from: tempDownloadURL, to: partialURL)
                } else {
                    if FileManager.default.fileExists(atPath: partialURL.path) {
                        try FileManager.default.removeItem(at: partialURL)
                    }
                    try FileManager.default.moveItem(at: tempDownloadURL, to: partialURL)
                }

                receivedTotal += downloadedSize
                let progress = min(1.0, Double(receivedTotal) / Double(totalExpected))
                packStates[packID] = .downloading(
                    progress: progress,
                    bytesReceived: receivedTotal,
                    totalBytes: totalExpected
                )

                packStates[packID] = .verifying
                let actualHash = try SynthesisModelCatalog.sha256Hex(ofFile: partialURL)
                guard actualHash.lowercased() == entry.sha256.lowercased() else {
                    try? FileManager.default.removeItem(at: partialURL)
                    throw SpeechSynthesisError.inferenceFailed(
                        "SHA-256 mismatch for \(entry.relativePath): expected \(entry.sha256), got \(actualHash)"
                    )
                }
                if FileManager.default.fileExists(atPath: targetFile.path) {
                    try FileManager.default.removeItem(at: targetFile)
                }
                try FileManager.default.moveItem(at: partialURL, to: targetFile)
            }

            // Atomic swap keeping backup alive across postMoveCompile so compile failures roll back cleanly!
            let rollbackBackup = try Self.swapWithRollbackBackup(staged: stageDir, destination: destinationRoot)
            do {
                try storage.applyStorageProtection(to: destinationRoot)
                if let postMoveCompile {
                    packStates[packID] = .compiling
                    try await postMoveCompile(destinationRoot)
                    try storage.applyStorageProtection(to: destinationRoot)
                }
                if let rollbackBackup {
                    try? FileManager.default.removeItem(at: rollbackBackup)
                }
            } catch {
                // Restore previous working pack atomically on compile/protection failure
                if let rollbackBackup {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: destinationRoot.path) {
                        try? fm.removeItem(at: destinationRoot)
                    }
                    try? fm.moveItem(at: rollbackBackup, to: destinationRoot)
                }
                throw error
            }

            let installedBytes = storage.directorySizeBytes(at: destinationRoot)
            packStates[packID] = .installed(installedAt: Date(), diskBytes: installedBytes)
            lastErrorMessage = nil
            refreshStateFromDisk()
        } catch is CancellationError {
            packStates[packID] = .notInstalled
            throw SpeechSynthesisError.cancelled
        } catch {
            packStates[packID] = .failed(error.localizedDescription)
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    /// Downloads and converts an optional English Kokoro voice (`ANE/af_heart.bin` for default voice,
    /// or `voices/<voice>.json` -> verified 522,240-byte `.bin` for optional voices), enforcing
    /// disk space preflight, Sparkle deferral tracking, and optional SHA-256 verification.
    public func installEnglishVoice(
        _ voiceID: String,
        expectedSHA256: String? = nil,
        remoteBaseURL: URL = URL(string: "https://huggingface.co")!
    ) async throws {
        guard SpeechVoiceCatalog.isValidKokoroEnglishVoiceID(voiceID) else {
            throw SpeechSynthesisError.unsupportedVoice(voiceID)
        }
        try storage.ensureDirectoriesExist()
        try storage.checkFreeSpace(requiredBytes: 16 * 1024 * 1024)

        let packKey = "voice-\(voiceID)"
        packStates[packKey] = .downloading(progress: 0.1, bytesReceived: 0, totalBytes: 1_048_576)
        defer { packStates.removeValue(forKey: packKey) }

        let pins = catalog.kokoroAneV3Pins
        let v3Dir = storage.kokoroV3Directory(revision: pins.revision)
        let voicesDir = v3Dir.appendingPathComponent("voices", isDirectory: true)
        try FileManager.default.createDirectory(at: voicesDir, withIntermediateDirectories: true)

        let isDefaultBinary = (voiceID == SpeechVoiceCatalog.defaultKokoroEnglishVoiceID)
        let remotePath = isDefaultBinary ? "ANE/\(voiceID).bin" : "voices/\(voiceID).json"
        let remoteURL = remoteBaseURL
            .appendingPathComponent(pins.repository)
            .appendingPathComponent("resolve")
            .appendingPathComponent(pins.baseRevision)
            .appendingPathComponent(remotePath)

        let (tempURL, response) = try await urlSession.download(for: URLRequest(url: remoteURL))
        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw SpeechSynthesisError.inferenceFailed("Failed to download voice '\(voiceID)'")
        }

        packStates[packKey] = .verifying
        if let expectedSHA256 {
            guard Self.isValidSHA256Hex(expectedSHA256) else {
                throw SpeechSynthesisError.inferenceFailed("Invalid SHA-256 digest specified for voice '\(voiceID)'")
            }
            let actual = try SynthesisModelCatalog.sha256Hex(ofFile: tempURL)
            guard actual.lowercased() == expectedSHA256.lowercased() else {
                throw SpeechSynthesisError.inferenceFailed("SHA-256 mismatch for voice '\(voiceID)'")
            }
        }

        let payload = try Data(contentsOf: tempURL)
        let flatBin: Data = isDefaultBinary
            ? payload
            : try SynthesisModelCatalog.convertVoiceJSONToFlatBinary(payload)

        guard SynthesisModelCatalog.isValidFlatVoiceBinary(flatBin) else {
            throw SpeechSynthesisError.audioConversionFailed("Voice binary '\(voiceID)' failed integrity check")
        }

        let destURL = isDefaultBinary
            ? v3Dir.appendingPathComponent("\(voiceID).bin")
            : voicesDir.appendingPathComponent("\(voiceID).bin")
        try flatBin.write(to: destURL, options: .atomic)
        try storage.applyStorageProtection(to: destURL)
        refreshStateFromDisk()
    }

    /// Clears only generated audio cache (`NarrationCache`). Offline-safe; installed models stay intact.
    public func clearGeneratedAudioCache() throws {
        try storage.clearGeneratedAudioCache()
        refreshStateFromDisk()
    }

    /// Unloads `engine` first, then deletes all installed Kokoro model packs.
    public func deleteInstalledModelPacks(unloading engine: (any SpeechSynthesisEngine)? = nil) async throws {
        for packID in Array(activeTasks.keys) {
            await cancelDownload(packID: packID)
        }
        if let engine {
            await engine.unload()
        }
        try storage.deleteAllInstalledModelPacks()
        refreshStateFromDisk()
    }

    /// Cascade purge for "Delete All Speech Synthesis & Rehearsal Data".
    public func deleteAllSynthesisAndRehearsalData(unloading engine: (any SpeechSynthesisEngine)? = nil) async throws {
        for packID in Array(activeTasks.keys) {
            await cancelDownload(packID: packID)
        }
        if let engine {
            await engine.unload()
        }
        try storage.deleteAllSynthesisAndRehearsalData()
        refreshStateFromDisk()
    }

    public static func isValidSHA256Hex(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    public static func validatePackID(_ packID: String) throws {
        guard !packID.isEmpty,
              packID.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 })
        else {
            throw SpeechSynthesisError.inferenceFailed("Invalid synthesis pack identifier: \(packID)")
        }
    }

    public static func validateRelativePath(_ path: String) throws {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\\"),
              !path.contains("?"),
              !path.contains("#")
        else {
            throw SpeechSynthesisError.inferenceFailed("Unsafe relative asset path: \(path)")
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw SpeechSynthesisError.inferenceFailed("Path traversal rejected in asset path: \(path)")
        }
    }

    private static func appendFile(from source: URL, to destination: URL) throws {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        try writer.seekToEnd()
        while true {
            let chunk = try reader.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            try writer.write(contentsOf: chunk)
        }
    }

    /// Atomically swaps `staged` into `destination`, returning the backup URL if `destination` existed
    /// so callers can preserve rollback across post-move compilation before deleting the backup.
    public static func swapWithRollbackBackup(staged: URL, destination: URL) throws -> URL? {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let backupURL = parent.appendingPathComponent(".\(destination.lastPathComponent).backup-\(UUID().uuidString)")
        let hadExisting = fm.fileExists(atPath: destination.path)
        if hadExisting {
            try fm.moveItem(at: destination, to: backupURL)
        }
        do {
            try fm.moveItem(at: staged, to: destination)
            return hadExisting ? backupURL : nil
        } catch {
            if hadExisting && !fm.fileExists(atPath: destination.path) {
                try? fm.moveItem(at: backupURL, to: destination)
            }
            throw error
        }
    }
}
