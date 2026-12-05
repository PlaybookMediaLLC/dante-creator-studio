//
//  ScriptPackagingTests.swift
//  TextreamTests
//
//  Comprehensive verification suite for Issue #44 (Attached Title & Thumbnail Scratchpad):
//  - AC-1: Working titles (1...10), chosen title, 70-char YouTube warning, grapheme+UTF-8 capping,
//    Core Viewer Promise sanitization, title promotion, snapshot parity, zero impact on metrics/matcher/exports
//  - AC-3: Hardened ScriptThumbnailStore (ImageIO EXIF/GPS/ICC strip, 1280px/512KB normalization,
//    corrupt/disguised/SVG/symlink/traversal/hash-mismatch/quota defenses, 2-tier NSCache, pinning, GC)
//  - CloudKit CKRecord/CKAsset mappers, 16 KiB cap, purge clearing, upload-before-scripts, lazy foreground
//    hydration, live-session deferral, APNs budget safety, pendingCloudThumbnailDeletes, account reset
//  - LAN StudioRemotePayloadValidator overflow sentinel (>10 titles), byte limits, hex64 rejection, budget parity
//  - ScriptLibraryStore CRUD, generation-guarded async attach, soft-delete/restore, duplicate/variant sharing,
//    permanent purge cleanup, undo-safe remote merges, linked-file preservation, and packaging search
//

import CloudKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Textream

final class ScriptPackagingTests: XCTestCase {

    // MARK: - Programmatic Image Fixtures (Zero Binary Assets Checked Into Git)

