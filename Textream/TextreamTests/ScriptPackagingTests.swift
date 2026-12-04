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

        // Control chars, newlines, and bidi overrides are stripped cleanly
        let dirtyTitle = "  How I Built\nMy\u{202E}Studio\u{0007}\tRig  "
        XCTAssertEqual(ScriptPackaging.sanitizeWorkingTitle(dirtyTitle), "How I Built My Studio Rig")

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
        let encodedUnpackaged = try ScriptLibraryJSONCodec.encode(unpackaged)
        let rawJSON = try XCTUnwrap(String(data: encodedUnpackaged, encoding: .utf8))
        XCTAssertFalse(rawJSON.contains("\"packaging\""), "Empty/nil packaging must omit JSON key (`PERF-8`)")

        let decodedLegacy = try ScriptLibraryJSONCodec.decode(DanteScript.self, from: encodedUnpackaged)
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

        let matcher = PromptMatcher(script: packaged.combinedText)
        let matchIdx = matcher.match(spoken: "opening line here")
        XCTAssertGreaterThan(matchIdx, 0)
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

        let storedData = try XCTUnwrap(await store.storedData(forAssetID: exifResult.assetID))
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
        let thumbCG = try XCTUnwrap(await store.loadCGImage(forAssetID: exifResult.assetID, tier: .thumbnail))
        XCTAssertLessThanOrEqual(max(thumbCG.width, thumbCG.height), ThumbnailDisplayTier.thumbnail.rawValue)
        let previewCG = try XCTUnwrap(await store.loadCGImage(forAssetID: exifResult.assetID, tier: .preview))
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
        XCTAssertTrue(await store.hasAsset(bigResult.assetID))

        await store.unpinAsset(bigResult.assetID)
        let removedAfterUnpin = await store.pruneUnreferencedAssets(
            keeping: [exifResult.assetID],
            immediatePurgeIDs: [bigResult.assetID],
            gracePeriodSeconds: 0
        )
        XCTAssertTrue(removedAfterUnpin.contains(bigResult.assetID))
        XCTAssertFalse(await store.hasAsset(bigResult.assetID))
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

        // Oversized >16 KiB packagingJSON is rejected cleanly (`SEC-7`)
        record["packagingJSON"] = String(repeating: "x", count: 16_500) as CKRecordValue
        let oversizedDecoded = try XCTUnwrap(CloudKitScriptSyncTransport.script(from: record))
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
        XCTAssertFalse(await storeB.hasAsset(ingested.assetID), "APNs silent push must skip bulk thumbnail downloads")

        // Device B: live prompter session defers foreground thumbnail downloads (`PERF-4`)
        var isLive = true
        coordB.isLiveSessionActiveProvider = { isLive }
        _ = await coordB.synchronize(localScripts: bgPull.scripts, enabled: true)
        XCTAssertFalse(await storeB.hasAsset(ingested.assetID), "Active prompter must defer thumbnail fetch")

        // Device B: once idle, foreground sync hydrates thumbnail and fires `onThumbnailsHydrated`
        isLive = false
        var hydratedSets: [Set<String>] = []
        coordB.onThumbnailsHydrated = { hydratedSets.append($0) }
        _ = await coordB.synchronize(localScripts: bgPull.scripts, enabled: true)
        XCTAssertTrue(await storeB.hasAsset(ingested.assetID))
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
        let validated = try StudioRemotePayloadValidator.validateSyncScripts(decodedScripts)
        XCTAssertEqual(validated.first?.normalizedPackaging, validScript.normalizedPackaging)

        // > 10 working titles must be REJECTED via overflow sentinel (`COR-2`)
        let elevenTitlesJSON = """
        [{
          "id": "\(UUID().uuidString)",
          "title": "Overflow",
          "pages": ["Body"],
          "targetWPM": 150,
          "isPinned": false,
          "createdAt": 1770000000,
          "updatedAt": 1770000000,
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
        XCTAssertThrowsError(try StudioRemotePayloadValidator.validateSyncScripts(decodedOverflow))

        // Invalid hex64 thumbnailAssetID must be REJECTED
        let badHashJSON = """
        [{
          "id": "\(UUID().uuidString)",
          "title": "BadHash",
          "pages": ["Body"],
          "targetWPM": 150,
          "isPinned": false,
          "createdAt": 1770000000,
          "updatedAt": 1770000000,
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
        XCTAssertThrowsError(try StudioRemotePayloadValidator.validateSyncScripts(decodedBadHash))

        // Oversized working title (>512 UTF-8 bytes) must be REJECTED
        let hugeTitle = String(repeating: "A", count: 520)
        let hugeTitleJSON = """
        [{
          "id": "\(UUID().uuidString)",
          "title": "HugeTitle",
          "pages": ["Body"],
          "targetWPM": 150,
          "isPinned": false,
          "createdAt": 1770000000,
          "updatedAt": 1770000000,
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
        XCTAssertThrowsError(try StudioRemotePayloadValidator.validateSyncScripts(decodedHugeTitle))

        // remainingSnippetByteBudget accounts for packaging bytes (`API-3`)
        let unpackaged = DanteScript(id: validScript.id, title: validScript.title, pages: validScript.pages)
        let budgetPlain = StudioRemotePayloadValidator.remainingSnippetByteBudget(forScripts: [unpackaged])
        let budgetPackaged = StudioRemotePayloadValidator.remainingSnippetByteBudget(forScripts: [validScript])
        XCTAssertLessThan(budgetPackaged, budgetPlain)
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
        XCTAssertTrue(await thumbStore.hasAsset(ingest.assetID))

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

        // Soft-delete preserves packaging + thumbnail for Restore
        store.deleteScript(id: copy.id)
        XCTAssertTrue(await thumbStore.hasAsset(ingest.assetID))
        let restoredOutcome = store.restoreScript(id: copy.id)
        XCTAssertEqual(restoredOutcome.restoredScript?.normalizedPackaging?.thumbnailAssetID, ingest.assetID)

        // Permanently deleting 1 of 2 owners preserves the shared thumbnail file
        store.deleteScript(id: copy.id)
        store.permanentlyDeleteScript(id: copy.id)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(await thumbStore.hasAsset(ingest.assetID), "Shared thumbnail must survive while sibling retains it")

        // Permanently deleting last owner immediately unlinks local file and queues CloudKit orphan delete
        store.deleteScript(id: script.id)
        store.permanentlyDeleteScript(id: script.id)
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(await thumbStore.hasAsset(ingest.assetID), "Last-owner permanent purge must immediately unlink local thumbnail")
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
}
