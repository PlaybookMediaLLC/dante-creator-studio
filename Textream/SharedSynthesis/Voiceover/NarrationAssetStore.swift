//
//  NarrationAssetStore.swift
//  Dante for Creators
//
//  Crash-safe, actor-serialized immutable voiceover asset store (`#100`):
//  - Stores pinned revision blobs under `Application Support/Dante for Creators/VoiceoverAssets/<scriptID>/`
//    with `isExcludedFromBackup = true` and iOS `.completeFileProtectionUntilFirstUserAuthentication`.
//  - Atomic write ordering: writes `blobs/<sha256>.pcm.tmp` -> renames to `blobs/<sha256>.pcm`
//    STRICTLY BEFORE atomically writing `revision-<id>.json`.
//  - Mark-and-Sweep GC (zero fragile refCount): computes live root set from all persisted revisions
//    plus active in-memory `NarrationAssetLease` (`export`, `playback`, `undoStack`) tokens.
//    NEVER evicts pinned blobs under quota pressure (throws `.storageQuotaExceeded` instead).
//  - Model-update pinning: existing revisions keep their pinned `modelRevision` until the creator
//    explicitly opts into "Regenerate with newer model."
//

import CryptoKit
import DanteSynthesisKit
import Foundation

nonisolated enum NarrationAssetLeaseKind: String, Codable, Sendable {
    case exportLease
    case playbackLease
    case undoStack
}

nonisolated struct NarrationAssetLease: Identifiable, Hashable, Sendable {
    let id: UUID
    let scriptID: UUID
    let kind: NarrationAssetLeaseKind
    let blobHashes: Set<String>

    init(
        id: UUID = UUID(),
        scriptID: UUID,
        kind: NarrationAssetLeaseKind,
        blobHashes: Set<String>
    ) {
        self.id = id
        self.scriptID = scriptID
        self.kind = kind
        self.blobHashes = blobHashes
    }
}

nonisolated struct NarrationSegmentAssetRef: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let pageIndex: Int
    let speakerRole: String?
    let text: String
    let contextHash: String
    let blobSHA256: String
    let sampleRateHz: Int
    let sampleCount: Int
    let leadingSilenceSeconds: Double
    let trailingSilenceSeconds: Double
    let timingProvenance: DanteTimingProvenance
    let isAudioDescription: Bool

    init(
        id: String,
        pageIndex: Int,
        speakerRole: String? = nil,
        text: String,
        contextHash: String,
        blobSHA256: String,
        sampleRateHz: Int = 24_000,
        sampleCount: Int,
        leadingSilenceSeconds: Double = 0,
        trailingSilenceSeconds: Double = 0,
        timingProvenance: DanteTimingProvenance = .segmentEstimated,
        isAudioDescription: Bool = false
    ) {
        self.id = id
        self.pageIndex = pageIndex
        self.speakerRole = speakerRole
        self.text = text
        self.contextHash = contextHash
        self.blobSHA256 = blobSHA256
        self.sampleRateHz = sampleRateHz
        self.sampleCount = sampleCount
        self.leadingSilenceSeconds = max(0, leadingSilenceSeconds)
        self.trailingSilenceSeconds = max(0, trailingSilenceSeconds)
        self.timingProvenance = timingProvenance
        self.isAudioDescription = isAudioDescription
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        pageIndex = try c.decode(Int.self, forKey: .pageIndex)
        speakerRole = try c.decodeIfPresent(String.self, forKey: .speakerRole)
        text = try c.decode(String.self, forKey: .text)
        contextHash = try c.decode(String.self, forKey: .contextHash)
        blobSHA256 = try c.decode(String.self, forKey: .blobSHA256)
        sampleRateHz = try c.decode(Int.self, forKey: .sampleRateHz)
        sampleCount = try c.decode(Int.self, forKey: .sampleCount)
        leadingSilenceSeconds = max(0, try c.decodeIfPresent(Double.self, forKey: .leadingSilenceSeconds) ?? 0)
        trailingSilenceSeconds = max(0, try c.decodeIfPresent(Double.self, forKey: .trailingSilenceSeconds) ?? 0)
        timingProvenance = try c.decode(DanteTimingProvenance.self, forKey: .timingProvenance)
        isAudioDescription = try c.decode(Bool.self, forKey: .isAudioDescription)
    }
}

