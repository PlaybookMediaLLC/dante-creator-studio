import Foundation
import os

/// Manages non-nil, backup-excluded, sandbox-safe storage directories for on-device speech synthesis,
/// strictly isolated from `LocalSpeechModelStore` and `ModelRepositoryStore`.
public struct SynthesisStorageController: Sendable {
    public static let appFolderName = "Dante for Creators"
    public static let modelsSubdirectory = "SynthesisModels"
    public static let narrationCacheSubdirectory = "NarrationCache"
    public static let voiceoverAssetsSubdirectory = "VoiceoverAssets"
    public static let rehearsalsSubdirectory = "Rehearsals"
    public static let synthesisQueueSubdirectory = "SynthesisQueue"

    public let modelsRoot: URL
    public let stagingRoot: URL
    public let narrationCacheRoot: URL
    public let voiceoverAssetsRoot: URL
    public let rehearsalsRoot: URL
    public let synthesisQueueRoot: URL

    public static let shared = SynthesisStorageController()

    public init(
        applicationSupportBase: URL? = nil,
        cachesBase: URL? = nil
    ) {
        let fm = FileManager.default
        let appSupport = applicationSupportBase
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let caches = cachesBase
            ?? fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory

        let appRoot = appSupport.appendingPathComponent(Self.appFolderName, isDirectory: true)
        let cacheRoot = caches.appendingPathComponent(Self.appFolderName, isDirectory: true)

        self.modelsRoot = appRoot.appendingPathComponent(Self.modelsSubdirectory, isDirectory: true)
        self.stagingRoot = appRoot.appendingPathComponent("SynthesisStaging", isDirectory: true)
        self.narrationCacheRoot = cacheRoot.appendingPathComponent(Self.narrationCacheSubdirectory, isDirectory: true)
        self.voiceoverAssetsRoot = appRoot.appendingPathComponent(Self.voiceoverAssetsSubdirectory, isDirectory: true)
        self.rehearsalsRoot = appRoot.appendingPathComponent(Self.rehearsalsSubdirectory, isDirectory: true)
        self.synthesisQueueRoot = appRoot.appendingPathComponent(Self.synthesisQueueSubdirectory, isDirectory: true)
    }

