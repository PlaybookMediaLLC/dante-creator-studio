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

    @ObservationIgnored private var activeTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var retiringTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let urlSession: URLSession

    public var hasActiveDownload: Bool {
        packStates.values.contains(where: \.isInProgress)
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
                newStates[pack.id] = ready
                    ? .installed(installedAt: Date(), diskBytes: storage.directorySizeBytes(at: g2p))
                    : .notInstalled
            } else {
                newStates[pack.id] = .notInstalled
            }
        }
        packStates = newStates

        // Scan installed English voice binaries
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

    /// Cancels an active download and drains its task before allowing restart/deletion.
    public func cancelDownload(packID: String) async {
        if let task = activeTasks.removeValue(forKey: packID) {
            task.cancel()
            retiringTasks[packID] = task
            await task.value
            retiringTasks.removeValue(forKey: packID)
        }
        packStates[packID] = .notInstalled
    }

    /// Downloads, verifies (SHA-256), atomically stages, and protects a verified pack file set.
    /// Rejects corrupted hashes and preserves any previously working pack via atomic staging + rollback.
    public func installFiles(
        packID: String,
        files: [SynthesisPackFileEntry],
        destinationRoot: URL,
        requiredFreeBytes: Int64,
        remoteBaseURL: URL = URL(string: "https://huggingface.co")!,
        repository: String,
        postMoveCompile: (@Sendable (URL) async throws -> Void)? = nil
    ) async throws {
        // Drain any retiring task for this pack first
        if let retiring = retiringTasks[packID] {
            await retiring.value
        }
        try storage.ensureDirectoriesExist()
        try storage.checkFreeSpace(requiredBytes: requiredFreeBytes)

        let stageDir = storage.stagingRoot.appendingPathComponent("\(packID)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stageDir) }

        let totalExpected = max(1, files.reduce(Int64(0)) { $0 + max(0, $1.bytes) })
        var receivedTotal: Int64 = 0
        packStates[packID] = .downloading(progress: 0, bytesReceived: 0, totalBytes: totalExpected)

        do {
            for entry in files {
                try Task.checkCancellation()
                try Self.validateRelativePath(entry.relativePath)
                let targetFile = stageDir.appendingPathComponent(entry.relativePath)
                try FileManager.default.createDirectory(
                    at: targetFile.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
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

                let (data, response) = try await urlSession.data(for: request)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw SpeechSynthesisError.inferenceFailed("HTTP error downloading \(entry.relativePath)")
                }

                if existingBytes > 0 && http.statusCode == 206 {
                    let handle = try FileHandle(forWritingTo: partialURL)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                } else {
                    try data.write(to: partialURL, options: .atomic)
                }

                receivedTotal += Int64(data.count)
                let progress = min(1.0, Double(receivedTotal) / Double(totalExpected))
                packStates[packID] = .downloading(
                    progress: progress,
                    bytesReceived: receivedTotal,
                    totalBytes: totalExpected
                )

                packStates[packID] = .verifying
                let actualHash = try SynthesisModelCatalog.sha256Hex(ofFile: partialURL)
                if !entry.sha256.isEmpty && actualHash.lowercased() != entry.sha256.lowercased() {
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

            // Atomic directory swap with rollback backup if destination already existed
            try Self.atomicDirectorySwap(staged: stageDir, destination: destinationRoot)
            try storage.applyStorageProtection(to: destinationRoot)

            if let postMoveCompile {
                packStates[packID] = .compiling
                try await postMoveCompile(destinationRoot)
                try storage.applyStorageProtection(to: destinationRoot)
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

    /// Downloads and converts an optional English Kokoro voice (`voices/<voice>.json` → 522,240-byte `.bin`).
    public func installEnglishVoice(
        _ voiceID: String,
        remoteBaseURL: URL = URL(string: "https://huggingface.co")!
    ) async throws {
        guard SpeechVoiceCatalog.isValidKokoroEnglishVoiceID(voiceID) else {
            throw SpeechSynthesisError.unsupportedVoice(voiceID)
        }
        let pins = catalog.kokoroAneV3Pins
        let v3Dir = storage.kokoroV3Directory(revision: pins.revision)
        let voicesDir = v3Dir.appendingPathComponent("voices", isDirectory: true)
        try FileManager.default.createDirectory(at: voicesDir, withIntermediateDirectories: true)

        let remoteURL = remoteBaseURL
            .appendingPathComponent(pins.repository)
            .appendingPathComponent("resolve")
            .appendingPathComponent(pins.baseRevision)
            .appendingPathComponent("voices/\(voiceID).json")

        let (jsonData, response) = try await urlSession.data(from: remoteURL)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw SpeechSynthesisError.inferenceFailed("Failed to download voice '\(voiceID)'")
        }
        let flatBin = try SynthesisModelCatalog.convertVoiceJSONToFlatBinary(jsonData)
        guard SynthesisModelCatalog.isValidFlatVoiceBinary(flatBin) else {
            throw SpeechSynthesisError.audioConversionFailed("Converted voice binary failed integrity check")
        }
        let destURL = voicesDir.appendingPathComponent("\(voiceID).bin")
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

    /// Atomically swaps `staged` into `destination`, restoring `destination` from backup if the move fails.
    public static func atomicDirectorySwap(staged: URL, destination: URL) throws {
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
            if hadExisting {
                try? fm.removeItem(at: backupURL)
            }
        } catch {
            if hadExisting && !fm.fileExists(atPath: destination.path) {
                try? fm.moveItem(at: backupURL, to: destination)
            }
            throw error
        }
    }
}