    private func makeTestPNGData(
        width: Int,
        height: Int,
        red: CGFloat = 0.25,
        green: CGFloat = 0.45,
        blue: CGFloat = 0.85,
        alpha: CGFloat = 1.0
    ) throws -> Data {
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmapInfo = alpha < 1.0
            ? CGImageAlphaInfo.premultipliedLast.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: red, green: green, blue: blue, alpha: alpha)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: 0.95, green: 0.82, blue: 0.2, alpha: 1.0)
        ctx.fill(CGRect(x: width / 6, y: height / 4, width: width / 2, height: height / 3))
        let image = try XCTUnwrap(ctx.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func makeTestJPEGWithEXIFAndGPS(width: Int = 640, height: Int = 360) throws -> Data {
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.15, green: 0.65, blue: 0.55, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.85,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifUserComment: "SECRET-SHOOT-LOCATION-METADATA",
                kCGImagePropertyExifLensModel: "Secret Lens 35mm",
            ],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 37.7749,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 122.4194,
                kCGImagePropertyGPSLongitudeRef: "W",
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "PrivateCamera",
            ],
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func makeIsolatedTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-packaging-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. Domain Model & Sanitization (`AC-1`)

    func testWorkingTitleSanitizationYouTubeLimitAndSelectionAdjustment() {
        // Exact 70 vs 71 character YouTube warning threshold
        let exact70 = String(repeating: "a", count: 70)
        let over71 = String(repeating: "a", count: 71)
        XCTAssertFalse(ScriptPackaging.exceedsYouTubeRecommendedLength(exact70))
        XCTAssertTrue(ScriptPackaging.exceedsYouTubeRecommendedLength(over71))

        // Control chars, newlines, U+2028/U+2029, and bidi overrides are stripped cleanly
        let dirtyTitle = "  How I Built\nMy \u{202E}Studio\u{0007}\tRig\u{2028}Today  "
        XCTAssertEqual(ScriptPackaging.sanitizeWorkingTitle(dirtyTitle), "How I Built My Studio Rig Today")
        // Live typing mode (`trimOuterWhitespace: false`) preserves trailing spaces between words
        XCTAssertEqual(ScriptPackaging.sanitizeWorkingTitle("How to ", trimOuterWhitespace: false), "How to ")
        XCTAssertEqual(ScriptPackaging.sanitizeViewerPromise("Pay off ", trimOuterWhitespace: false), "Pay off ")

        // Grapheme-safe + 512 UTF-8 byte cap with 4-byte emoji
        let emojiStorm = String(repeating: "🎬", count: 180) // 180 chars, 720 UTF-8 bytes
        let cappedEmoji = ScriptPackaging.sanitizeWorkingTitle(emojiStorm)
        XCTAssertLessThanOrEqual(cappedEmoji.utf8.count, ScriptPackaging.maxWorkingTitleUTF8Bytes)
        XCTAssertEqual(cappedEmoji.count, 128) // 128 * 4 = 512 bytes cleanly without splitting scalars

        // Core Viewer Promise 280-char / 1024-byte cap + newline stripping
        let longPromise = String(repeating: "Promise! ", count: 50)
        let cappedPromise = ScriptPackaging.sanitizeViewerPromise(longPromise)
        XCTAssertLessThanOrEqual(cappedPromise.count, ScriptPackaging.maxViewerPromiseCharacters)
        XCTAssertLessThanOrEqual(cappedPromise.utf8.count, ScriptPackaging.maxViewerPromiseUTF8Bytes)

        // Up to 10 titles max + chosen index adjustment on deletion
        var pkg = ScriptPackaging(
            workingTitles: ["First", "Second", "Third"],
            selectedWorkingTitleIndex: 2,
            viewerPromise: "Pay off the click in 10 seconds"
        )
        XCTAssertEqual(pkg.chosenWorkingTitle, "Third")
        pkg = pkg.removingWorkingTitle(at: 1)
        XCTAssertEqual(pkg.workingTitles, ["First", "Third"])
        XCTAssertEqual(pkg.selectedWorkingTitleIndex, 1)
        XCTAssertEqual(pkg.chosenWorkingTitle, "Third")

        // Empty packaging normalizes to nil (`PERF-8`)
        let empty = ScriptPackaging(workingTitles: ["   ", "\n"], selectedWorkingTitleIndex: 0, viewerPromise: "  ", thumbnailAssetID: nil)
        XCTAssertTrue(empty.isCompletelyEmpty)
        XCTAssertNil(empty.normalizedOrNil())
    }

    func testThumbnailAssetIDValidationRejectsMalformedAndTraversalStrings() {
        let validHex = String(repeating: "a1b2c3d4", count: 8)
        XCTAssertEqual(ScriptPackaging.validatedThumbnailAssetID(validHex), validHex)

        // Uppercase rejected (strict lowercase 64-char hex)
        XCTAssertNil(ScriptPackaging.validatedThumbnailAssetID(validHex.uppercased()))
        // Wrong length
        XCTAssertNil(ScriptPackaging.validatedThumbnailAssetID(String(validHex.prefix(63))))
        XCTAssertNil(ScriptPackaging.validatedThumbnailAssetID(validHex + "a"))
        // Path traversal / non-hex
        XCTAssertNil(ScriptPackaging.validatedThumbnailAssetID("../" + String(validHex.prefix(61))))
        XCTAssertNil(ScriptPackaging.validatedThumbnailAssetID(String(repeating: "g", count: 64)))
        XCTAssertNil(ScriptPackaging.validatedThumbnailAssetID(""))
    }

    // MARK: - 2. Schema, Legacy Decode, Tie-Breaker & Zero Downstream Impact (`AC-3`, `COR-1`)

    func testLegacyDecodeZeroBloatEncodeAndPostHookTieBreakerOrder() throws {
        // Legacy pre-#44 JSON without `packaging` decodes cleanly with `packaging == nil`
        let baseDate = Date(timeIntervalSince1970: 1_770_000_000)
        let unpackaged = DanteScript(
            id: UUID(),
            title: "Legacy Script",
            pages: ["Opening line here."],
            presetID: .youtubeStudio,
            targetWPM: 150,
            isPinned: false,
            createdAt: baseDate,
            updatedAt: baseDate,
            hookVariants: ["Hook A"],
            activeHookVariantIndex: 0
        )
        let encodedUnpackaged = try ScriptLibraryJSONCodec.makeEncoder().encode(unpackaged)
        let rawJSON = try XCTUnwrap(String(data: encodedUnpackaged, encoding: .utf8))
        XCTAssertFalse(rawJSON.contains("\"packaging\""), "Empty/nil packaging must omit JSON key (`PERF-8`)")

        let decodedLegacy = try ScriptLibraryJSONCodec.makeDecoder().decode(DanteScript.self, from: encodedUnpackaged)
        XCTAssertNil(decodedLegacy.packaging)

        // Fingerprint and canonicalTieBreakerKey stay byte-for-byte identical when packaging is empty vs nil
        let withEmptyPackaging = DanteScript(
            id: unpackaged.id,
            title: unpackaged.title,
            pages: unpackaged.pages,
            presetID: unpackaged.presetID,
            targetWPM: unpackaged.targetWPM,
            isPinned: unpackaged.isPinned,
            createdAt: unpackaged.createdAt,
            updatedAt: unpackaged.updatedAt,
            hookVariants: unpackaged.hookVariants,
            activeHookVariantIndex: unpackaged.activeHookVariantIndex,
            packaging: ScriptPackaging(workingTitles: ["  "], viewerPromise: "  ", thumbnailAssetID: nil)
        )
        XCTAssertEqual(unpackaged.canonicalTieBreakerKey, withEmptyPackaging.canonicalTieBreakerKey)
        XCTAssertEqual(SyncedScriptFingerprint(script: unpackaged), SyncedScriptFingerprint(script: withEmptyPackaging))
        XCTAssertTrue(unpackaged.isSyncEquivalent(to: withEmptyPackaging))

        // COR-1: Equal-timestamp v1.16 hooked copy NEVER wins against v1.17 packaged copy!
        let packaged = DanteScript(
            id: unpackaged.id,
            title: unpackaged.title,
            pages: unpackaged.pages,
            presetID: unpackaged.presetID,
            targetWPM: unpackaged.targetWPM,
            isPinned: unpackaged.isPinned,
            createdAt: unpackaged.createdAt,
            updatedAt: unpackaged.updatedAt,
            hookVariants: unpackaged.hookVariants,
            activeHookVariantIndex: unpackaged.activeHookVariantIndex,
            packaging: ScriptPackaging(
                workingTitles: ["Why 90% of Studio Audio Fails"],
                selectedWorkingTitleIndex: 0,
                viewerPromise: "Fix room echo in 30 seconds"
            )
        )
        XCTAssertGreaterThan(packaged.canonicalTieBreakerKey, unpackaged.canonicalTieBreakerKey)
        let mergedAB = DanteScript.merge(local: [unpackaged], remote: [packaged])
        let mergedBA = DanteScript.merge(local: [packaged], remote: [unpackaged])
        XCTAssertEqual(mergedAB, mergedBA, "DanteScript.merge must be commutative")
        XCTAssertEqual(mergedAB.first?.normalizedPackaging, packaged.normalizedPackaging)

        // Zero impact on ScriptMetrics, PromptMatcher, and TakeExporters
        let metricsPlain = ScriptMetrics.measure(pages: unpackaged.pages, wordsPerMinute: unpackaged.targetWPM)
        let metricsPackaged = ScriptMetrics.measure(pages: packaged.pages, wordsPerMinute: packaged.targetWPM)
        XCTAssertEqual(metricsPlain, metricsPackaged)

        var matcher = PromptMatcher(source: PromptScript(packaged.combinedText))
        let matchIdx = matcher.match(transcript: "opening line here")
        XCTAssertGreaterThan(matchIdx, 0)

        let takeRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: packaged.title,
            createdAt: baseDate,
            durationSeconds: 3.0,
            targetWPM: packaged.targetWPM,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Opening", startSeconds: 0.0, endSeconds: 0.8, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "line", startSeconds: 0.8, endSeconds: 1.5, passIndex: 0),
                WordTimingSample(wordIndex: 2, text: "here.", startSeconds: 1.5, endSeconds: 2.4, passIndex: 0),
            ],
            markers: [],
            scriptID: packaged.id
        )
        let srt = CaptionExporter.exportSRT(from: takeRecord)
        let vtt = CaptionExporter.exportVTT(from: takeRecord)
        XCTAssertFalse(srt.contains("Why 90% of Studio Audio Fails"))
        XCTAssertFalse(srt.contains("Fix room echo"))
        XCTAssertFalse(vtt.contains("Why 90% of Studio Audio Fails"))
        XCTAssertFalse(vtt.contains("Fix room echo"))
    }

    // MARK: - 3. Hardened ScriptThumbnailStore (ImageIO Security, EXIF Strip, Cache, Quota, GC)

    func testThumbnailStoreNormalizesStripsEXIFAndEnforcesSecurityDefenses() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let store = ScriptThumbnailStore(directoryURL: rootDir.appendingPathComponent("Thumbnails", isDirectory: true))

        // 1. EXIF + GPS + TIFF stripped completely from JPEG input
        let exifJPEG = try makeTestJPEGWithEXIFAndGPS(width: 1920, height: 1080)
        let exifResult = try await store.ingestImage(data: exifJPEG)
        XCTAssertEqual(exifResult.assetID.count, 64)
        XCTAssertLessThanOrEqual(exifResult.pixelWidth, ScriptThumbnailStore.maxStoredPixelDimension)
        XCTAssertLessThanOrEqual(exifResult.byteCount, ScriptThumbnailStore.maxStoredThumbnailBytes)

        let rawStoredData = await store.storedData(forAssetID: exifResult.assetID)
        let storedData = try XCTUnwrap(rawStoredData)
        XCTAssertEqual(ScriptThumbnailStore.sha256Hex(storedData), exifResult.assetID)
        let storedSource = try XCTUnwrap(CGImageSourceCreateWithData(storedData as CFData, nil))
        let storedProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(storedSource, 0, nil) as? [CFString: Any])
        XCTAssertNil(storedProps[kCGImagePropertyGPSDictionary], "GPS metadata must be stripped (`SEC-2`)")
        let exifDict = storedProps[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertNil(exifDict?[kCGImagePropertyExifUserComment], "EXIF user comments must be stripped (`SEC-2`)")
        XCTAssertNil(exifDict?[kCGImagePropertyExifLensModel], "EXIF lens model must be stripped (`SEC-2`)")
        let storedASCII = String(decoding: storedData, as: UTF8.self)
        XCTAssertFalse(storedASCII.contains("SECRET-SHOOT-LOCATION-METADATA"))
        XCTAssertFalse(storedASCII.contains("PrivateCamera"))

        // 2. Oversized 3000x2000 PNG with alpha flattens and downscales <= 1280px & <= 512 KB
        let bigPNG = try makeTestPNGData(width: 3000, height: 2000, alpha: 0.5)
        let bigResult = try await store.ingestImage(data: bigPNG)
        XCTAssertEqual(bigResult.pixelWidth, 1280)
        XCTAssertLessThanOrEqual(bigResult.pixelHeight, 1280)
        XCTAssertLessThanOrEqual(bigResult.byteCount, ScriptThumbnailStore.maxStoredThumbnailBytes)

        // 3. Deterministic content addressing (re-ingesting identical bytes returns identical assetID)
        let repeatResult = try await store.ingestImage(data: bigPNG)
        XCTAssertEqual(repeatResult.assetID, bigResult.assetID)

        // 4. Reject corrupt, 0-byte, disguised .txt-as-.png, SVG, remote URL, symlink, directory, and hash mismatch
        do {
            _ = try await store.ingestImage(data: Data())
            XCTFail("Empty data should fail")
        } catch let error as ScriptThumbnailError {
            XCTAssertEqual(error, .decodeFailed)
        }

        let fakePNGURL = rootDir.appendingPathComponent("disguised.png")
        try Data("not really a png file".utf8).write(to: fakePNGURL)
        do {
            _ = try await store.ingestImage(fromFileURL: fakePNGURL)
            XCTFail("Disguised text file should fail")
        } catch let error as ScriptThumbnailError {
            XCTAssertTrue(error == .unsupportedImageFormat || error == .decodeFailed)
        }

        let svgBytes = Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"100\"></svg>".utf8)
        do {
            _ = try await store.ingestImage(data: svgBytes)
            XCTFail("SVG payload must be rejected")
        } catch let error as ScriptThumbnailError {
            XCTAssertTrue(error == .unsupportedImageFormat || error == .decodeFailed)
        }

        let remoteURL = try XCTUnwrap(URL(string: "https://example.com/thumb.png"))
        do {
            _ = try await store.ingestImage(fromFileURL: remoteURL)
            XCTFail("Remote URL must be rejected")
        } catch let error as ScriptThumbnailError {
            XCTAssertEqual(error, .remoteURLForbidden)
        }

        let realPNGURL = rootDir.appendingPathComponent("real.png")
        try makeTestPNGData(width: 320, height: 180).write(to: realPNGURL)
        let symlinkURL = rootDir.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: realPNGURL)
        do {
            _ = try await store.ingestImage(fromFileURL: symlinkURL)
            XCTFail("Symlink must be rejected by O_NOFOLLOW (`SEC-2`)")
        } catch let error as ScriptThumbnailError {
            XCTAssertEqual(error, .nonRegularOrUnsafeFile)
        }

        do {
            _ = try await store.ingestImage(fromFileURL: rootDir)
            XCTFail("Directory must be rejected by S_IFREG")
        } catch let error as ScriptThumbnailError {
            XCTAssertEqual(error, .nonRegularOrUnsafeFile)
        }

        do {
            let wrongHash = String(repeating: "0", count: 64)
            _ = try await store.storeVerifiedRemoteBytes(storedData, expectedAssetID: wrongHash)
            XCTFail("Hash mismatch must be rejected")
        } catch let error as ScriptThumbnailError {
            XCTAssertEqual(error, .hashMismatch)
        }

        // 5. Two-tier decoded CGImage cache + eviction
        let loadedThumbCG = await store.loadCGImage(forAssetID: exifResult.assetID, tier: .thumbnail)
        let thumbCG = try XCTUnwrap(loadedThumbCG)
        XCTAssertLessThanOrEqual(max(thumbCG.width, thumbCG.height), ThumbnailDisplayTier.thumbnail.rawValue)
        let loadedPreviewCG = await store.loadCGImage(forAssetID: exifResult.assetID, tier: .preview)
        let previewCG = try XCTUnwrap(loadedPreviewCG)
        XCTAssertLessThanOrEqual(max(previewCG.width, previewCG.height), ThumbnailDisplayTier.preview.rawValue)
        await store.evictPreviewCache()
        await store.evictAllMemoryCaches()

        // 6. Pinning prevents GC from deleting in-flight asset
        await store.pinAsset(bigResult.assetID)
        let removedWhilePinned = await store.pruneUnreferencedAssets(
            keeping: [exifResult.assetID],
            immediatePurgeIDs: [bigResult.assetID],
            gracePeriodSeconds: 0
        )
        XCTAssertFalse(removedWhilePinned.contains(bigResult.assetID))
        let hasBigWhilePinned = await store.hasAsset(bigResult.assetID)
        XCTAssertTrue(hasBigWhilePinned)

        await store.unpinAsset(bigResult.assetID)
        let removedAfterUnpin = await store.pruneUnreferencedAssets(
            keeping: [exifResult.assetID],
            immediatePurgeIDs: [bigResult.assetID],
            gracePeriodSeconds: 0
        )
        XCTAssertTrue(removedAfterUnpin.contains(bigResult.assetID))
        let hasBigAfterUnpin = await store.hasAsset(bigResult.assetID)
        XCTAssertFalse(hasBigAfterUnpin)
    }

    // MARK: - 4. CloudKit CKRecord/CKAsset Mappers & Coordinator Orchestration (`AC-3`)

    @MainActor
    func testCloudKitScriptAndThumbnailRecordMappersAndPurgeClearing() throws {
        let tempDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let validHash = String(repeating: "abcdef01", count: 8)
        let scriptID = UUID()
        let script = DanteScript(
            id: scriptID,
            title: "CK Packaging Test",
            pages: ["Body line"],
            packaging: ScriptPackaging(
                workingTitles: ["Title 1", "Title 2"],
                selectedWorkingTitleIndex: 1,
                viewerPromise: "Hook them immediately",
                thumbnailAssetID: validHash
            )
        )

        let recordID = CKRecord.ID(recordName: scriptID.uuidString)
        let record = CKRecord(recordType: "DanteScriptRecord", recordID: recordID)
        CloudKitScriptSyncTransport.applyFields(from: script, onto: record)
        XCTAssertNotNil(record["packagingJSON"] as? String)

        let roundTripped = try XCTUnwrap(CloudKitScriptSyncTransport.script(from: record))
        XCTAssertEqual(roundTripped.normalizedPackaging, script.normalizedPackaging)

        // Purge tombstone explicitly clears `packagingJSON = nil` (`SEC-7`)
        let purged = DanteScript(
            id: scriptID,
            title: "",
            pages: [""],
            deletedAt: Date(),
            purgedAt: Date(),
            packaging: script.packaging
        )
        CloudKitScriptSyncTransport.applyFields(from: purged, onto: record)
        XCTAssertNil(record["packagingJSON"], "Purged tombstone must scrub packagingJSON on CloudKit")

        // Oversized >16 KiB valid packagingJSON on a fresh non-purged record is rejected cleanly (`SEC-7`)
        let oversizedRecord = CKRecord(recordType: "DanteScriptRecord", recordID: CKRecord.ID(recordName: UUID().uuidString))
        oversizedRecord["title"] = "Oversized Packaging" as CKRecordValue
        oversizedRecord["pagesJSON"] = "[\"Body\"]" as CKRecordValue
        let padding = String(repeating: " ", count: ScriptPackaging.maxCloudKitPackagingJSONBytes + 128)
        let oversizedValidJSON = "{\"workingTitles\":[\"Valid\"],\"selectedWorkingTitleIndex\":0,\"viewerPromise\":\"OK\"\(padding)}"
        XCTAssertGreaterThan(oversizedValidJSON.utf8.count, ScriptPackaging.maxCloudKitPackagingJSONBytes)
        oversizedRecord["packagingJSON"] = oversizedValidJSON as CKRecordValue
        let oversizedDecoded = try XCTUnwrap(CloudKitScriptSyncTransport.script(from: oversizedRecord))
        XCTAssertNil(oversizedDecoded.packaging)

        // DanteThumbnailRecord CKAsset round-trip & SHA mismatch guard
        let fileURL = tempDir.appendingPathComponent("\(validHash).jpg")
        try makeTestPNGData(width: 160, height: 90).write(to: fileURL)
        let thumbRecord = try XCTUnwrap(CloudKitScriptSyncTransport.makeThumbnailRecord(
            assetID: validHash,
            fileURL: fileURL,
            byteCount: 1024
        ))
        XCTAssertEqual(thumbRecord.recordID.zoneID, CloudKitScriptSyncTransport.thumbnailsZoneID)
        let parsedMeta = try XCTUnwrap(CloudKitScriptSyncTransport.thumbnailAssetMetadata(from: thumbRecord))
        XCTAssertEqual(parsedMeta.assetID, validHash)
        XCTAssertEqual(parsedMeta.byteCount, 1024)

        thumbRecord["sha256"] = String(repeating: "0", count: 64) as CKRecordValue
        XCTAssertNil(CloudKitScriptSyncTransport.thumbnailAssetMetadata(from: thumbRecord))
    }

    @MainActor
    func testSyncCoordinatorUploadsBeforeScriptsHydratesLazilyAndRespectsLiveSessionAndOrphanDeletes() async throws {
        let dirA = try makeIsolatedTempDirectory()
        let dirB = try makeIsolatedTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let storeA = ScriptThumbnailStore(directoryURL: dirA.appendingPathComponent("Thumbnails", isDirectory: true))
        let storeB = ScriptThumbnailStore(directoryURL: dirB.appendingPathComponent("Thumbnails", isDirectory: true))
        let ingested = try await storeA.ingestImage(data: makeTestPNGData(width: 640, height: 360))

        let transport = InMemoryScriptSyncTransport(available: true)
        var sawThumbnailInCloudWhenScriptPushed = false
        transport.onBeforePush = {
            sawThumbnailInCloudWhenScriptPushed = (transport.storedThumbnail(assetID: ingested.assetID) != nil)
        }

        let suiteA = "dante.test.syncA.\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        defer { defaultsA.removePersistentDomain(forName: suiteA) }

        let coordA = ScriptSyncCoordinator(
            transport: transport,
            baselineDefaults: defaultsA,
            thumbnailStore: storeA
        )

        let script = DanteScript(
            title: "Launch Episode",
            pages: ["Welcome back!"],
            packaging: ScriptPackaging(
                workingTitles: ["Launch Episode — Working Title"],
                selectedWorkingTitleIndex: 0,
                viewerPromise: "Show the finished rig in 10s",
                thumbnailAssetID: ingested.assetID
            )
        )

        _ = await coordA.synchronize(localScripts: [script], enabled: true)
        XCTAssertTrue(sawThumbnailInCloudWhenScriptPushed, "Thumbnail MUST upload before script push (`COR-3`)")
        XCTAssertNotNil(transport.storedThumbnail(assetID: ingested.assetID))

        // Device B: APNs pullRemoteChanges does NOT download thumbnail binaries (`PERF-2`)
        let suiteB = "dante.test.syncB.\(UUID().uuidString)"
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        defer { defaultsB.removePersistentDomain(forName: suiteB) }

        let coordB = ScriptSyncCoordinator(
            transport: transport,
            baselineDefaults: defaultsB,
            thumbnailStore: storeB
        )
        let bgPull = await coordB.pullRemoteChanges(snapshotProvider: { [] }, enabled: true)
        XCTAssertEqual(bgPull.scripts.first?.normalizedPackaging?.thumbnailAssetID, ingested.assetID)
        let hasAfterBGPull = await storeB.hasAsset(ingested.assetID)
        XCTAssertFalse(hasAfterBGPull, "APNs silent push must skip bulk thumbnail downloads")

        // Device B: live prompter session defers foreground thumbnail downloads (`PERF-4`)
        var isLive = true
        coordB.isLiveSessionActiveProvider = { isLive }
        _ = await coordB.synchronize(localScripts: bgPull.scripts, enabled: true)
        let hasDuringLive = await storeB.hasAsset(ingested.assetID)
        XCTAssertFalse(hasDuringLive, "Active prompter must defer thumbnail fetch")

        // Device B: once idle, foreground sync hydrates thumbnail and fires `onThumbnailsHydrated`
        isLive = false
        var hydratedSets: [Set<String>] = []
        coordB.onThumbnailsHydrated = { hydratedSets.append($0) }
        _ = await coordB.synchronize(localScripts: bgPull.scripts, enabled: true)
        let hasAfterHydrate = await storeB.hasAsset(ingested.assetID)
        XCTAssertTrue(hasAfterHydrate)
        XCTAssertEqual(hydratedSets.last, [ingested.assetID])

        // Reference-verified orphan deletion: while still referenced, queued delete is suppressed;
        // once scrubbed script pushes, orphan is deleted from CloudKit (`SEC-3`, `FAIL-1`)
        coordA.enqueueCloudThumbnailDeletes([ingested.assetID])
        _ = await coordA.synchronize(localScripts: [script], enabled: true)
        XCTAssertNotNil(transport.storedThumbnail(assetID: ingested.assetID), "Referenced thumbnail must not be deleted")

        let scrubbed = DanteScript(
            id: script.id,
            title: "",
            pages: [""],
            createdAt: script.createdAt,
            updatedAt: Date().addingTimeInterval(60),
            deletedAt: Date().addingTimeInterval(60),
            purgedAt: Date().addingTimeInterval(60),
            packaging: nil
        )
        coordA.enqueueCloudThumbnailDeletes([ingested.assetID])
        _ = await coordA.synchronize(localScripts: [scrubbed], enabled: true)
        XCTAssertNil(transport.storedThumbnail(assetID: ingested.assetID), "Unreferenced purged thumbnail must be deleted from CloudKit")
        XCTAssertTrue(coordA.pendingCloudThumbnailDeleteIDsSnapshot.isEmpty)

        // Account change wipes pendingCloudThumbnailDeletes (`FAIL-5`)
        coordA.enqueueCloudThumbnailDeletes([String(repeating: "f", count: 64)])
        XCTAssertFalse(coordA.pendingCloudThumbnailDeleteIDsSnapshot.isEmpty)
        await coordA.handleAccountChanged()
        XCTAssertTrue(coordA.pendingCloudThumbnailDeleteIDsSnapshot.isEmpty)
    }

    // MARK: - 5. LAN StudioRemotePayloadValidator Bounds & Overflow Sentinel (`COR-2`, `API-3`)

    func testLANPayloadValidatorEnforcesPackagingBoundsSentinelAndByteBudget() throws {
        let validHash = String(repeating: "1234abcd", count: 8)
        let validScript = DanteScript(
            title: "LAN Script",
            pages: ["Body"],
            packaging: ScriptPackaging(
                workingTitles: ["Variant A", "Variant B"],
                selectedWorkingTitleIndex: 1,
                viewerPromise: "Fast hook payoff",
                thumbnailAssetID: validHash
            )
        )
        let encoder = StudioRemoteCodec.makeEncoder()
        let decoder = StudioRemoteCodec.makeDecoder()

        let payloadData = try encoder.encode([validScript])
        let decodedScripts = try decoder.decode([DanteScript].self, from: payloadData)
        let validated = try StudioRemotePayloadValidator.validateSyncScripts(decodedScripts).get()
        XCTAssertEqual(validated.first?.normalizedPackaging, validScript.normalizedPackaging)

        // > 10 working titles must be REJECTED via overflow sentinel (`COR-2`)
        let elevenTitlesJSON = """
        [{
          "id": "\(UUID().uuidString)",
          "title": "Overflow",
          "pages": ["Body"],
          "targetWPM": 150,
          "isPinned": false,
          "createdAt": "2026-02-01T00:00:00Z",
          "updatedAt": "2026-02-01T00:00:00Z",
          "tags": [],
          "pageTitles": [],
          "packaging": {
            "workingTitles": ["1","2","3","4","5","6","7","8","9","10","11"],
            "selectedWorkingTitleIndex": 0,
            "viewerPromise": "Promise"
          }
        }]
        """
        let decodedOverflow = try decoder.decode([DanteScript].self, from: Data(elevenTitlesJSON.utf8))
        XCTAssertThrowsError(try StudioRemotePayloadValidator.validateSyncScripts(decodedOverflow).get())

        // Invalid hex64 thumbnailAssetID must be REJECTED
        let badHashJSON = """
        [{
          "id": "\(UUID().uuidString)",
          "title": "BadHash",
          "pages": ["Body"],
          "targetWPM": 150,
          "isPinned": false,
          "createdAt": "2026-02-01T00:00:00Z",
          "updatedAt": "2026-02-01T00:00:00Z",
          "tags": [],
          "pageTitles": [],
          "packaging": {
            "workingTitles": ["Good Title"],
            "selectedWorkingTitleIndex": 0,
            "viewerPromise": "",
            "thumbnailAssetID": "../etc/passwd"
          }
        }]
        """
        let decodedBadHash = try decoder.decode([DanteScript].self, from: Data(badHashJSON.utf8))
        XCTAssertThrowsError(try StudioRemotePayloadValidator.validateSyncScripts(decodedBadHash).get())

        // Oversized working title (>512 UTF-8 bytes) must be REJECTED
        let hugeTitle = String(repeating: "A", count: 520)
        let hugeTitleJSON = """
        [{
          "id": "\(UUID().uuidString)",
          "title": "HugeTitle",
          "pages": ["Body"],
          "targetWPM": 150,
          "isPinned": false,
          "createdAt": "2026-02-01T00:00:00Z",
          "updatedAt": "2026-02-01T00:00:00Z",
          "tags": [],
          "pageTitles": [],
          "packaging": {
            "workingTitles": ["\(hugeTitle)"],
            "selectedWorkingTitleIndex": 0,
            "viewerPromise": ""
          }
        }]
        """
        let decodedHugeTitle = try decoder.decode([DanteScript].self, from: Data(hugeTitleJSON.utf8))
        XCTAssertThrowsError(try StudioRemotePayloadValidator.validateSyncScripts(decodedHugeTitle).get())

        // remainingSnippetByteBudget accounts for packaging bytes (`API-3`) once combined script bytes
        // exceed `maxSyncBatchBytes - maxSyncSnippetsBatchBytes` (6 MB - 2 MB = 4 MB).
        let fillerPage = String(repeating: "a", count: 500_000)
        let fillers = (0..<9).map { index in
            DanteScript(title: "Filler \(index)", pages: [fillerPage])
        }
        let unpackaged = DanteScript(id: validScript.id, title: validScript.title, pages: validScript.pages)
        let budgetPlain = StudioRemotePayloadValidator.remainingSnippetByteBudget(forScripts: fillers + [unpackaged])
        let budgetPackaged = StudioRemotePayloadValidator.remainingSnippetByteBudget(forScripts: fillers + [validScript])
        XCTAssertLessThan(budgetPackaged, budgetPlain)
        XCTAssertEqual(budgetPlain - budgetPackaged, validScript.normalizedPackaging?.estimatedUTF8Bytes)
    }

    // MARK: - 6. ScriptLibraryStore Lifecycle, GC, Undo Safety & Search (`AC-1`, `AC-3`)

    @MainActor
    func testScriptLibraryStorePackagingLifecycleDuplicateRestorePurgeAndUndoSafety() async throws {
        let tempDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let libraryURL = tempDir.appendingPathComponent("scripts.json")
        let thumbStore = ScriptThumbnailStore(directoryURL: tempDir.appendingPathComponent("Thumbnails", isDirectory: true))
        let transport = InMemoryScriptSyncTransport(available: true)
        let coordinator = ScriptSyncCoordinator(transport: transport, thumbnailStore: thumbStore)
        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: libraryURL),
            syncCoordinator: coordinator,
            notifyService: false,
            iCloudSyncEnabledProvider: { true },
            thumbnailStore: thumbStore
        )

        let script = store.createScript(title: "Original Draft", pages: ["Hello studio audience."])
        XCTAssertTrue(store.updateActivePackaging(
            ScriptPackaging(
                workingTitles: ["My Killer YouTube Title", "Backup Angle"],
                selectedWorkingTitleIndex: 0,
                viewerPromise: "Reveal the secret lens within 15 seconds"
            ),
            immediateDiskWrite: true
        ))

        // Search finds script by working title AND by viewer promise
        XCTAssertTrue(ScriptLibraryPersistence.filtered(store.scripts, query: "Killer YouTube").contains(where: { $0.id == script.id }))
        XCTAssertTrue(ScriptLibraryPersistence.filtered(store.scripts, query: "secret lens").contains(where: { $0.id == script.id }))

        // Promote working title preserves workingTitles intact
        XCTAssertTrue(store.promoteWorkingTitleToScriptTitle("My Killer YouTube Title"))
        XCTAssertEqual(store.activeScript?.title, "My Killer YouTube Title")
        XCTAssertEqual(store.activeScript?.normalizedPackaging?.workingTitles.count, 2)

        // Attach thumbnail
        let ingest = try await store.attachThumbnail(data: makeTestPNGData(width: 640, height: 360))
        XCTAssertEqual(store.activeScript?.normalizedPackaging?.thumbnailAssetID, ingest.assetID)
        let hasAfterAttach = await thumbStore.hasAsset(ingest.assetID)
        XCTAssertTrue(hasAfterAttach)

        // Linked external file update preserves packaging verbatim!
        store.applyExternalLinkedFileUpdateInternal(
            scriptID: script.id,
            pages: ["Updated markdown body from Obsidian."],
            pageTitles: nil
        )
        XCTAssertEqual(store.activeScript?.normalizedPackaging?.thumbnailAssetID, ingest.assetID)
        XCTAssertEqual(store.activeScript?.normalizedPackaging?.viewerPromise, "Reveal the secret lens within 15 seconds")

        // Duplicate & language variant share content-addressed hash
        let copy = try XCTUnwrap(store.duplicateScript(id: script.id))
        XCTAssertEqual(copy.normalizedPackaging?.thumbnailAssetID, ingest.assetID)

        let variantOutcome = store.createLanguageVariant(from: script.id, localeIdentifier: "fr-FR")
        if case .created(let variant, _) = variantOutcome {
            XCTAssertEqual(variant.normalizedPackaging?.thumbnailAssetID, ingest.assetID)
            store.deleteScript(id: variant.id)
            store.permanentlyDeleteScript(id: variant.id)
            try? await Task.sleep(for: .milliseconds(80))
            let hasAfterVariantPurge = await thumbStore.hasAsset(ingest.assetID)
            XCTAssertTrue(hasAfterVariantPurge, "Purging language variant must keep shared thumbnail for original")
        } else {
            XCTFail("Expected language variant to be created")
        }

        // Soft-delete preserves packaging + thumbnail for Restore
        store.deleteScript(id: copy.id)
        let hasAfterSoftDelete = await thumbStore.hasAsset(ingest.assetID)
        XCTAssertTrue(hasAfterSoftDelete)
        let restoredOutcome = store.restoreScript(id: copy.id)
        XCTAssertEqual(restoredOutcome.restoredScript?.normalizedPackaging?.thumbnailAssetID, ingest.assetID)

        // Permanently deleting 1 of 2 owners preserves the shared thumbnail file
        store.deleteScript(id: copy.id)
        store.permanentlyDeleteScript(id: copy.id)
        try? await Task.sleep(for: .milliseconds(80))
        let hasAfterSiblingPurge = await thumbStore.hasAsset(ingest.assetID)
        XCTAssertTrue(hasAfterSiblingPurge, "Shared thumbnail must survive while sibling retains it")

        // Permanently deleting last owner immediately unlinks local file and queues CloudKit orphan delete
        store.deleteScript(id: script.id)
        store.permanentlyDeleteScript(id: script.id)
        try? await Task.sleep(for: .milliseconds(120))
        let hasAfterLastOwnerPurge = await thumbStore.hasAsset(ingest.assetID)
        XCTAssertFalse(hasAfterLastOwnerPurge, "Last-owner permanent purge must immediately unlink local thumbnail")
        XCTAssertTrue(coordinator.pendingCloudThumbnailDeleteIDsSnapshot.contains(ingest.assetID))

        // Remote packaging-only merge NEVER bumps remoteReloadRevision or fires onActiveScriptUpdatedRemotely (`COR-5`)
        let liveScript = store.createScript(title: "Undo Safe", pages: ["Keep my undo stack intact."])
        let initialRev = store.remoteReloadRevision
        var remoteCallbackCount = 0
        store.onActiveScriptUpdatedRemotely = { _ in remoteCallbackCount += 1 }

        var remotePackaged = liveScript
        remotePackaged.packaging = ScriptPackaging(workingTitles: ["Remote Title Edit"])
        remotePackaged.updatedAt = liveScript.updatedAt.addingTimeInterval(30)
        transport.seedRemote([remotePackaged])
        await store.syncWithCloud()

        XCTAssertEqual(store.activeScript?.normalizedPackaging?.chosenWorkingTitle, "Remote Title Edit")
        XCTAssertEqual(store.remoteReloadRevision, initialRev, "Packaging-only remote sync must not clobber NSTextView undo stack")
        XCTAssertEqual(remoteCallbackCount, 0)
    }

    // MARK: - 7. Hardened POSIX, Decompression Bomb, Quota, Self-Heal & Reset Regression Tests

    private static func makeSyntheticPNGHeader(width: UInt32, height: UInt32) -> Data {
        func crc32(_ bytes: [UInt8]) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for b in bytes {
                crc ^= UInt32(b)
                for _ in 0..<8 {
                    let mask = UInt32(bitPattern: -Int32(crc & 1))
                    crc = (crc >> 1) ^ (0xEDB8_8320 & mask)
                }
            }
            return ~crc
        }
        func chunk(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            var out: [UInt8] = []
            var len = UInt32(payload.count).bigEndian
            withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
            let typeAndPayload = Array(type.utf8) + payload
            out.append(contentsOf: typeAndPayload)
            var c = crc32(typeAndPayload).bigEndian
            withUnsafeBytes(of: &c) { out.append(contentsOf: $0) }
            return out
        }

        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        var ihdr: [UInt8] = []
        var wBE = width.bigEndian
        var hBE = height.bigEndian
        withUnsafeBytes(of: &wBE) { ihdr.append(contentsOf: $0) }
        withUnsafeBytes(of: &hBE) { ihdr.append(contentsOf: $0) }
        ihdr.append(contentsOf: [8, 2, 0, 0, 0]) // 8-bit RGB
        bytes.append(contentsOf: chunk("IHDR", ihdr))
        // Minimal valid zlib IDAT chunk so ImageIO's libpng header reader does not error with "IEND: out of place"
        // before returning IHDR dimensions to ScriptThumbnailStore's decompression-bomb guard.
        bytes.append(contentsOf: chunk("IDAT", [0x78, 0x9C, 0x63, 0x60, 0x60, 0x60, 0x00, 0x00, 0x00, 0x04, 0x00, 0x01]))
        bytes.append(contentsOf: chunk("IEND", []))
        return Data(bytes)
    }

    func testThumbnailStoreFIFOTooLargeDecompressionBombAndPOSIXPermissions() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let thumbDir = rootDir.appendingPathComponent("Thumbnails", isDirectory: true)
        let store = ScriptThumbnailStore(directoryURL: thumbDir)

        // 1. Named pipe (FIFO) is rejected immediately without hanging (`SEC-2`)
        let fifoURL = rootDir.appendingPathComponent("trap.png")
        let mkfifoResult = fifoURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.mkfifo(cPath, 0o600)
        }
        XCTAssertEqual(mkfifoResult, 0, "Expected test FIFO to be created")
        do {
            _ = try await store.ingestImage(fromFileURL: fifoURL)
            XCTFail("FIFO must be rejected immediately")
        } catch let error as ScriptThumbnailError {
            XCTAssertEqual(error, .nonRegularOrUnsafeFile)
        }

        // 2. >25 MB file is rejected cleanly (`SEC-2`)
        let oversizeURL = rootDir.appendingPathComponent("oversize.png")
        let oversizeData = Data(count: ScriptThumbnailStore.maxInputFileBytes + 1024)
        try oversizeData.write(to: oversizeURL)
        do {
            _ = try await store.ingestImage(fromFileURL: oversizeURL)
            XCTFail(">25 MB input must be rejected")
        } catch let error as ScriptThumbnailError {
            XCTAssertEqual(error, .fileTooLarge(maxBytes: ScriptThumbnailStore.maxInputFileBytes))
        }

        // 3a. Valid 16500x10 PNG (>16384 max dimension, tiny uncompressed footprint) triggers ScriptThumbnailStore's dimension guard
        let oversizeDimensionPNG = try makeTestPNGData(width: 16_500, height: 10)
        let expectedDimensionError = ScriptThumbnailError.imageDimensionsTooLarge(
            maxDimension: Int(ScriptThumbnailStore.maxInputPixelDimension),
            maxMegapixels: Int(ScriptThumbnailStore.maxInputPixelCount / 1_000_000)
        )
        do {
            _ = try await store.ingestImage(data: oversizeDimensionPNG)
            XCTFail("16500x10 PNG exceeding maxInputPixelDimension must be rejected")
        } catch let error as ScriptThumbnailError {
            XCTAssertEqual(error, expectedDimensionError)
        }

        // 3b. Synthetic 69-byte 20000x20000 PNG decompression bomb is rejected immediately without allocating 1.2 GB
        // (macOS 26 ImageIO rejects extreme uncompressed-to-file-size ratios inside InitializePluginData with decodeFailed;
        // older ImageIO versions pass IHDR dimensions through to ScriptThumbnailStore's imageDimensionsTooLarge guard).
        let bombData = Self.makeSyntheticPNGHeader(width: 20_000, height: 20_000)
        do {
            _ = try await store.ingestImage(data: bombData)
            XCTFail("20000x20000 PNG header bomb must be rejected")
        } catch let error as ScriptThumbnailError {
            XCTAssertTrue(
                error == expectedDimensionError || error == .decodeFailed,
                "Expected imageDimensionsTooLarge or ImageIO bomb decodeFailed, got \(error)"
            )
        }

        // 4. POSIX permissions: directory 0o700 and stored thumbnail 0o600 (`SEC-5`)
        let saved = try await store.ingestImage(data: makeTestPNGData(width: 320, height: 180))
        let fileURL = try XCTUnwrap(store.fileURL(forAssetID: saved.assetID))
        var dirStat = stat()
        var fileStat = stat()
        let dirStatResult = thumbDir.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &dirStat)
        }
        let fileStatResult = fileURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &fileStat)
        }
        XCTAssertEqual(dirStatResult, 0)
        XCTAssertEqual(fileStatResult, 0)
        XCTAssertEqual(dirStat.st_mode & 0o777, 0o700)
        XCTAssertEqual(fileStat.st_mode & 0o777, 0o600)
    }

    @MainActor
    func testThumbnailStoreQuotaEvictionAndRemoteFetchPreservation() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let store = ScriptThumbnailStore(
            directoryURL: rootDir.appendingPathComponent("Thumbnails", isDirectory: true),
            maxStoredAssets: 3
        )
        let img1 = try await store.ingestImage(data: makeTestPNGData(width: 320, height: 180, red: 0.9, green: 0.1, blue: 0.1))
        let img2 = try await store.ingestImage(data: makeTestPNGData(width: 320, height: 180, red: 0.1, green: 0.9, blue: 0.1))
        let img3 = try await store.ingestImage(data: makeTestPNGData(width: 320, height: 180, red: 0.1, green: 0.1, blue: 0.9))

        // At 3/3 with all 3 referenced, a 4th image fails cleanly with storageQuotaExceeded
        let img4PNG = try makeTestPNGData(width: 320, height: 180, red: 0.9, green: 0.9, blue: 0.1)
        do {
            _ = try await store.ingestImage(
                data: img4PNG,
                keepingReferencedIDs: [img1.assetID, img2.assetID, img3.assetID]
            )
            XCTFail("Expected quota error when all 3 assets are referenced")
        } catch let error as ScriptThumbnailError {
            XCTAssertEqual(error, .storageQuotaExceeded(maxMB: 128))
        }

        // Omitting keepingReferencedIDs NEVER wipes existing local assets!
        do {
            _ = try await store.ingestImage(data: img4PNG)
            XCTFail("Expected quota error without destructive eviction when keepingReferencedIDs is omitted")
        } catch is ScriptThumbnailError {
            let has1AfterOmit = await store.hasAsset(img1.assetID)
            let has2AfterOmit = await store.hasAsset(img2.assetID)
            let has3AfterOmit = await store.hasAsset(img3.assetID)
            XCTAssertTrue(has1AfterOmit)
            XCTAssertTrue(has2AfterOmit)
            XCTAssertTrue(has3AfterOmit)
        }

        // Remote fetch via ScriptSyncCoordinator passes keepingReferencedIDs so existing local thumbnails survive (`BLOCKER-5`)
        let remoteThumbStore = ScriptThumbnailStore(directoryURL: rootDir.appendingPathComponent("RemoteSeed", isDirectory: true))
        let remoteImg = try await remoteThumbStore.ingestImage(data: img4PNG)
        let rawRemoteBytes = await remoteThumbStore.storedData(forAssetID: remoteImg.assetID)
        let remoteBytes = try XCTUnwrap(rawRemoteBytes)
        let transport = InMemoryScriptSyncTransport(available: true)
        transport.seedRemoteThumbnail(assetID: remoteImg.assetID, data: remoteBytes)
        let s1 = DanteScript(title: "S1", pages: ["A"], packaging: ScriptPackaging(thumbnailAssetID: img1.assetID))
        let s2 = DanteScript(title: "S2", pages: ["B"], packaging: ScriptPackaging(thumbnailAssetID: img2.assetID))
        let s3 = DanteScript(title: "S3", pages: ["C"], packaging: ScriptPackaging(thumbnailAssetID: img3.assetID))
        let s4 = DanteScript(title: "S4", pages: ["D"], packaging: ScriptPackaging(thumbnailAssetID: remoteImg.assetID))
        transport.seedRemote([s4])

        let coord = ScriptSyncCoordinator(transport: transport, thumbnailStore: store)
        _ = await coord.synchronize(localScripts: [s1, s2, s3], enabled: true)
        XCTAssertEqual(
            transport.lastFetchThumbnailsKeepingReferencedIDs,
            Set([img1.assetID, img2.assetID, img3.assetID, remoteImg.assetID])
        )
        let has1AfterRemote = await store.hasAsset(img1.assetID)
        let has2AfterRemote = await store.hasAsset(img2.assetID)
        let has3AfterRemote = await store.hasAsset(img3.assetID)
        XCTAssertTrue(has1AfterRemote, "Remote fetch at quota must not wipe referenced local assets")
        XCTAssertTrue(has2AfterRemote)
        XCTAssertTrue(has3AfterRemote)

        // When img3 is unreferenced, ingesting img4 evicts only img3 and succeeds
        let img4 = try await store.ingestImage(
            data: img4PNG,
            keepingReferencedIDs: [img1.assetID, img2.assetID]
        )
        let has1AfterEvict = await store.hasAsset(img1.assetID)
        let has2AfterEvict = await store.hasAsset(img2.assetID)
        let has3AfterEvict = await store.hasAsset(img3.assetID)
        let has4AfterEvict = await store.hasAsset(img4.assetID)
        XCTAssertTrue(has1AfterEvict)
        XCTAssertTrue(has2AfterEvict)
        XCTAssertFalse(has3AfterEvict)
        XCTAssertTrue(has4AfterEvict)
    }

    @MainActor
    func testSyncCoordinatorOfflineSelfHealPersistentUploadRetryAccountResetAndExpiredDeletes() async throws {
        let dirA = try makeIsolatedTempDirectory()
        let dirB = try makeIsolatedTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let storeA = ScriptThumbnailStore(directoryURL: dirA.appendingPathComponent("Thumbnails", isDirectory: true))
        let storeB = ScriptThumbnailStore(directoryURL: dirB.appendingPathComponent("Thumbnails", isDirectory: true))
        let sharedPNG = try makeTestPNGData(width: 640, height: 360, red: 0.7, green: 0.2, blue: 0.4)
        let ingestedA = try await storeA.ingestImage(data: sharedPNG)
        _ = try await storeB.ingestImage(data: sharedPNG)

        let transport = InMemoryScriptSyncTransport(available: true)
        let suiteA = "dante.test.retryA.\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        defer { defaultsA.removePersistentDomain(forName: suiteA) }

        // 1. Failed thumbnail upload withholds script push and persists pendingThumbnailUploadIDs across restart (`COR-3`)
        transport.failingThumbnailPushIDs = [ingestedA.assetID]
        let coordA1 = ScriptSyncCoordinator(transport: transport, baselineDefaults: defaultsA, thumbnailStore: storeA)
        let script1 = DanteScript(
            title: "Retry Upload",
            pages: ["Body"],
            packaging: ScriptPackaging(workingTitles: ["Pending Upload"], thumbnailAssetID: ingestedA.assetID)
        )
        _ = await coordA1.synchronize(localScripts: [script1], enabled: true)
        XCTAssertTrue(coordA1.pendingThumbnailUploadIDsSnapshot.contains(ingestedA.assetID))
        XCTAssertNil(transport.storedScripts().first(where: { $0.id == script1.id }), "Script must be withheld while thumbnail upload fails")

        // Simulate cold restart with fresh coordinator reading same UserDefaults
        transport.failingThumbnailPushIDs = []
        let coordA2 = ScriptSyncCoordinator(transport: transport, baselineDefaults: defaultsA, thumbnailStore: storeA)
        XCTAssertTrue(coordA2.pendingThumbnailUploadIDsSnapshot.contains(ingestedA.assetID))
        _ = await coordA2.synchronize(localScripts: [script1], enabled: true)
        XCTAssertTrue(coordA2.pendingThumbnailUploadIDsSnapshot.isEmpty)
        XCTAssertNotNil(transport.storedThumbnail(assetID: ingestedA.assetID))
        XCTAssertNotNil(transport.storedScripts().first(where: { $0.id == script1.id }))

        // 2. Offline-peer self-healing re-upload (`FAIL-1`): Peer A purges S1 + deletes shared hash, Peer B still owns S2
        let script2 = DanteScript(
            title: "Offline Sibling",
            pages: ["Sibling body"],
            packaging: ScriptPackaging(thumbnailAssetID: ingestedA.assetID)
        )
        let scrubbed1 = DanteScript(
            id: script1.id,
            title: "",
            pages: [""],
            createdAt: script1.createdAt,
            updatedAt: Date().addingTimeInterval(60),
            deletedAt: Date().addingTimeInterval(60),
            purgedAt: Date().addingTimeInterval(60),
            packaging: nil
        )
        coordA2.enqueueCloudThumbnailDeletes([ingestedA.assetID])
        _ = await coordA2.synchronize(localScripts: [scrubbed1], enabled: true)
        XCTAssertNil(transport.storedThumbnail(assetID: ingestedA.assetID))

        let coordB = ScriptSyncCoordinator(transport: transport, thumbnailStore: storeB)
        _ = await coordB.synchronize(localScripts: [script2], enabled: true)
        XCTAssertTrue(transport.lastPushThumbnailsForceVerify, "Full/purge sync must force-verify retained thumbnails")
        XCTAssertNotNil(transport.storedThumbnail(assetID: ingestedA.assetID), "Offline peer must self-heal deleted shared thumbnail")

        // 3. Cold-launch account/zone reset wipes pendingCloudThumbnailDeletes BEFORE deleting Account B's thumbnail (`BLOCKER-6`)
        coordA2.enqueueCloudThumbnailDeletes([ingestedA.assetID])
        transport.simulatedAccountOrZoneResetPending = true
        _ = await coordA2.synchronize(localScripts: [], enabled: true)
        XCTAssertTrue(coordA2.pendingCloudThumbnailDeleteIDsSnapshot.isEmpty)
        XCTAssertNotNil(transport.storedThumbnail(assetID: ingestedA.assetID), "Account A's queued deletes must never touch Account B")

        // 4. Expired >30-day tombstone deletes its unreferenced thumbnail in the same foreground pass
        let expiredThumb = try await storeA.ingestImage(data: makeTestPNGData(width: 320, height: 180, red: 0.3, green: 0.6, blue: 0.2))
        let rawExpiredData = await storeA.storedData(forAssetID: expiredThumb.assetID)
        let expiredData = try XCTUnwrap(rawExpiredData)
        let oldDeletedDate = Date().addingTimeInterval(-35.0 * 86_400)
        let expiredScript = DanteScript(
            title: "Expired Trash",
            pages: ["Old"],
            createdAt: oldDeletedDate,
            updatedAt: oldDeletedDate,
            deletedAt: oldDeletedDate,
            packaging: ScriptPackaging(thumbnailAssetID: expiredThumb.assetID)
        )
        let freshTransport = InMemoryScriptSyncTransport(
            initialScripts: [expiredScript],
            initialThumbnails: [expiredThumb.assetID: expiredData],
            available: true
        )
        let expiryCoord = ScriptSyncCoordinator(transport: freshTransport, thumbnailStore: storeA)
        _ = await expiryCoord.synchronize(localScripts: [], enabled: true)
        XCTAssertNil(freshTransport.storedThumbnail(assetID: expiredThumb.assetID), "Expired >30d tombstone thumbnail must be deleted in same pass")
    }

    @MainActor
    func testGenerationGuardRaceAndEmptyRecentlyDeletedPreservesSharedAssets() async throws {
        let tempDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let thumbStore = ScriptThumbnailStore(directoryURL: tempDir.appendingPathComponent("Thumbnails", isDirectory: true))
        let transport = InMemoryScriptSyncTransport(available: true)
        let coordinator = ScriptSyncCoordinator(transport: transport, thumbnailStore: thumbStore)
        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json")),
            syncCoordinator: coordinator,
            notifyService: false,
            iCloudSyncEnabledProvider: { true },
            thumbnailStore: thumbStore
        )

        let scriptA = store.createScript(title: "Script A", pages: ["A"])
        let scriptB = store.createScript(title: "Script B", pages: ["B"])
        store.selectScript(scriptA)

        // Generation guard: switching scripts mid-attach cancels Script A's attach cleanly without leaking an orphan
        let hugePNG = try makeTestPNGData(width: 1920, height: 1080, red: 0.4, green: 0.3, blue: 0.7)
        let attachTask = Task { @MainActor in
            try await store.attachThumbnail(data: hugePNG, toScriptID: scriptA.id, abortIfDeselected: true)
        }
        store.selectScript(scriptB)
        do {
            _ = try await attachTask.value
            // If ingest finished synchronously before selectScript, scriptA owns it; otherwise CancellationError is thrown.
        } catch is CancellationError {
            XCTAssertNil(store.allScriptsSnapshot.first(where: { $0.id == scriptA.id })?.normalizedPackaging?.thumbnailAssetID)
        }

        // emptyRecentlyDeleted unlinks unreferenced trashed thumbnail while preserving shared thumbnail
        store.selectScript(scriptA)
        let shared = try await store.attachThumbnail(data: makeTestPNGData(width: 320, height: 180, red: 0.2, green: 0.8, blue: 0.5))
        let dupA = try XCTUnwrap(store.duplicateScript(id: scriptA.id))
        store.selectScript(scriptB)
        let soleB = try await store.attachThumbnail(data: makeTestPNGData(width: 320, height: 180, red: 0.8, green: 0.2, blue: 0.5))

        store.deleteScript(id: dupA.id)
        store.deleteScript(id: scriptB.id)
        store.emptyRecentlyDeleted()
        try? await Task.sleep(for: .milliseconds(120))

        let hasSharedAfterEmpty = await thumbStore.hasAsset(shared.assetID)
        let hasSoleBAfterEmpty = await thumbStore.hasAsset(soleB.assetID)
        XCTAssertTrue(hasSharedAfterEmpty, "emptyRecentlyDeleted must keep thumbnail shared with live Script A")
        XCTAssertFalse(hasSoleBAfterEmpty, "emptyRecentlyDeleted must unlink unreferenced Script B thumbnail")
        XCTAssertTrue(coordinator.pendingCloudThumbnailDeleteIDsSnapshot.contains(soleB.assetID))
        XCTAssertFalse(coordinator.pendingCloudThumbnailDeleteIDsSnapshot.contains(shared.assetID))
    }

    @MainActor
    func testUnknownItemSchemaRolloutCorruptLocalThumbnailNonWedgingAndWhitespaceOverflowLANRejection() async throws {
        let tempDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let thumbStore = ScriptThumbnailStore(directoryURL: tempDir.appendingPathComponent("Thumbnails", isDirectory: true))
        let ingested = try await thumbStore.ingestImage(data: makeTestPNGData(width: 640, height: 360, red: 0.25, green: 0.55, blue: 0.85))
        let transport = InMemoryScriptSyncTransport(available: true)
        let suite = "dante.test.rollout.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Pre-Production `.unknownItem` schema rollout MUST NOT withhold scripts, flip status to `.offline`, or block folders/snippets
        transport.simulateUnknownItemThumbnailSchema = true
        let coordinator = ScriptSyncCoordinator(transport: transport, baselineDefaults: defaults, thumbnailStore: thumbStore)
        let script = DanteScript(
            title: "Pre-Rollout Script",
            pages: ["Body"],
            packaging: ScriptPackaging(workingTitles: ["Rollout Safe"], thumbnailAssetID: ingested.assetID)
        )
        let folder = DanteFolder(name: "Creator Folder")
        let snapshot = await coordinator.synchronize(
            localScripts: [script],
            localFolders: [folder],
            localSnippets: [],
            enabled: true
        )
        XCTAssertEqual(snapshot.scripts.count, 1)
        if case .idle = coordinator.status {
            // Expected: `.unknownItem` keeps sync `.idle`
        } else {
            XCTFail("Expected `.idle` status during non-fatal `.unknownItem` schema rollout, got \(coordinator.status)")
        }
        XCTAssertNotNil(transport.storedScripts().first(where: { $0.id == script.id }), "Script must push even before DanteThumbnailRecord schema deploys")
        XCTAssertEqual(transport.folderPushCallCount, 1, "Folder sync must not be blocked by `.unknownItem` thumbnail schema")
        XCTAssertTrue(coordinator.pendingThumbnailUploadIDsSnapshot.contains(ingested.assetID), "Asset must remain queued for automatic post-rollout upload")
        XCTAssertNil(transport.storedThumbnail(assetID: ingested.assetID))

        // Once `DanteThumbnailRecord` deploys to Production, the very next sync uploads the pending thumbnail with zero script edits
        transport.simulateUnknownItemThumbnailSchema = false
        _ = await coordinator.synchronize(localScripts: [script], localFolders: [folder], localSnippets: [], enabled: true)
        XCTAssertTrue(coordinator.pendingThumbnailUploadIDsSnapshot.isEmpty)
        XCTAssertNotNil(transport.storedThumbnail(assetID: ingested.assetID), "Pending thumbnail must auto-upload once schema deploys")

        // 2. Corrupt local on-disk thumbnail (`hashMismatch`) MUST NOT wedge sync into `.offline` or block folders
        let corruptIngest = try await thumbStore.ingestImage(data: makeTestPNGData(width: 320, height: 180, red: 0.9, green: 0.4, blue: 0.1))
        let corruptURL = try XCTUnwrap(thumbStore.fileURL(forAssetID: corruptIngest.assetID))
        try Data("corrupted-bytes-on-disk".utf8).write(to: corruptURL, options: .atomic)
        let corruptScript = DanteScript(
            title: "Corrupt Thumb Script",
            pages: ["Body"],
            packaging: ScriptPackaging(workingTitles: ["Still Syncs"], thumbnailAssetID: corruptIngest.assetID)
        )
        let folder2 = DanteFolder(name: "Second Folder")
        _ = await coordinator.synchronize(
            localScripts: [script, corruptScript],
            localFolders: [folder, folder2],
            localSnippets: [],
            enabled: true
        )
        if case .idle = coordinator.status {
            // Expected: corrupt local asset is skipped non-fatally
        } else {
            XCTFail("Expected `.idle` status when local thumbnail file is corrupt, got \(coordinator.status)")
        }
        XCTAssertNotNil(transport.storedScripts().first(where: { $0.id == corruptScript.id }))
        XCTAssertGreaterThanOrEqual(transport.folderPushCallCount, 2)
        XCTAssertFalse(coordinator.pendingThumbnailUploadIDsSnapshot.contains(corruptIngest.assetID))

        // 3. LAN validator rejects 11 whitespace-only working titles and oversize whitespace viewerPromise
        let decoder = StudioRemoteCodec.makeDecoder()
        let elevenBlankTitlesJSON = """
        [{
          "id": "\(UUID().uuidString)",
          "title": "Whitespace Overflow",
          "pages": ["Body"],
          "targetWPM": 150,
          "isPinned": false,
          "createdAt": "2026-02-01T00:00:00Z",
          "updatedAt": "2026-02-01T00:00:00Z",
          "tags": [],
          "pageTitles": [],
          "packaging": {
            "workingTitles": [" ", " ", " ", " ", " ", " ", " ", " ", " ", " ", " "],
            "selectedWorkingTitleIndex": 0,
            "viewerPromise": ""
          }
        }]
        """
        let decodedElevenBlanks = try decoder.decode([DanteScript].self, from: Data(elevenBlankTitlesJSON.utf8))
        XCTAssertThrowsError(try StudioRemotePayloadValidator.validateSyncScripts(decodedElevenBlanks).get())

        let hugeBlankPromise = String(repeating: " ", count: ScriptPackaging.maxViewerPromiseUTF8Bytes + 128)
        let hugeBlankPromiseJSON = """
        [{
          "id": "\(UUID().uuidString)",
          "title": "Whitespace Promise Overflow",
          "pages": ["Body"],
          "targetWPM": 150,
          "isPinned": false,
          "createdAt": "2026-02-01T00:00:00Z",
          "updatedAt": "2026-02-01T00:00:00Z",
          "tags": [],
          "pageTitles": [],
          "packaging": {
            "workingTitles": [],
            "selectedWorkingTitleIndex": 0,
            "viewerPromise": "\(hugeBlankPromise)"
          }
        }]
        """
        let decodedHugeBlankPromise = try decoder.decode([DanteScript].self, from: Data(hugeBlankPromiseJSON.utf8))
        XCTAssertThrowsError(try StudioRemotePayloadValidator.validateSyncScripts(decodedHugeBlankPromise).get())
    }

    func testFilmFramingGateBlocksWhenPackagingLightboxIsPresented() {
        let cleanModals = StudioFilmFramingGate.ModalState()
        XCTAssertFalse(cleanModals.hasBlockingModal)
        XCTAssertTrue(
            StudioFilmFramingGate.isEligibleForFilmPreflight(
                isInEditor: true,
                isOnFilmStage: true,
                isRunning: false,
                isRecording: false,
                isDirectorModeEnabled: false,
                modals: cleanModals
            )
        )
        XCTAssertTrue(
            StudioFilmFramingGate.canHandleToggleFramingShortcut(
                isRecording: false,
                isDirectorModeEnabled: false,
                modals: cleanModals
            )
        )

        var lightboxOpen = StudioFilmFramingGate.ModalState()
        lightboxOpen.showPackagingThumbnailLightbox = true
        XCTAssertTrue(lightboxOpen.hasBlockingModal)
        XCTAssertFalse(
            StudioFilmFramingGate.isEligibleForFilmPreflight(
                isInEditor: true,
                isOnFilmStage: true,
                isRunning: false,
                isRecording: false,
                isDirectorModeEnabled: false,
                modals: lightboxOpen
            ),
            "Opening PackagingThumbnailLightboxView over Film stage must invalidate camera preflight eligibility"
        )
        XCTAssertFalse(
            StudioFilmFramingGate.canHandleToggleFramingShortcut(
                isRecording: false,
                isDirectorModeEnabled: false,
                modals: lightboxOpen
            ),
            "⌥⌘K Toggle Framing Preview must be a safe no-op while packaging lightbox is presented"
        )

        // Verify non-Film stage, dictation, prompter running, and director mode all remain gated
        XCTAssertFalse(
            StudioFilmFramingGate.isEligibleForFilmPreflight(
                isInEditor: true,
                isOnFilmStage: false,
                isRunning: false,
                isRecording: false,
                isDirectorModeEnabled: false,
                modals: cleanModals
            )
        )
        XCTAssertFalse(
            StudioFilmFramingGate.canHandleToggleFramingShortcut(
                isRecording: true,
                isDirectorModeEnabled: false,
                modals: cleanModals
            )
        )
        XCTAssertFalse(
            StudioFilmFramingGate.canHandleToggleFramingShortcut(
                isRecording: false,
                isDirectorModeEnabled: true,
                modals: cleanModals
            )
        )
    }
}