    public func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        for dir in [modelsRoot, stagingRoot, narrationCacheRoot, voiceoverAssetsRoot, rehearsalsRoot, synthesisQueueRoot] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try applyStorageProtection(to: dir)
        }
    }

    /// Re-applies `isExcludedFromBackup = true` (required after atomic `moveItem` swaps, which reset xattrs)
    /// and sets `completeUntilFirstUserAuthentication` file protection on iOS recursively for directories.
    public func applyStorageProtection(to url: URL) throws {
        try applyProtectionSingleItem(url)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
              let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: nil) else {
            return
        }
        for case let childURL as URL in enumerator {
            try? applyProtectionSingleItem(childURL)
        }
    }

    private func applyProtectionSingleItem(_ url: URL) throws {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutableURL.setResourceValues(values)

        #if os(iOS)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }

    /// Expected FluidAudio ANE-v3 cache directory under `modelsRoot` for English.
    public func kokoroV3Directory(revision: String = SynthesisModelCatalog.bundled.kokoroAneV3Pins.revision) -> URL {
        modelsRoot
            .appendingPathComponent("kokoro-82m-coreml", isDirectory: true)
            .appendingPathComponent("ANE-v3", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
            .appendingPathComponent("en", isDirectory: true)
    }

    /// Expected FluidAudio English G2P directory (`<modelsRoot>/kokoro/`).
    public func englishG2PDirectory() -> URL {
        modelsRoot.appendingPathComponent("kokoro", isDirectory: true)
    }

    /// Returns available disk capacity in bytes on the volume hosting `modelsRoot`.
    public func availableDiskSpaceBytes() -> Int64 {
        let probeURL = FileManager.default.fileExists(atPath: modelsRoot.path)
            ? modelsRoot
            : modelsRoot.deletingLastPathComponent()
        guard let values = try? probeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) else {
            return 0
        }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let regular = values.volumeAvailableCapacity, regular > 0 {
            return Int64(regular)
        }
        return 0
    }

    /// Fail-closed disk space preflight (`#95`): rejects both genuinely insufficient space and
    /// unqueryable (`<= 0`) capacity so downloads never proceed blindly into disk exhaustion.
    public func checkFreeSpace(requiredBytes: Int64) throws {
        try checkFreeSpace(requiredBytes: requiredBytes, availableBytes: availableDiskSpaceBytes())
    }

    public func checkFreeSpace(requiredBytes: Int64, availableBytes: Int64) throws {
        guard requiredBytes >= 0 else { return }
        guard availableBytes >= requiredBytes else {
            throw SpeechSynthesisError.storageQuotaExceeded(
                requiredBytes: requiredBytes,
                availableBytes: max(0, availableBytes)
            )
        }
    }

    /// Computes total recursive bytes occupied by a directory (0 if absent).
    public func directorySizeBytes(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path),
              let enumerator = fm.enumerator(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              )
        else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true,
                  let size = vals.fileSize
            else { continue }
            total += Int64(size)
        }
        return total
    }

    /// Verifies that the complete local offline closure for `routeProfile` & `voiceID` exists on disk
    /// so `FluidAudioSpeechEngine` can initialize with `offlineOnly: true` and 0 HTTP calls.
    public func isOfflineClosureComplete(
        routeProfile: KokoroRouteProfile,
        voiceID: String = SpeechVoiceCatalog.defaultKokoroEnglishVoiceID,
        catalog: SynthesisModelCatalog = .bundled
    ) -> Bool {
        let fm = FileManager.default
        let v3Dir = kokoroV3Directory(revision: catalog.kokoroAneV3Pins.revision)
        let manifestURL = v3Dir.appendingPathComponent("manifest.json")
        let vocabURL = v3Dir.appendingPathComponent("vocab.json")
        let baseIndexURL = v3Dir.appendingPathComponent("base-index-v3.json")
        let vocoderIndexURL = v3Dir.appendingPathComponent("vocoder-v2-index-v3.json")

        // Both `.enV3GPU` and `.enV3CPUBase` run `.automatic` fp32 vocoder on ANE, requiring
        // `vocoder-v2-index-v3.json` alongside `base-index-v3.json`, `manifest.json`, and `vocab.json`.
        guard fm.fileExists(atPath: manifestURL.path),
              fm.fileExists(atPath: vocabURL.path),
              fm.fileExists(atPath: baseIndexURL.path),
              fm.fileExists(atPath: vocoderIndexURL.path)
        else { return false }

        // Default voice `af_heart.bin` is always loaded by `KokoroAneModelStore.loadModels()`.
        guard hasVoiceBinary(SpeechVoiceCatalog.defaultKokoroEnglishVoiceID, in: v3Dir, fm: fm),
              hasVoiceBinary(voiceID, in: v3Dir, fm: fm)
        else { return false }

        // Verify English G2P Core ML models + vocab + Misaki lexicon cache
        let g2pDir = englishG2PDirectory()
        let requiredG2P = [
            "g2p_vocab.json",
            "G2PEncoder.mlmodelc",
            "G2PDecoder.mlmodelc",
            "us_lexicon_cache.json",
        ]
        for rel in requiredG2P {
            guard fm.fileExists(atPath: g2pDir.appendingPathComponent(rel).path) else {
                return false
            }
        }

        // Route-specific compiled model directories
        switch routeProfile {
        case .enV3GPU:
            return hasNonEmptyDirectory(v3Dir.appendingPathComponent("fast"), fm: fm)
                && hasNonEmptyDirectory(v3Dir.appendingPathComponent("decoder"), fm: fm)
                && hasNonEmptyDirectory(v3Dir.appendingPathComponent("base"), fm: fm)
        case .enV3CPUBase:
            return hasNonEmptyDirectory(v3Dir.appendingPathComponent("base"), fm: fm)
        }
    }

    private func hasVoiceBinary(_ voiceID: String, in v3Dir: URL, fm: FileManager) -> Bool {
        let rootVoice = v3Dir.appendingPathComponent("\(voiceID).bin")
        let subVoice = v3Dir.appendingPathComponent("voices/\(voiceID).bin")
        return fm.fileExists(atPath: rootVoice.path) || fm.fileExists(atPath: subVoice.path)
    }

    private func hasNonEmptyDirectory(_ url: URL, fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let contents = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
        return !contents.isEmpty
    }

    /// Clears only generated audio cache (`Caches/Dante for Creators/NarrationCache`). Offline-safe.
    public func clearGeneratedAudioCache() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: narrationCacheRoot.path) {
            try fm.removeItem(at: narrationCacheRoot)
        }
        try fm.createDirectory(at: narrationCacheRoot, withIntermediateDirectories: true)
        try applyStorageProtection(to: narrationCacheRoot)
    }

    /// Deletes all installed Kokoro model packs and staging files.
    public func deleteAllInstalledModelPacks() throws {
        let fm = FileManager.default
        for dir in [modelsRoot, stagingRoot] {
            if fm.fileExists(atPath: dir.path) {
                try fm.removeItem(at: dir)
            }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try applyStorageProtection(to: dir)
        }
    }

    /// Cascade purge for "Delete All Speech Synthesis & Rehearsal Data" (`#95`).
    public func deleteAllSynthesisAndRehearsalData() throws {
        let fm = FileManager.default
        for dir in [modelsRoot, stagingRoot, narrationCacheRoot, voiceoverAssetsRoot, rehearsalsRoot, synthesisQueueRoot] {
            if fm.fileExists(atPath: dir.path) {
                try fm.removeItem(at: dir)
            }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try applyStorageProtection(to: dir)
        }
    }

    /// Deletes voiceover assets, rehearsals, and synthesis queue artifacts belonging to a deleted script.
    public func deleteScriptSynthesisArtifacts(scriptID: UUID) {
        let fm = FileManager.default
        let key = scriptID.uuidString
        for root in [voiceoverAssetsRoot, rehearsalsRoot, synthesisQueueRoot] {
            let folder = root.appendingPathComponent(key, isDirectory: true)
            if fm.fileExists(atPath: folder.path) {
                try? fm.removeItem(at: folder)
            }
        }
    }
}

// MARK: - Privacy-Safe Logger Helper

/// Enforces `.private` redaction so raw script text, pronunciation lexicons, or audio payloads
/// are never emitted into unified system logs (`#95`).
public enum SynthesisPrivacyLogger {
    private static let logger = Logger(
        subsystem: "com.playbookinteractivemediallc.app",
        category: "SpeechSynthesis"
    )

    public static func info(_ event: StaticString, detail: String = "") {
        if detail.isEmpty {
            logger.info("\(event, privacy: .public)")
        } else {
            logger.info("\(event, privacy: .public): \(detail, privacy: .private)")
        }
    }

    public static func error(_ event: StaticString, detail: String) {
        logger.error("\(event, privacy: .public): \(detail, privacy: .private)")
    }
}
