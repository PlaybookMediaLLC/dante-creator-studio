//
//  ScriptThumbnailStore.swift
//  Dante for Creators
//
//  Hardened, content-addressed sidecar thumbnail storage & ImageIO processor (`#44`).
//  - Swift `actor` (zero `@unchecked Sendable`, zero AppKit/UIKit imports in `Shared/`)
//  - POSIX `O_NOFOLLOW` + `fstat(S_IFREG)` + 25 MB chunked reads (immune to symlink/FIFO hangs)
//  - Magic-byte 7-UTI raster allowlist + header-only 16,384px / 100 MP decompression-bomb defense
//  - Frame-0 `CGImageSourceCreateThumbnailAtIndex` + opaque 8-bpc sRGB `CGContext` flatten
//    (strips 100% of EXIF, GPS, IPTC, XMP, ICC profiles, and PNG text chunks)
//  - Adaptive sRGB JPEG compression `<= 512 KB`, SHA-256 content addressing, `128 MB` / `500` quota
//  - Two-tier decoded `CGImage` `NSCache` (480px thumbnail tier vs 1280px lightbox preview tier)
//  - Reference-counted pin table & strictly event-driven orphan GC (zero repeating timers)
//

import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif
#if canImport(Darwin)
import Darwin
#endif
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

nonisolated enum ScriptThumbnailError: Error, LocalizedError, Equatable, Sendable {
    case invalidAssetID
    case remoteURLForbidden
    case nonRegularOrUnsafeFile
    case fileNotFound
    case fileTooLarge(maxBytes: Int)
    case unsupportedImageFormat
    case imageDimensionsTooLarge(maxDimension: Int, maxMegapixels: Int)
    case decodeFailed
    case outputTooLarge(maxBytes: Int)
    case hashMismatch
    case storageQuotaExceeded(maxMB: Int)
    case writeFailed

    nonisolated var errorDescription: String? {
        switch self {
        case .invalidAssetID:
            return "Invalid thumbnail identifier."
        case .remoteURLForbidden:
            return "Only local image files can be attached as thumbnails."
        case .nonRegularOrUnsafeFile:
            return "Folders, symbolic links, and special files cannot be attached as thumbnails."
        case .fileNotFound:
            return "The selected image file could not be found."
        case .fileTooLarge(let maxBytes):
            return "Image files must be \(max(1, maxBytes / (1024 * 1024))) MB or smaller."
        case .unsupportedImageFormat:
            return "Unsupported image format. Use PNG, JPEG, HEIC, WebP, TIFF, BMP, or GIF."
        case .imageDimensionsTooLarge(_, let maxMP):
            return "Image resolution exceeds the \(maxMP)-megapixel safety limit."
        case .decodeFailed:
            return "This image could not be decoded."
        case .outputTooLarge(let maxBytes):
            return "Compressed thumbnail exceeded the \(maxBytes / 1024) KB storage limit."
        case .hashMismatch:
            return "Thumbnail integrity check failed."
        case .storageQuotaExceeded(let maxMB):
            return "Local thumbnail storage reached the \(maxMB) MB limit. Remove unused thumbnails to add more."
        case .writeFailed:
            return "Could not save the thumbnail image locally."
        }
    }
}

nonisolated enum ThumbnailDisplayTier: Int, Sendable {
    /// Header, collapsed ribbon, Inspector card, and Rehearse/Film pre-shoot banners (~518 KB decoded RGBA).
    case thumbnail = 480
    /// Full-size 16:9 lightbox preview (~3.69 MB decoded RGBA, evicted on dismiss).
    case preview = 1280
}

nonisolated struct ThumbnailIngestResult: Equatable, Sendable {
    let assetID: String
    let byteCount: Int
    let pixelWidth: Int
    let pixelHeight: Int
}

#if canImport(CoreGraphics)
private nonisolated final class CachedCGImageBox {
    let image: CGImage
    let costBytes: Int

    nonisolated init(image: CGImage) {
        self.image = image
        self.costBytes = max(1, image.bytesPerRow * image.height)
    }
}
#endif

