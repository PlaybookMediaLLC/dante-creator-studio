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
    /// and sets `completeUntilFirstUserAuthentication` file protection on iOS.
    public func applyStorageProtection(to url: URL) throws {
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
        if let regular = values.volumeAvailableCapacity {
            return Int64(regular)
        }
        return 0
    }

    public func checkFreeSpace(requiredBytes: Int64) throws {
        let available = availableDiskSpaceBytes()
        if available > 0 && available < requiredBytes {
            throw SpeechSynthesisError.storageQuotaExceeded(requiredBytes: requiredBytes, availableBytes: available)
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

    /// Verifies that the local offline closure for the requested route profile & voice exists on disk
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

        guard fm.fileExists(atPath: manifestURL.path),
              fm.fileExists(atPath: vocabURL.path),
              fm.fileExists(atPath: baseIndexURL.path)
        else { return false }

        // Verify voice binary (either bundled root `<voice>.bin` or `voices/<voice>.bin`)
        let rootVoice = v3Dir.appendingPathComponent("\(voiceID).bin")
        let subVoice = v3Dir.appendingPathComponent("voices/\(voiceID).bin")
        let hasVoice = fm.fileExists(atPath: rootVoice.path) || fm.fileExists(atPath: subVoice.path)
        guard hasVoice else { return false }

        // Verify English G2P Core ML models + vocab + Misaki lexicon cache
        let g2pDir = englishG2PDirectory()
        let requiredG2P = [
            "g2p_vocab.json",
            "G2PEncoder.mlmodelc",
            "G2PDecoder.mlmodelc",
            "us_lexicon_cache.json",
        ]
        guard requiredG2P.allSatisfy({ fm.fileExists(atPath: g2pDir.appendingPathComponent($0).path) }) else {
            return false
        }

        // Verify fp32 vocoder index for `.automatic` vocoder precision on CPU-vocoder routes
        if !routeProfile.usesGPUForTail {
            let vocoderIndexURL = v3Dir.appendingPathComponent("vocoder-v2-index-v3.json")
            guard fm.fileExists(atPath: vocoderIndexURL.path) else { return false }
        }

        return true
    }

    /// Removes only generated ephemeral narration cache (`Caches/.../NarrationCache/`). Always offline-safe.
    public func clearGeneratedAudioCache() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: narrationCacheRoot.path) {
            try fm.removeItem(at: narrationCacheRoot)
        }
        try fm.createDirectory(at: narrationCacheRoot, withIntermediateDirectories: true)
        try applyStorageProtection(to: narrationCacheRoot)
    }

    /// Removes all installed model packs and staging artifacts. Caller must unload engines first.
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

    /// Cascade-deletes all persisted synthesis artifacts (voiceover assets, rehearsals, queue) for one script.
    public func deleteScriptSynthesisArtifacts(scriptID: UUID) {
        let fm = FileManager.default
        let scriptKey = scriptID.uuidString
        let targets = [
            voiceoverAssetsRoot.appendingPathComponent(scriptKey, isDirectory: true),
            rehearsalsRoot.appendingPathComponent(scriptKey, isDirectory: true),
        ]
        for url in targets where fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        }
    }

    /// Cascade purge for Settings -> "Delete All Speech Synthesis & Rehearsal Data".
    public func deleteAllSynthesisAndRehearsalData() throws {
        let fm = FileManager.default
        for dir in [modelsRoot, stagingRoot, narrationCacheRoot, voiceoverAssetsRoot, rehearsalsRoot, synthesisQueueRoot] {
            if fm.fileExists(atPath: dir.path) {
                try fm.removeItem(at: dir)
            }
        }
        try ensureDirectoriesExist()
    }
}

/// Privacy-enforcing logger for `DanteSynthesisKit`.
/// Never accepts raw script text, audio buffers, or custom pronunciation terms as public log arguments.
public enum SynthesisPrivacyLogger {
    private static let logger = Logger(subsystem: "com.playbookinteractivemediallc.app", category: "SpeechSynthesis")

    public static func info(_ message: StaticString) {
        logger.info("\(message, privacy: .public)")
    }

    public static func info(event: String, detail: String) {
        logger.info("[\(event, privacy: .public)] \(detail, privacy: .private)")
    }

    public static func warning(event: String, detail: String) {
        logger.warning("[\(event, privacy: .public)] \(detail, privacy: .private)")
    }

    public static func error(event: String, detail: String) {
        logger.error("[\(event, privacy: .public)] \(detail, privacy: .private)")
    }
}
