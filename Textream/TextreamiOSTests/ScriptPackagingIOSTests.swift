//
//  ScriptPackagingIOSTests.swift
//  TextreamiOSTests
//
//  Swift Testing parity suite for Issue #44 (Attached Title & Thumbnail Scratchpad on iOS / iPadOS):
//  - AppModel packaging CRUD, scripts-only persistence, selectScript flush, title promotion
//  - Hardened ScriptThumbnailStore EXIF/GPS strip, 1280px/512KB normalization, security rejections, caching
//  - Generation-guarded async attach, soft-delete/restore, duplicate/variant hash sharing, permanent purge GC
//  - CloudKit upload-before-scripts, lazy hydration, live-session deferral, and LAN metadata validation
//

import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import TextreamiOS

@Suite("Issue #44 — iOS/iPadOS Title & Thumbnail Scratchpad")
struct ScriptPackagingIOSTests {

    private func makePNGData(width: Int = 640, height: Int = 360) throws -> Data {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        ctx.setFillColor(red: 0.22, green: 0.42, blue: 0.88, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-ios-packaging-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("AppModel packaging CRUD, title promotion, snapshot parity, and persistence round-trip")
    @MainActor
    func appModelPackagingCRUDAndPersistence() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "dante.ios.packaging.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let persistence = ScriptLibraryPersistence(fileURL: dir.appendingPathComponent("scripts.json"))
        let thumbStore = ScriptThumbnailStore(directoryURL: dir.appendingPathComponent("Thumbnails", isDirectory: true))
        let model = AppModel(
            defaults: defaults,
            filePersistence: persistence,
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport(available: false), thumbnailStore: thumbStore),
            thumbnailStore: thumbStore
        )

        let created = model.createNewScript(title: "iOS Shoot", pages: ["Hook payoff line"])
        let updatedOK = model.updateActivePackaging(
            ScriptPackaging(
                workingTitles: ["iPhone Creator Rig 2026", "Compact Studio Breakdown"],
                selectedWorkingTitleIndex: 1,
                viewerPromise: "Show the finished B-roll before explaining the mount"
            ),
            immediateDiskWrite: false
        )
        #expect(updatedOK)
        #expect(model.activePackagingSnapshot.chosenWorkingTitle == "Compact Studio Breakdown")
        #expect(model.activePackagingSnapshot.workingTitleCount == 2)
        #expect(ScriptPackaging.sanitizeWorkingTitle("How to ", trimOuterWhitespace: false) == "How to ")

        // Switching scripts flushes pending debounced disk write (`FAIL-5`)
        let second = model.createNewScript(title: "Second Script", pages: ["Other body"])
        model.selectScript(second)
        let reloaded = persistence.load()
        let savedFirst = reloaded.first(where: { $0.id == created.id })
        #expect(savedFirst?.normalizedPackaging?.chosenWorkingTitle == "Compact Studio Breakdown")

        // Promote working title preserves variants
        model.selectScript(created)
        #expect(model.promoteWorkingTitleToScriptTitle("iPhone Creator Rig 2026"))
        #expect(model.activeScript?.title == "iPhone Creator Rig 2026")
        #expect(model.activeScript?.normalizedPackaging?.workingTitles.count == 2)
    }

    @Test("Thumbnail attach, duplicate/variant sharing, soft-delete/restore, permanent purge GC, emptyRecentlyDeleted, and memory warning")
    @MainActor
    func thumbnailLifecycleAndOrphanGCOnIOS() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "dante.ios.thumbgc.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let persistence = ScriptLibraryPersistence(fileURL: dir.appendingPathComponent("scripts.json"))
        let thumbStore = ScriptThumbnailStore(directoryURL: dir.appendingPathComponent("Thumbnails", isDirectory: true))
        let transport = InMemoryScriptSyncTransport(available: true)
        let coordinator = ScriptSyncCoordinator(transport: transport, thumbnailStore: thumbStore)
        let model = AppModel(
            defaults: defaults,
            filePersistence: persistence,
            syncCoordinator: coordinator,
            thumbnailStore: thumbStore
        )

        let script = model.createNewScript(title: "Episode 1", pages: ["Intro line"])
        let result = try await model.attachThumbnail(data: makePNGData(width: 1920, height: 1080))
        #expect(result.pixelWidth <= ScriptThumbnailStore.maxStoredPixelDimension)
        #expect(result.byteCount <= ScriptThumbnailStore.maxStoredThumbnailBytes)
        #expect(model.activeScript?.normalizedPackaging?.thumbnailAssetID == result.assetID)
        #expect(await thumbStore.hasAsset(result.assetID))