actor ScriptThumbnailStore {
    nonisolated static let maxInputFileBytes = 25 * 1024 * 1024 // 25 MB
    nonisolated static let maxInputPixelDimension: Int64 = 16_384
    nonisolated static let maxInputPixelCount: Int64 = 100_000_000 // 100 MP
    nonisolated static let maxStoredPixelDimension = 1280
    nonisolated static let maxStoredThumbnailBytes = 512 * 1024 // 512 KB
    nonisolated static let maxDiskBytes: Int64 = 128 * 1024 * 1024 // 128 MB
    nonisolated static let maxStoredAssets = 500
    nonisolated static let defaultGracePeriodSeconds: TimeInterval = 300

    /// Exact magic-byte UTIs accepted by `CGImageSourceGetType` (explicitly excluding `.svg`, `.pdf`, `.psd`).
    nonisolated static let allowedImageTypeIdentifiers: Set<String> = [
        "public.png",
        "public.jpeg",
        "public.heic",
        "public.heif",
        "org.webmproject.webp",
        "public.tiff",
        "com.microsoft.bmp",
        "com.compuserve.gif",
    ]

    nonisolated static let allowedFilenameExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "tif", "tiff", "bmp", "gif",
    ]

    #if canImport(UniformTypeIdentifiers)
    nonisolated static var allowedContentTypes: [UTType] {
        var types: [UTType] = [.png, .jpeg, .heic, .tiff, .bmp, .gif]
        if let webp = UTType("org.webmproject.webp") {
            types.append(webp)
        }
        if let heif = UTType("public.heif"), !types.contains(heif) {
            types.append(heif)
        }
        return types
    }
    #endif

    nonisolated static func isSupportedImageFileURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return allowedFilenameExtensions.contains(url.pathExtension.lowercased())
    }

    nonisolated static func defaultDirectoryURL(alongsideLibraryFileURL libraryFileURL: URL? = nil) -> URL {
        if let libraryFileURL {
            return libraryFileURL
                .deletingLastPathComponent()
                .appendingPathComponent("Thumbnails", isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("Dante for Creators", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Thumbnails", isDirectory: true)
    }

    nonisolated static func defaultExcludeFromBackup() -> Bool {
        #if os(iOS)
        return true
        #elseif canImport(CloudKit)
        return CloudKitScriptSyncTransport.hasCloudKitEntitlement()
        #else
        return false
        #endif
    }

    nonisolated let directoryURL: URL
    nonisolated let excludeFromBackup: Bool
    nonisolated let maxDiskBytesLimit: Int64
    nonisolated let maxStoredAssetsLimit: Int

    #if canImport(CoreGraphics)
    private let thumbnailCache: NSCache<NSString, CachedCGImageBox>
    private let previewCache: NSCache<NSString, CachedCGImageBox>
    #endif
    private var pinCounts: [String: Int] = [:]

    init(
        directoryURL: URL? = nil,
        excludeFromBackup: Bool = ScriptThumbnailStore.defaultExcludeFromBackup(),
        maxDiskBytes: Int64 = ScriptThumbnailStore.maxDiskBytes,
        maxStoredAssets: Int = ScriptThumbnailStore.maxStoredAssets
    ) {
        self.directoryURL = directoryURL ?? Self.defaultDirectoryURL()
        self.excludeFromBackup = excludeFromBackup
        self.maxDiskBytesLimit = max(Int64(Self.maxStoredThumbnailBytes), maxDiskBytes)
        self.maxStoredAssetsLimit = max(1, maxStoredAssets)
        #if canImport(CoreGraphics)
        let thumbCache = NSCache<NSString, CachedCGImageBox>()
        thumbCache.countLimit = 24
        thumbCache.totalCostLimit = 16 * 1024 * 1024 // 16 MB for 480px display tier
        self.thumbnailCache = thumbCache

        let fullCache = NSCache<NSString, CachedCGImageBox>()
        fullCache.countLimit = 4
        fullCache.totalCostLimit = 20 * 1024 * 1024 // 20 MB for 1280px lightbox preview tier
        self.previewCache = fullCache
        #endif
    }

    nonisolated func fileURL(forAssetID assetID: String) -> URL? {
        guard let valid = ScriptPackaging.validatedThumbnailAssetID(assetID) else { return nil }
        return directoryURL.appendingPathComponent("\(valid).jpg", isDirectory: false)
    }

    // MARK: - Pinning & Existence Queries

    func pinAsset(_ assetID: String) {
        guard let valid = ScriptPackaging.validatedThumbnailAssetID(assetID) else { return }
        pinCounts[valid, default: 0] += 1
    }

    func unpinAsset(_ assetID: String) {
        guard let valid = ScriptPackaging.validatedThumbnailAssetID(assetID) else { return }
        guard let count = pinCounts[valid] else { return }
        if count <= 1 {
            pinCounts.removeValue(forKey: valid)
        } else {
            pinCounts[valid] = count - 1
        }
    }

    func hasAsset(_ assetID: String) -> Bool {
        guard let url = fileURL(forAssetID: assetID) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func missingAssetIDs(among assetIDs: Set<String>) -> Set<String> {
        var missing = Set<String>()
        for raw in assetIDs {
            guard let valid = ScriptPackaging.validatedThumbnailAssetID(raw) else { continue }
            if !hasAsset(valid) {
                missing.insert(valid)
            }
        }
        return missing
    }

    func storedData(forAssetID assetID: String) -> Data? {
        guard let url = fileURL(forAssetID: assetID) else { return nil }
        return try? Self.readRegularFilePOSIX(at: url, maxBytes: Self.maxStoredThumbnailBytes)
    }

    /// Creates a short-lived `0o600` temp copy for CloudKit `CKAsset(fileURL:)` upload so concurrent
    /// GC or replacements can never cause `CKError.assetFileNotFound` (`FAIL-3`). Caller must delete it in `defer`.
    func makeTemporaryUploadCopy(forAssetID assetID: String) throws -> (url: URL, byteCount: Int) {
        guard let valid = ScriptPackaging.validatedThumbnailAssetID(assetID),
              let sourceURL = fileURL(forAssetID: valid) else {
            throw ScriptThumbnailError.invalidAssetID
        }
        let data = try Self.readRegularFilePOSIX(at: sourceURL, maxBytes: Self.maxStoredThumbnailBytes)
        guard Self.sha256Hex(data) == valid else {
            throw ScriptThumbnailError.hashMismatch
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-thumb-upload", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: tempDir.path
        )
        #endif
        let tempURL = tempDir.appendingPathComponent("\(valid).\(UUID().uuidString).jpg")
        try Self.writeAtomicPOSIX(data: data, to: tempURL, excludeFromBackup: true)
        return (tempURL, data.count)
    }

    // MARK: - Local Ingest (Off-Actor POSIX + ImageIO, Actor-Isolated Quota & Atomic Write)

    nonisolated func ingestImage(
        fromFileURL url: URL,
        keepingReferencedIDs: Set<String>? = nil,
        pinAfterWrite: Bool = false
    ) async throws -> ThumbnailIngestResult {
        guard url.isFileURL else {
            throw ScriptThumbnailError.remoteURLForbidden
        }
        let rawData = try await Task.detached(priority: .userInitiated) {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            return try Self.readRegularFilePOSIX(at: url, maxBytes: Self.maxInputFileBytes)
        }.value
        return try await ingestImage(
            data: rawData,
            keepingReferencedIDs: keepingReferencedIDs,
            pinAfterWrite: pinAfterWrite
        )
    }

    nonisolated func ingestImage(
        data rawData: Data,
        keepingReferencedIDs: Set<String>? = nil,
        pinAfterWrite: Bool = false
    ) async throws -> ThumbnailIngestResult {
        guard !rawData.isEmpty else {
            throw ScriptThumbnailError.decodeFailed
        }
        guard rawData.count <= Self.maxInputFileBytes else {
            throw ScriptThumbnailError.fileTooLarge(maxBytes: Self.maxInputFileBytes)
        }
        let processed = try await Task.detached(priority: .userInitiated) { () throws -> (jpegData: Data, width: Int, height: Int, assetID: String) in
            let encoded = try Self.normalizeAndEncodeJPEG(from: rawData)
            let assetID = Self.sha256Hex(encoded.jpegData)
            return (encoded.jpegData, encoded.width, encoded.height, assetID)
        }.value

        return try await commitEncodedThumbnail(
            jpegData: processed.jpegData,
            assetID: processed.assetID,
            width: processed.width,
            height: processed.height,
            keepingReferencedIDs: keepingReferencedIDs,
            pinAfterWrite: pinAfterWrite
        )
    }

    private func commitEncodedThumbnail(
        jpegData: Data,
        assetID: String,
        width: Int,
        height: Int,
        keepingReferencedIDs: Set<String>?,
        pinAfterWrite: Bool
    ) throws -> ThumbnailIngestResult {
        guard let destURL = fileURL(forAssetID: assetID) else {
            throw ScriptThumbnailError.invalidAssetID
        }
        if !FileManager.default.fileExists(atPath: destURL.path) {
            try ensureQuotaBeforeWriting(
                additionalBytes: Int64(jpegData.count),
                keepingReferencedIDs: keepingReferencedIDs
            )
            try Self.writeAtomicPOSIX(
                data: jpegData,
                to: destURL,
                excludeFromBackup: excludeFromBackup
            )
        }
        if pinAfterWrite {
            pinAsset(assetID)
        }
        return ThumbnailIngestResult(
            assetID: assetID,
            byteCount: jpegData.count,
            pixelWidth: width,
            pixelHeight: height
        )
    }

    // MARK: - Remote Verified Ingest (CloudKit `CKAsset`)

    @discardableResult
    nonisolated func storeVerifiedRemoteBytes(
        _ data: Data,
        expectedAssetID: String,
        keepingReferencedIDs: Set<String>? = nil
    ) async throws -> String {
        guard let validID = ScriptPackaging.validatedThumbnailAssetID(expectedAssetID) else {
            throw ScriptThumbnailError.invalidAssetID
        }
        guard !data.isEmpty, data.count <= Self.maxStoredThumbnailBytes else {
            throw ScriptThumbnailError.outputTooLarge(maxBytes: Self.maxStoredThumbnailBytes)
        }
        try await Task.detached(priority: .utility) {
            guard Self.sha256Hex(data) == validID else {
                throw ScriptThumbnailError.hashMismatch
            }
            try Self.verifyStoredJPEGPayload(data)
        }.value
        return try await commitVerifiedRemoteBytes(
            data,
            validID: validID,
            keepingReferencedIDs: keepingReferencedIDs
        )
    }

    private func commitVerifiedRemoteBytes(
        _ data: Data,
        validID: String,
        keepingReferencedIDs: Set<String>?
    ) throws -> String {
        guard let destURL = fileURL(forAssetID: validID) else {
            throw ScriptThumbnailError.invalidAssetID
        }
        if !FileManager.default.fileExists(atPath: destURL.path) {
            try ensureQuotaBeforeWriting(
                additionalBytes: Int64(data.count),
                keepingReferencedIDs: keepingReferencedIDs?.union([validID])
            )
            try Self.writeAtomicPOSIX(
                data: data,
                to: destURL,
                excludeFromBackup: excludeFromBackup
            )
        }
        return validID
    }

    @discardableResult
    nonisolated func storeVerifiedRemoteFile(
        at fileURL: URL,
        expectedAssetID: String,
        keepingReferencedIDs: Set<String>? = nil
    ) async throws -> String {
        guard fileURL.isFileURL else {
            throw ScriptThumbnailError.remoteURLForbidden
        }
        let data = try await Task.detached(priority: .utility) {
            try Self.readRegularFilePOSIX(at: fileURL, maxBytes: Self.maxStoredThumbnailBytes)
        }.value
        return try await storeVerifiedRemoteBytes(
            data,
            expectedAssetID: expectedAssetID,
            keepingReferencedIDs: keepingReferencedIDs
        )
    }

    // MARK: - Two-Tier Display Decoding & Memory Cache (`PERF-1`)

    #if canImport(CoreGraphics) && canImport(ImageIO)
    private func cachedCGImage(forKey key: String, tier: ThumbnailDisplayTier) -> CGImage? {
        let activeCache = (tier == .thumbnail) ? thumbnailCache : previewCache
        return activeCache.object(forKey: key as NSString)?.image
    }

    private func storeCachedCGImage(_ image: CGImage, forKey key: String, tier: ThumbnailDisplayTier) {
        let activeCache = (tier == .thumbnail) ? thumbnailCache : previewCache
        let box = CachedCGImageBox(image: image)
        activeCache.setObject(box, forKey: key as NSString, cost: box.costBytes)
    }

    nonisolated func loadCGImage(forAssetID assetID: String, tier: ThumbnailDisplayTier = .thumbnail) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        guard let validID = ScriptPackaging.validatedThumbnailAssetID(assetID) else { return nil }
        let cacheKey = "\(validID)@\(tier.rawValue)"
        if let cached = await cachedCGImage(forKey: cacheKey, tier: tier) {
            return cached
        }
        guard let url = fileURL(forAssetID: validID) else { return nil }
        let maxPixelSize = tier.rawValue
        let decoded: CGImage? = await Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled,
                  let data = try? Self.readRegularFilePOSIX(at: url, maxBytes: Self.maxStoredThumbnailBytes) else {
                return nil
            }
            return Self.decodeDisplayCGImage(from: data, maxPixelSize: maxPixelSize)
        }.value
        guard let decoded, !Task.isCancelled else { return nil }
        await storeCachedCGImage(decoded, forKey: cacheKey, tier: tier)
        return decoded
    }

    func evictPreviewCache() {
        previewCache.removeAllObjects()
    }

    func evictAllMemoryCaches() {
        thumbnailCache.removeAllObjects()
        previewCache.removeAllObjects()
    }
    #endif

    // MARK: - Event-Driven Reference-Counted Garbage Collection & Disk Quota (`FAIL-1`, `PERF-6`, `PERF-7`)

    func diskUsageSummary() -> (assetCount: Int, totalBytes: Int64) {
        guard FileManager.default.fileExists(atPath: directoryURL.path),
              let contents = try? FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              ) else {
            return (0, 0)
        }
        var count = 0
        var total: Int64 = 0
        for item in contents where item.pathExtension.lowercased() == "jpg" {
            let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            count += 1
            total += Int64(values?.fileSize ?? 0)
        }
        return (count, total)
    }

    /// Reference-counted local orphan cleanup:
    /// - Fast-exits with zero I/O if `Thumbnails/` does not exist (`PERF-6`).
    /// - Never deletes assets in `keeping` (all non-purged scripts including Recently Deleted) or `pinCounts`.
    /// - Immediately deletes unreferenced assets listed in `immediatePurgeIDs` (for NDA permanent purge).
    /// - Deletes other unreferenced `.jpg` files whose modification timestamp is older than `gracePeriodSeconds`.
    /// - Sweeps stale `.thumb.*.tmp` and `dante-thumb-upload/` temp files older than 1 hour.
    @discardableResult
    func pruneUnreferencedAssets(
        keeping referencedIDs: Set<String>,
        immediatePurgeIDs: Set<String> = [],
        gracePeriodSeconds: TimeInterval = ScriptThumbnailStore.defaultGracePeriodSeconds,
        now: Date = Date(),
        sweepStaleTempFiles: Bool = false
    ) -> Set<String> {
        let staleTempCutoff = max(gracePeriodSeconds, 3600)
        if sweepStaleTempFiles {
            Self.sweepStaleTemporaryUploads(olderThan: staleTempCutoff, now: now)
        }
        guard FileManager.default.fileExists(atPath: directoryURL.path) else { return [] }
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: []
        ) else {
            return []
        }

        let protected = referencedIDs.union(pinCounts.keys)
        var removed = Set<String>()

        for item in contents {
            let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }

            let name = item.lastPathComponent
            if name.hasPrefix(".thumb.") && name.hasSuffix(".tmp") {
                if let mtime = values?.contentModificationDate,
                   now.timeIntervalSince(mtime) >= staleTempCutoff {
                    try? FileManager.default.removeItem(at: item)
                }
                continue
            }

            guard item.pathExtension.lowercased() == "jpg" else { continue }
            let stem = item.deletingPathExtension().lastPathComponent
            guard let validID = ScriptPackaging.validatedThumbnailAssetID(stem) else { continue }
            guard !protected.contains(validID) else { continue }

            let isImmediate = immediatePurgeIDs.contains(validID)
            if !isImmediate && gracePeriodSeconds > 0 {
                if let mtime = values?.contentModificationDate,
                   now.timeIntervalSince(mtime) < gracePeriodSeconds {
                    continue
                }
            }
            if (try? FileManager.default.removeItem(at: item)) != nil {
                removed.insert(validID)
                #if canImport(CoreGraphics)
                thumbnailCache.removeObject(forKey: "\(validID)@\(ThumbnailDisplayTier.thumbnail.rawValue)" as NSString)
                previewCache.removeObject(forKey: "\(validID)@\(ThumbnailDisplayTier.preview.rawValue)" as NSString)
                #endif
            }
        }
        return removed
    }

    private nonisolated static func sweepStaleTemporaryUploads(olderThan seconds: TimeInterval, now: Date) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-thumb-upload", isDirectory: true)
        guard FileManager.default.fileExists(atPath: tempDir.path),
              let items = try? FileManager.default.contentsOfDirectory(
                at: tempDir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: []
              ) else {
            return
        }
        for item in items {
            let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }
            if let mtime = values?.contentModificationDate,
               now.timeIntervalSince(mtime) >= seconds {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }

    private func ensureQuotaBeforeWriting(
        additionalBytes: Int64,
        keepingReferencedIDs: Set<String>?
    ) throws {
        var usage = diskUsageSummary()
        if usage.assetCount + 1 > maxStoredAssetsLimit || usage.totalBytes + additionalBytes > maxDiskBytesLimit {
            // Only prune unreferenced assets when the caller explicitly provided the live reference set,
            // preventing accidental bulk eviction if a caller omits `keepingReferencedIDs`.
            if let keepingReferencedIDs {
                _ = pruneUnreferencedAssets(
                    keeping: keepingReferencedIDs,
                    immediatePurgeIDs: [],
                    gracePeriodSeconds: 0
                )
                usage = diskUsageSummary()
            }
        }
        if usage.assetCount + 1 > maxStoredAssetsLimit || usage.totalBytes + additionalBytes > maxDiskBytesLimit {
            throw ScriptThumbnailError.storageQuotaExceeded(maxMB: max(1, Int(maxDiskBytesLimit / (1024 * 1024))))
        }
    }

    // MARK: - ImageIO Normalization & sRGB Flattening (`SEC-2`, `FAIL-4`)

    private nonisolated static func normalizeAndEncodeJPEG(
        from rawData: Data
    ) throws -> (jpegData: Data, width: Int, height: Int) {
        #if canImport(ImageIO) && canImport(CoreGraphics) && canImport(UniformTypeIdentifiers)
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithData(rawData as CFData, sourceOptions as CFDictionary) else {
            throw ScriptThumbnailError.decodeFailed
        }
        guard let detectedType = CGImageSourceGetType(source) as String?,
              allowedImageTypeIdentifiers.contains(detectedType) else {
            throw ScriptThumbnailError.unsupportedImageFormat
        }
        guard CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let widthNumber = props[kCGImagePropertyPixelWidth] as? NSNumber,
              let heightNumber = props[kCGImagePropertyPixelHeight] as? NSNumber else {
            throw ScriptThumbnailError.decodeFailed
        }
        let srcWidth = widthNumber.int64Value
        let srcHeight = heightNumber.int64Value
        guard srcWidth > 0, srcHeight > 0 else {
            throw ScriptThumbnailError.decodeFailed
        }
        guard srcWidth <= maxInputPixelDimension,
              srcHeight <= maxInputPixelDimension,
              srcWidth * srcHeight <= maxInputPixelCount else {
            throw ScriptThumbnailError.imageDimensionsTooLarge(
                maxDimension: Int(maxInputPixelDimension),
                maxMegapixels: Int(maxInputPixelCount / 1_000_000)
            )
        }

        // Force decoding from the primary image (never untrusted embedded EXIF thumbnails) with orientation applied.
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxStoredPixelDimension,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false,
        ]
        guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            throw ScriptThumbnailError.decodeFailed
        }
        let targetWidth = max(1, min(scaled.width, maxStoredPixelDimension))
        let targetHeight = max(1, min(scaled.height, maxStoredPixelDimension))

        // Redraw into a fresh opaque 8-bpc sRGB CGContext to strip 100% of ICC, EXIF, GPS, XMP, IPTC, and PNG chunks.
        guard let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: targetWidth,
                height: targetHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: srgbSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else {
            throw ScriptThumbnailError.decodeFailed
        }
        ctx.setFillColor(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 19.0 / 255.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        ctx.interpolationQuality = .high
        ctx.draw(scaled, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let flattened = ctx.makeImage() else {
            throw ScriptThumbnailError.decodeFailed
        }

        let jpegType = UTType.jpeg.identifier as CFString
        let qualitySteps: [CGFloat] = [0.82, 0.72, 0.60, 0.45]
        for quality in qualitySteps {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, jpegType, 1, nil) else {
                throw ScriptThumbnailError.decodeFailed
            }
            let destProps: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: quality,
                kCGImagePropertyOrientation: 1,
            ]
            CGImageDestinationAddImage(destination, flattened, destProps as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw ScriptThumbnailError.decodeFailed
            }
            let encoded = output as Data
            if encoded.count <= maxStoredThumbnailBytes {
                return (encoded, targetWidth, targetHeight)
            }
        }
        throw ScriptThumbnailError.outputTooLarge(maxBytes: maxStoredThumbnailBytes)
        #else
        throw ScriptThumbnailError.decodeFailed
        #endif
    }

    private nonisolated static func verifyStoredJPEGPayload(_ data: Data) throws {
        #if canImport(ImageIO)
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
              let detectedType = CGImageSourceGetType(source) as String?,
              detectedType == "public.jpeg",
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.int64Value,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.int64Value,
              w > 0, h > 0,
              w <= Int64(maxStoredPixelDimension),
              h <= Int64(maxStoredPixelDimension),
              w * h <= Int64(maxStoredPixelDimension * maxStoredPixelDimension) else {
            throw ScriptThumbnailError.unsupportedImageFormat
        }
        #else
        throw ScriptThumbnailError.decodeFailed
        #endif
    }

    #if canImport(CoreGraphics) && canImport(ImageIO)
    private nonisolated static func decodeDisplayCGImage(from data: Data, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
              let detectedType = CGImageSourceGetType(source) as String?,
              detectedType == "public.jpeg",
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.int64Value,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.int64Value,
              w > 0, h > 0,
              w <= Int64(maxStoredPixelDimension),
              h <= Int64(maxStoredPixelDimension) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
    }
    #endif

    // MARK: - Hardened POSIX File I/O (`SEC-2`, `SEC-5`)

    nonisolated static func readRegularFilePOSIX(at url: URL, maxBytes: Int) throws -> Data {
        #if canImport(Darwin)
        let (fd, openErrno): (Int32, Int32) = url.withUnsafeFileSystemRepresentation { cPath in
            guard let cPath else { return (-1, EINVAL) }
            let opened = Darwin.open(cPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            return (opened, opened < 0 ? errno : 0)
        }
        guard fd >= 0 else {
            switch openErrno {
            case ENOENT:
                throw ScriptThumbnailError.fileNotFound
            case ELOOP, ENOTDIR, EISDIR:
                throw ScriptThumbnailError.nonRegularOrUnsafeFile
            default:
                throw ScriptThumbnailError.nonRegularOrUnsafeFile
            }
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw ScriptThumbnailError.nonRegularOrUnsafeFile
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw ScriptThumbnailError.nonRegularOrUnsafeFile
        }
        if st.st_size > Int64(maxBytes) {
            throw ScriptThumbnailError.fileTooLarge(maxBytes: maxBytes)
        }

        var result = Data()
        result.reserveCapacity(min(maxBytes, max(0, Int(st.st_size))))

        let chunkSize = 65_536
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.read(fd, base, chunkSize)
            }
            if bytesRead > 0 {
                if result.count + bytesRead > maxBytes {
                    throw ScriptThumbnailError.fileTooLarge(maxBytes: maxBytes)
                }
                result.append(contentsOf: buffer[0..<bytesRead])
            } else if bytesRead == 0 {
                break
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN {
                    throw ScriptThumbnailError.nonRegularOrUnsafeFile
                }
                throw ScriptThumbnailError.decodeFailed
            }
        }
        return result
        #else
        let data = try Data(contentsOf: url)
        guard data.count <= maxBytes else {
            throw ScriptThumbnailError.fileTooLarge(maxBytes: maxBytes)
        }
        return data
        #endif
    }

    private nonisolated static func writeAtomicPOSIX(
        data: Data,
        to destinationURL: URL,
        excludeFromBackup: Bool
    ) throws {
        let directory = destinationURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            #if os(iOS)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: directory.path
            )
            #endif
            if excludeFromBackup {
                var dirCopy = directory
                var dirValues = URLResourceValues()
                dirValues.isExcludedFromBackup = true
                try? dirCopy.setResourceValues(dirValues)
            }
        } catch {
            throw ScriptThumbnailError.writeFailed
        }

        #if canImport(Darwin)
        let tempURL = directory.appendingPathComponent(".thumb.\(UUID().uuidString).tmp")
        let fd = tempURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.open(cPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            throw ScriptThumbnailError.writeFailed
        }

        var writeOK = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            let total = rawBuf.count
            while written < total {
                let n = Darwin.write(fd, base.advanced(by: written), total - written)
                if n > 0 {
                    written += n
                } else if n < 0 {
                    if errno == EINTR { continue }
                    writeOK = false
                    break
                } else {
                    writeOK = false
                    break
                }
            }
        }
        if writeOK && Darwin.fsync(fd) != 0 {
            writeOK = false
        }
        Darwin.close(fd)

        guard writeOK else {
            try? FileManager.default.removeItem(at: tempURL)
            throw ScriptThumbnailError.writeFailed
        }

        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: tempURL.path
        )
        #endif

        if excludeFromBackup {
            var mutableTemp = tempURL
            var tempValues = URLResourceValues()
            tempValues.isExcludedFromBackup = true
            try? mutableTemp.setResourceValues(tempValues)
        }

        let renamed = tempURL.withUnsafeFileSystemRepresentation { src -> Bool in
            destinationURL.withUnsafeFileSystemRepresentation { dst -> Bool in
                guard let src, let dst else { return false }
                return Darwin.rename(src, dst) == 0
            }
        }
        guard renamed else {
            try? FileManager.default.removeItem(at: tempURL)
            throw ScriptThumbnailError.writeFailed
        }

        if excludeFromBackup {
            var mutableDest = destinationURL
            var destValues = URLResourceValues()
            destValues.isExcludedFromBackup = true
            try? mutableDest.setResourceValues(destValues)
        }
        #else
        do {
            try data.write(to: destinationURL, options: .atomic)
        } catch {
            throw ScriptThumbnailError.writeFailed
        }
        #endif
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
        #else
        return String(repeating: "0", count: 64)
        #endif
    }
}