nonisolated struct NarrationProjectRevision: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let scriptID: UUID
    let revisionNumber: Int
    let createdAt: Date
    let voiceID: String
    let localeIdentifier: String
    let speakingRate: Double
    let providerID: String
    let modelRevision: String
    let sourceRevisionHash: String
    let segments: [NarrationSegmentAssetRef]

    init(
        id: UUID = UUID(),
        scriptID: UUID,
        revisionNumber: Int,
        createdAt: Date = Date(),
        voiceID: String,
        localeIdentifier: String = "en-US",
        speakingRate: Double = 1.0,
        providerID: String,
        modelRevision: String,
        sourceRevisionHash: String,
        segments: [NarrationSegmentAssetRef]
    ) {
        self.id = id
        self.scriptID = scriptID
        self.revisionNumber = revisionNumber
        self.createdAt = createdAt
        self.voiceID = voiceID
        self.localeIdentifier = localeIdentifier
        self.speakingRate = speakingRate
        self.providerID = providerID
        self.modelRevision = modelRevision
        self.sourceRevisionHash = sourceRevisionHash
        self.segments = segments
    }

    var referencedBlobHashes: Set<String> {
        Set(segments.map(\.blobSHA256).filter { !$0.isEmpty })
    }

    /// True when a newer model pack is installed while this revision stays safely pinned to its recorded `modelRevision`.
    func hasNewerModelAvailable(installedModelRevision: String) -> Bool {
        !installedModelRevision.isEmpty && installedModelRevision != modelRevision
    }
}

nonisolated struct NarrationGCSummary: Equatable, Sendable {
    let sweptTempFiles: Int
    let sweptUnreferencedBlobs: Int
    let retainedPinnedBlobs: Int
}

nonisolated enum NarrationAssetStoreError: Error, LocalizedError, Equatable, Sendable {
    case storageQuotaExceeded(requiredBytes: UInt64, availableQuotaBytes: UInt64)
    case missingBlob(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .storageQuotaExceeded(let req, let avail):
            return "Voiceover storage quota exceeded (needed \(req) bytes, remaining \(avail) bytes). Delete old revisions before saving."
        case .missingBlob(let hash):
            return "Pinned voiceover audio blob \(hash.prefix(12)) is missing."
        case .ioFailure(let msg):
            return "Voiceover storage error: \(msg)"
        }
    }
}