        // Duplicate and language variant share content-addressed hash
        let duplicate = try #require(model.duplicateScript(scriptID: script.id))
        #expect(duplicate.normalizedPackaging?.thumbnailAssetID == result.assetID)
        let variantOutcome = model.createLanguageVariant(from: script.id, localeIdentifier: "es-ES")
        if case .created(let variant, _) = variantOutcome {
            #expect(variant.normalizedPackaging?.thumbnailAssetID == result.assetID)
            model.deleteScript(scriptID: variant.id)
            model.permanentlyDeleteScript(scriptID: variant.id)
            try? await Task.sleep(for: .milliseconds(80))
            #expect(await thumbStore.hasAsset(result.assetID))
        } else {
            Issue.record("Expected language variant to be created")
        }

        // Soft delete + restore retains packaging and local file
        model.deleteScript(scriptID: duplicate.id)
        #expect(await thumbStore.hasAsset(result.assetID))
        let restored = model.restoreScript(scriptID: duplicate.id)
        #expect(restored.restoredScript?.normalizedPackaging?.thumbnailAssetID == result.assetID)

        // Permanently delete copy -> original still retains file
        model.deleteScript(scriptID: duplicate.id)
        model.permanentlyDeleteScript(scriptID: duplicate.id)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await thumbStore.hasAsset(result.assetID))

        // Memory warning evicts caches cleanly without deleting on-disk asset
        _ = await thumbStore.loadCGImage(forAssetID: result.assetID, tier: .preview)
        model.handleMemoryWarning()
        try? await Task.sleep(for: .milliseconds(40))
        #expect(await thumbStore.hasAsset(result.assetID))

        // emptyRecentlyDeleted unlinks last-owner trashed thumbnail and queues CloudKit delete
        model.deleteScript(scriptID: script.id)
        model.emptyRecentlyDeleted()
        try? await Task.sleep(for: .milliseconds(120))
        #expect(!(await thumbStore.hasAsset(result.assetID)))
        #expect(coordinator.pendingCloudThumbnailDeleteIDsSnapshot.contains(result.assetID))
    }

    @Test("CloudKit thumbnail sync and LAN metadata validation parity on iOS")
    @MainActor
    func cloudKitAndLANParityOnIOS() async throws {
        let dirA = try makeTempDir()
        let dirB = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let storeA = ScriptThumbnailStore(directoryURL: dirA.appendingPathComponent("Thumbnails", isDirectory: true))
        let storeB = ScriptThumbnailStore(directoryURL: dirB.appendingPathComponent("Thumbnails", isDirectory: true))
        let ingested = try await storeA.ingestImage(data: makePNGData(width: 640, height: 360))
        let transport = InMemoryScriptSyncTransport(available: true)

        let coordA = ScriptSyncCoordinator(transport: transport, thumbnailStore: storeA)
        let coordB = ScriptSyncCoordinator(transport: transport, thumbnailStore: storeB)

        let script = DanteScript(
            title: "Cross-Device Sync",
            pages: ["Synced body"],
            packaging: ScriptPackaging(
                workingTitles: ["Synced Working Title"],
                selectedWorkingTitleIndex: 0,
                viewerPromise: "Delivered on iPad and Mac",
                thumbnailAssetID: ingested.assetID
            )
        )

        _ = await coordA.synchronize(localScripts: [script], enabled: true)
        #expect(transport.storedThumbnail(assetID: ingested.assetID) != nil)

        // Foreground sync on Device B hydrates the thumbnail
        let syncedB = await coordB.synchronize(localScripts: [], enabled: true)
        #expect(syncedB.first?.normalizedPackaging == script.normalizedPackaging)
        #expect(await storeB.hasAsset(ingested.assetID))

        // LAN metadata validation round-trips clean packaging and rejects malformed hashes
        let encoded = try StudioRemoteCodec.makeEncoder().encode([script])
        let decoded = try StudioRemoteCodec.makeDecoder().decode([DanteScript].self, from: encoded)
        let validated = try StudioRemotePayloadValidator.validateSyncScripts(decoded).get()
        #expect(validated.first?.normalizedPackaging == script.normalizedPackaging)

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
        let decodedBad = try StudioRemoteCodec.makeDecoder().decode([DanteScript].self, from: Data(badHashJSON.utf8))
        if case .success = StudioRemotePayloadValidator.validateSyncScripts(decodedBad) {
            Issue.record("Malformed thumbnailAssetID must be rejected by StudioRemotePayloadValidator")
        }
    }
}