actor NarrationAssetStore {
    nonisolated static let shared = NarrationAssetStore()

    let rootDirectory: URL
    let maxQuotaBytes: UInt64

    private var activeLeases: [UUID: NarrationAssetLease] = [:]

    init(
        rootDirectory: URL? = nil,
        maxQuotaBytes: UInt64 = 2 * 1024 * 1024 * 1024 // 2 GiB default quota for pinned voiceover assets
    ) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDirectory = appSupport
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("VoiceoverAssets", isDirectory: true)
        }
        self.maxQuotaBytes = maxQuotaBytes
    }

    nonisolated static func isValidSHA256Hex(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
        }
    }

    // MARK: - Leases (Live Root Set)

    func acquireLease(
        scriptID: UUID,
        kind: NarrationAssetLeaseKind,
        blobHashes: Set<String>
    ) -> NarrationAssetLease {
        let lease = NarrationAssetLease(scriptID: scriptID, kind: kind, blobHashes: blobHashes)
        activeLeases[lease.id] = lease
        return lease
    }

    func releaseLease(_ leaseID: UUID) {
        activeLeases.removeValue(forKey: leaseID)
    }

    // MARK: - Crash-Safe Blob + Revision Writes

    /// Stores a Float32 PCM blob atomically (`.tmp` -> final rename) under `blobs/<sha256>.pcm`,
    /// returning its lowercase SHA-256 hash. Enforces storage quota without evicting pinned blobs.
    func storePCMBlob(_ samples: [Float], forScriptID scriptID: UUID) throws -> String {
        let pcmData = samples.withUnsafeBytes { Data($0) }
        let sha256 = SHA256.hash(data: pcmData).map { String(format: "%02x", $0) }.joined()

        let blobsDir = blobsDirectory(forScriptID: scriptID)
        let finalURL = blobsDir.appendingPathComponent("\(sha256).pcm")
        let fm = FileManager.default

        if fm.fileExists(atPath: finalURL.path) {
            return sha256
        }

        let requiredBytes = UInt64(pcmData.count)
        var currentBytes = totalDiskUsageBytes()
        if currentBytes + requiredBytes > maxQuotaBytes {
            // Reclaim expired unreferenced blobs and orphaned `.tmp` files first (never evicting pinned blobs)
            _ = runMarkAndSweepGC(forScriptID: scriptID)
            currentBytes = totalDiskUsageBytes()
        }
        if currentBytes + requiredBytes > maxQuotaBytes {
            let remaining = maxQuotaBytes > currentBytes ? (maxQuotaBytes - currentBytes) : 0
            throw NarrationAssetStoreError.storageQuotaExceeded(
                requiredBytes: requiredBytes,
                availableQuotaBytes: remaining
            )
        }

        do {
            try ensureProtectedDirectory(blobsDir)
            let tmpURL = blobsDir.appendingPathComponent("\(sha256).\(UUID().uuidString).pcm.tmp")
            try writeProtectedData(pcmData, to: tmpURL)
            if fm.fileExists(atPath: finalURL.path) {
                try? fm.removeItem(at: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: finalURL)
            }
            excludeFromBackup(finalURL)
            return sha256
        } catch let err as NarrationAssetStoreError {
            throw err
        } catch {
            throw NarrationAssetStoreError.ioFailure(error.localizedDescription)
        }
    }

    func loadPCMBlob(sha256: String, forScriptID scriptID: UUID) throws -> [Float] {
        guard Self.isValidSHA256Hex(sha256) else {
            throw NarrationAssetStoreError.missingBlob(sha256)
        }
        let url = blobsDirectory(forScriptID: scriptID).appendingPathComponent("\(sha256).pcm")
        guard let data = try? Data(contentsOf: url) else {
            throw NarrationAssetStoreError.missingBlob(sha256)
        }
        let count = data.count / MemoryLayout<Float>.size
        var samples = [Float](repeating: 0, count: count)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return samples
    }

    /// Commits a `NarrationProjectRevision` atomically AFTER verifying every referenced blob already exists on disk.
    func saveRevision(_ revision: NarrationProjectRevision) throws {
        let fm = FileManager.default
        let blobsDir = blobsDirectory(forScriptID: revision.scriptID)
        for hash in revision.referencedBlobHashes {
            guard Self.isValidSHA256Hex(hash) else {
                throw NarrationAssetStoreError.missingBlob(hash)
            }
            let blobPath = blobsDir.appendingPathComponent("\(hash).pcm").path
            guard fm.fileExists(atPath: blobPath) else {
                throw NarrationAssetStoreError.missingBlob(hash)
            }
        }

        let scriptDir = scriptDirectory(forScriptID: revision.scriptID)
        do {
            try ensureProtectedDirectory(scriptDir)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(revision)

            let revURL = scriptDir.appendingPathComponent("revision-\(revision.id.uuidString).json")
            let tmpURL = scriptDir.appendingPathComponent("revision-\(revision.id.uuidString).\(UUID().uuidString).json.tmp")
            try writeProtectedData(data, to: tmpURL)
            if fm.fileExists(atPath: revURL.path) {
                _ = try fm.replaceItemAt(revURL, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: revURL)
            }
            excludeFromBackup(revURL)
        } catch let err as NarrationAssetStoreError {
            throw err
        } catch {
            throw NarrationAssetStoreError.ioFailure(error.localizedDescription)
        }
    }

    func listRevisions(forScriptID scriptID: UUID) -> [NarrationProjectRevision] {
        let dir = scriptDirectory(forScriptID: scriptID)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let revisions: [NarrationProjectRevision] = urls.compactMap { url in
            guard url.lastPathComponent.hasPrefix("revision-"), url.pathExtension == "json" else { return nil }
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(NarrationProjectRevision.self, from: data)
        }
        return revisions.sorted { $0.revisionNumber > $1.revisionNumber }
    }

    func deleteRevision(id revisionID: UUID, forScriptID scriptID: UUID) {
        let url = scriptDirectory(forScriptID: scriptID)
            .appendingPathComponent("revision-\(revisionID.uuidString).json")
        try? FileManager.default.removeItem(at: url)
    }

    /// Actor-serialized Mark-and-Sweep GC:
    /// 1. Marks all blob hashes referenced by any persisted revision or active in-memory lease.
    /// 2. Sweeps orphaned `.tmp` files immediately.
    /// 3. Sweeps unreferenced `.pcm` blobs older than `unreferencedGraceSeconds` (default 60 s).
    /// Pinned blobs are NEVER evicted.
    func runMarkAndSweepGC(
        forScriptID scriptID: UUID,
        unreferencedGraceSeconds: TimeInterval = 60.0,
        now: Date = Date()
    ) -> NarrationGCSummary {
        let fm = FileManager.default
        let scriptDir = scriptDirectory(forScriptID: scriptID)
        let blobsDir = blobsDirectory(forScriptID: scriptID)

        // Mark phase: live root set = all persisted revisions + all active leases for this script
        var liveHashes = Set<String>()
        for rev in listRevisions(forScriptID: scriptID) {
            liveHashes.formUnion(rev.referencedBlobHashes)
        }
        for lease in activeLeases.values where lease.scriptID == scriptID {
            liveHashes.formUnion(lease.blobHashes)
        }

        var sweptTmp = 0
        var sweptBlobs = 0
        var retained = 0

        // Sweep orphaned `.tmp` files in script dir
        if let scriptFiles = try? fm.contentsOfDirectory(at: scriptDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for url in scriptFiles where url.pathExtension == "tmp" {
                try? fm.removeItem(at: url)
                sweptTmp += 1
            }
        }

        // Sweep orphaned `.tmp` files and expired unreferenced `.pcm` blobs in blobs dir
        if let blobFiles = try? fm.contentsOfDirectory(
            at: blobsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in blobFiles {
                if url.pathExtension == "tmp" {
                    try? fm.removeItem(at: url)
                    sweptTmp += 1
                    continue
                }
                guard url.pathExtension == "pcm" else { continue }
                let hash = url.deletingPathExtension().lastPathComponent
                if liveHashes.contains(hash) {
                    retained += 1
                } else {
                    let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    if now.timeIntervalSince(mtime) >= unreferencedGraceSeconds {
                        try? fm.removeItem(at: url)
                        sweptBlobs += 1
                    } else {
                        retained += 1
                    }
                }
            }
        }

        return NarrationGCSummary(
            sweptTempFiles: sweptTmp,
            sweptUnreferencedBlobs: sweptBlobs,
            retainedPinnedBlobs: retained
        )
    }

    func totalDiskUsageBytes() -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let sz = vals.fileSize else { continue }
            total += UInt64(max(0, sz))
        }
        return total
    }

    // MARK: - Helpers

    private func scriptDirectory(forScriptID scriptID: UUID) -> URL {
        rootDirectory.appendingPathComponent(scriptID.uuidString, isDirectory: true)
    }

    private func blobsDirectory(forScriptID scriptID: UUID) -> URL {
        scriptDirectory(forScriptID: scriptID).appendingPathComponent("blobs", isDirectory: true)
    }

    private func ensureProtectedDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        excludeFromBackup(url)
    }

    private func excludeFromBackup(_ url: URL) {
        var copy = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? copy.setResourceValues(values)
    }

    private func writeProtectedData(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }
}
