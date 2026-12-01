//
//  ScriptSyncTests.swift
//  TextreamTests
//
//  Unit tests for Phase 4: last-write-wins script merging, tombstone deletion
//  propagation, backward-compatible JSON decoding, and bidirectional sync via
//  InMemoryScriptSyncTransport.
//

import XCTest
@testable import Textream

final class ScriptSyncTests: XCTestCase {

    func testLastWriteWinsMergeResolvesEditsAndTombstoneDeletions() {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let sharedID = UUID()
        let deletedID = UUID()
        let remoteOnlyID = UUID()

        let localOlder = DanteScript(
            id: sharedID,
            title: "Draft v1",
            pages: ["Old copy"],
            updatedAt: baseDate
        )
        let localKept = DanteScript(
            id: deletedID,
            title: "Soon Deleted",
            pages: ["Body"],
            updatedAt: baseDate
        )

        let remoteNewer = DanteScript(
            id: sharedID,
            title: "Draft v2 (Edited on iPhone)",
            pages: ["Updated copy"],
            updatedAt: baseDate.addingTimeInterval(60)
        )
        let remoteDeleted = DanteScript(
            id: deletedID,
            title: "Soon Deleted",
            pages: ["Body"],
            updatedAt: baseDate,
            deletedAt: baseDate.addingTimeInterval(120)
        )
        let remoteOnly = DanteScript(
            id: remoteOnlyID,
            title: "Created on iPad",
            pages: ["Hello from iPad"],
            updatedAt: baseDate.addingTimeInterval(30)
        )

        let merged = DanteScript.merge(
            local: [localOlder, localKept],
            remote: [remoteNewer, remoteDeleted, remoteOnly],
            now: baseDate.addingTimeInterval(300)
        )

        XCTAssertEqual(merged.first(where: { $0.id == sharedID })?.title, "Draft v2 (Edited on iPhone)")
        XCTAssertEqual(merged.first(where: { $0.id == deletedID })?.isDeleted, true)
        XCTAssertNotNil(merged.first(where: { $0.id == remoteOnlyID }))

        // Expired tombstones (> 30 days) are pruned automatically
        let pruned = DanteScript.merge(
            local: merged,
            remote: [],
            now: baseDate.addingTimeInterval(35 * 86_400)
        )
        XCTAssertNil(pruned.first(where: { $0.id == deletedID }))
    }

    func testLegacyScriptJSONDecodesWithoutDeletedAtField() throws {
        let legacyJSON = """
        [
          {
            "id": "11111111-2222-3333-4444-555555555555",
            "title": "Legacy Script",
            "pages": ["Hello world"],
            "targetWPM": 150,
            "isPinned": true,
            "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-02T00:00:00Z"
          }
        ]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([DanteScript].self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.count, 1)
        XCTAssertNil(decoded[0].deletedAt)
        XCTAssertFalse(decoded[0].isDeleted)
    }

    @MainActor
    func testTwoDeviceBidirectionalSynchronization() async {
        let sharedCloud = InMemoryScriptSyncTransport()
        let macSync = ScriptSyncCoordinator(transport: sharedCloud)
        let iosSync = ScriptSyncCoordinator(transport: sharedCloud)

        let macScript = DanteScript(title: "Written on Mac", pages: ["Mac intro"])
        let iosScript = DanteScript(title: "Written on iPhone", pages: ["iPhone hook"])

        let afterMacPush = await macSync.synchronize(localScripts: [macScript], enabled: true)
        XCTAssertEqual(afterMacPush.count, 1)

        let afterIOSMerge = await iosSync.synchronize(localScripts: [iosScript], enabled: true)
        XCTAssertEqual(afterIOSMerge.count, 2)
        XCTAssertTrue(afterIOSMerge.contains { $0.id == macScript.id })
        XCTAssertTrue(afterIOSMerge.contains { $0.id == iosScript.id })

        let afterMacPull = await macSync.synchronize(localScripts: afterMacPush, enabled: true)
        XCTAssertEqual(afterMacPull.count, 2)
        XCTAssertTrue(afterMacPull.contains { $0.id == iosScript.id })

        if case .idle(let syncedDate) = macSync.status {
            XCTAssertNotNil(syncedDate)
        } else {
            XCTFail("Expected idle synced status, got \(macSync.status)")
        }
    }

    @MainActor
    func testOfflineSyncFallsBackGracefullyWithoutDataLoss() async {
        let offlineCloud = InMemoryScriptSyncTransport(available: false)
        let sync = ScriptSyncCoordinator(transport: offlineCloud)
        let local = [DanteScript(title: "Local Draft", pages: ["Safe offline"])]

        let result = await sync.synchronize(localScripts: local, enabled: true)
        XCTAssertEqual(result, local)
        if case .unavailable = sync.status {
            // expected
        } else {
            XCTFail("Expected unavailable status when transport offline")
        }
    }

    func testFolderMergeNonDestructiveDeleteAndResilientDecoding() throws {
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let folderID = UUID()
        let localFolder = DanteFolder(id: folderID, name: "YouTube", colorToken: .blue, updatedAt: t0)
        let remoteRenamed = DanteFolder(id: folderID, name: "YouTube S4", colorToken: .emerald, updatedAt: t0.addingTimeInterval(30))

        let mergedFolders = DanteFolder.merge(local: [localFolder], remote: [remoteRenamed], now: t0.addingTimeInterval(60))
        XCTAssertEqual(mergedFolders.first?.name, "YouTube S4")
        XCTAssertEqual(mergedFolders.first?.colorToken, .emerald)

        // Orphan folderID resolves cleanly as Unfiled when filtering
        let deletedFolderID = UUID()
        let scriptInDeletedFolder = DanteScript(
            title: "Kept Safe",
            pages: ["Still here"],
            folderID: deletedFolderID,
            tags: ["Sponsor", "Q4"]
        )
        let unfiled = ScriptLibraryPersistence.filtered(
            [scriptInDeletedFolder],
            query: "",
            folderFilter: .unfiled,
            validFolderIDs: [folderID]
        )
        XCTAssertEqual(unfiled.map(\.id), [scriptInDeletedFolder.id])

        // Unknown future FolderColorToken decodes safely to .blue
        let futureFolderJSON = """
        {
          "id": "22222222-3333-4444-5555-666666666666",
          "name": "Future Color",
          "colorToken": "ultraviolet_v99",
          "iconName": "folder.fill",
          "sortOrder": 0,
          "createdAt": "2026-01-01T00:00:00Z",
          "updatedAt": "2026-01-01T00:00:00Z"
        }
        """
        let decoded = try ScriptLibraryJSONCodec.makeDecoder().decode(DanteFolder.self, from: Data(futureFolderJSON.utf8))
        XCTAssertEqual(decoded.colorToken, .blue)
    }

    @MainActor
    func testTwoDeviceFolderTagsAndPageTitlesSynchronization() async {
        let sharedCloud = InMemoryScriptSyncTransport()
        let macSync = ScriptSyncCoordinator(transport: sharedCloud)
        let iosSync = ScriptSyncCoordinator(transport: sharedCloud)

        let project = DanteFolder(name: "Podcast Season 2", colorToken: .amber)
        let macScript = DanteScript(
            title: "Episode 1",
            pages: ["Intro", "Guest Q&A"],
            folderID: project.id,
            tags: ["Audio", "Interview"],
            pageTitles: ["Opening", "Interview"]
        )

        let afterMac = await macSync.synchronize(
            localScripts: [macScript],
            localFolders: [project],
            enabled: true
        )
        XCTAssertEqual(afterMac.folders.count, 1)
        XCTAssertEqual(afterMac.scripts.count, 1)

        let afterIOS = await iosSync.synchronize(
            localScripts: [],
            localFolders: [],
            enabled: true
        )
        XCTAssertEqual(afterIOS.folders.first?.name, "Podcast Season 2")
        XCTAssertEqual(afterIOS.scripts.first?.folderID, project.id)
        XCTAssertEqual(afterIOS.scripts.first?.tags, ["Audio", "Interview"])
        XCTAssertEqual(afterIOS.scripts.first?.pageTitles, ["Opening", "Interview"])
    }

    @MainActor
    private final class FailingFolderPushTransport: ScriptSyncTransport {
        struct SimulatedNetworkError: Error {}
        func isAvailable() async -> Bool { true }
        func fetchAllScripts() async throws -> [DanteScript] { [] }
        func push(scripts: [DanteScript]) async throws {}
        func fetchAllFolders() async throws -> [DanteFolder] { [] }
        func push(folders: [DanteFolder]) async throws { throw SimulatedNetworkError() }
    }

    @MainActor
    func testFolderPushFailureTransitionsStatusToOffline() async {
        let coordinator = ScriptSyncCoordinator(transport: FailingFolderPushTransport())
        let folder = DanteFolder(name: "Client Series", colorToken: .blue)
        let script = DanteScript(title: "Intro", pages: ["Hello"], folderID: folder.id)

        let result = await coordinator.synchronize(
            localScripts: [script],
            localFolders: [folder],
            enabled: true
        )

        XCTAssertEqual(coordinator.status, .offline)
        XCTAssertEqual(result.scripts.count, 1)
        XCTAssertEqual(result.folders.count, 1)
    }

    @MainActor
    func testSteadyStateSyncSkipsRedundantFolderPushes() async {
        let project = DanteFolder(name: "Weekly Vlog", colorToken: .amber)
        let script = DanteScript(title: "Episode 1", pages: ["Opening"], folderID: project.id)
        let transport = InMemoryScriptSyncTransport(initialScripts: [script], initialFolders: [project])
        let coordinator = ScriptSyncCoordinator(transport: transport)

        let first = await coordinator.synchronize(
            localScripts: [script],
            localFolders: [project],
            enabled: true
        )
        XCTAssertEqual(first.folders.count, 1)
        XCTAssertEqual(transport.folderPushCallCount, 0)

        let second = await coordinator.synchronize(
            localScripts: first.scripts,
            localFolders: first.folders,
            enabled: true
        )
        XCTAssertEqual(second.folders.count, 1)
        XCTAssertEqual(transport.folderPushCallCount, 0)
    }

    @MainActor
    func testCloudKitFolderCachePersistsDeduplicatesAndGatesUpgradeHydration() async throws {
        let suiteName = "dante.tests.cloudkit.foldercache.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let freshTransport = CloudKitScriptSyncTransport(defaults: defaults)
        XCTAssertTrue(freshTransport.needsOneTimeFolderHydration)
        let initialFolders = try await freshTransport.fetchAllFolders()
        XCTAssertTrue(initialFolders.isEmpty)

        // Duplicate folder IDs in UserDefaults JSON must decode safely without trapping.
        let sharedID = UUID()
        let older = DanteFolder(
            id: sharedID,
            name: "Draft",
            colorToken: .slate,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let newer = DanteFolder(
            id: sharedID,
            name: "Season 2",
            colorToken: .amber,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )
        let secondFolder = DanteFolder(name: "Tutorials", colorToken: .emerald)
        let payload = try ScriptLibraryJSONCodec.encode([older, newer, secondFolder])
        defaults.set(payload, forKey: "dante.cloudkit.cachedFolders.v1")

        let decoded = CloudKitScriptSyncTransport.loadCachedFolders(from: defaults)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[sharedID]?.name, "Season 2")
        XCTAssertEqual(decoded[secondFolder.id]?.name, "Tutorials")

        let hydratedTransport = CloudKitScriptSyncTransport(defaults: defaults)
        XCTAssertFalse(hydratedTransport.needsOneTimeFolderHydration)
        let cached = hydratedTransport.cachedRemoteFoldersSnapshot
        XCTAssertEqual(cached.count, 2)
        XCTAssertTrue(cached.contains(where: { $0.id == sharedID && $0.name == "Season 2" }))
        // Under XCTest / unentitled builds, fetchAllFolders() stays safely gated behind containerIfEntitled().
        let gatedRemote = try await hydratedTransport.fetchAllFolders()
        XCTAssertTrue(gatedRemote.isEmpty)
    }

    func testMergeIsStrictlyCommutativeOnIdenticalTimestampTiesAndMonotonicClockAdvances() {
        let id = UUID()
        let sameDate = Date(timeIntervalSince1970: 1_750_000_000.250)
        let alpha = DanteScript(id: id, title: "Alpha Cut", pages: ["First"], updatedAt: sameDate)
        let beta = DanteScript(id: id, title: "Beta Cut", pages: ["Second"], updatedAt: sameDate)

        let ab = DanteScript.merge(local: [alpha], remote: [beta], now: sameDate.addingTimeInterval(10))
        let ba = DanteScript.merge(local: [beta], remote: [alpha], now: sameDate.addingTimeInterval(10))
        XCTAssertEqual(ab, ba)

        // Welcome scripts share a deterministic ID across macOS and iOS so fresh installs never duplicate.
        let macWelcome = DanteScript.welcomeScript(forMac: true)
        let iosWelcome = DanteScript.welcomeScript(forMac: false)
        XCTAssertEqual(macWelcome.id, DanteScript.welcomeScriptID)
        XCTAssertEqual(iosWelcome.id, DanteScript.welcomeScriptID)

        let next = DanteScript.nextMonotonicTimestamp(after: sameDate, now: sameDate.addingTimeInterval(-5))
        XCTAssertGreaterThan(next, sameDate)
    }

    @MainActor
    func testCloudKitSubscriptionRegistrationDeltaOnlyPushAndLoopFreePull() async {
        let sharedCloud = InMemoryScriptSyncTransport()
        let macSuite = "ScriptSyncTests.mac.\(UUID().uuidString)"
        let iosSuite = "ScriptSyncTests.ios.\(UUID().uuidString)"
        let macDefaults = UserDefaults(suiteName: macSuite)!
        let iosDefaults = UserDefaults(suiteName: iosSuite)!
        defer {
            macDefaults.removePersistentDomain(forName: macSuite)
            iosDefaults.removePersistentDomain(forName: iosSuite)
        }

        let macSync = ScriptSyncCoordinator(transport: sharedCloud, baselineDefaults: macDefaults)
        let iosSync = ScriptSyncCoordinator(transport: sharedCloud, baselineDefaults: iosDefaults)

        await macSync.registerSubscriptionIfNeeded(enabled: true)
        await macSync.registerSubscriptionIfNeeded(enabled: true)
        XCTAssertEqual(sharedCloud.subscriptionRegisteredCount, 1)

        let scriptA = DanteScript(title: "Intro", pages: ["Line 1"])
        let afterFirstPush = await macSync.synchronize(localScripts: [scriptA], enabled: true)
        XCTAssertEqual(afterFirstPush.count, 1)
        XCTAssertEqual(sharedCloud.pushCallCount, 1)

        // Second sync with unchanged local state must be delta-only (0 pushes).
        _ = await macSync.synchronize(localScripts: afterFirstPush, enabled: true)
        XCTAssertEqual(sharedCloud.pushCallCount, 1)

        // Remote device pulls via silent-push path without echoing a write back to CloudKit.
        let savesBeforePull = sharedCloud.pushCallCount
        let pullOutcome = await iosSync.pullRemoteChanges(
            snapshotProvider: { [] },
            enabled: true
        )
        XCTAssertEqual(pullOutcome.result, .newData)
        XCTAssertEqual(pullOutcome.scripts.count, 1)
        XCTAssertEqual(sharedCloud.pushCallCount, savesBeforePull)

        // Pulling again with no new remote changes yields .noData.
        let secondPull = await iosSync.pullRemoteChanges(
            snapshotProvider: { pullOutcome.scripts },
            enabled: true
        )
        XCTAssertEqual(secondPull.result, .noData)

        // Account change resets subscription flag so re-registration occurs.
        await macSync.handleAccountChanged()
        await macSync.registerSubscriptionIfNeeded(enabled: true)
        XCTAssertEqual(sharedCloud.subscriptionRegisteredCount, 2)
    }

    func testCloudKitNotificationFilterMatchesDanteSubscriptionIDOnly() {
        XCTAssertEqual(CloudKitScriptSyncTransport.databaseSubscriptionID, "dante-private-db-changes")
        let unrelated: [AnyHashable: Any] = ["aps": ["alert": "Hello"]]
        XCTAssertFalse(CloudKitScriptSyncTransport.isScriptSyncNotification(unrelated))
        XCTAssertTrue(CloudKitScriptSyncTransport.isPreviewOrTestEnvironment())
    }

    @MainActor
    func testChangeTokenExpiryFallsBackToFullSnapshotAndPartialPushFailurePreservesRetry() async {
        let sharedCloud = InMemoryScriptSyncTransport()
        let suite = "ScriptSyncTests.edge.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let remoteScript = DanteScript(title: "Remote Full Snapshot", pages: ["Body"])
        sharedCloud.seedRemote([remoteScript])
        sharedCloud.simulateChangeTokenExpiryOnce = true

        let sync = ScriptSyncCoordinator(transport: sharedCloud, baselineDefaults: defaults)
        let localOK = DanteScript(title: "Local OK", pages: ["Saved"])
        let localFail = DanteScript(title: "Local Transient Failure", pages: ["Retry me"])
        sharedCloud.failingPushIDs = [localFail.id]

        let firstResult = await sync.synchronize(localScripts: [localOK, localFail], enabled: true)
        XCTAssertTrue(firstResult.contains(where: { $0.id == remoteScript.id }))
        XCTAssertTrue(firstResult.contains(where: { $0.id == localOK.id }))
        XCTAssertTrue(firstResult.contains(where: { $0.id == localFail.id }))
        XCTAssertEqual(sharedCloud.pushCallCount, 1)

        // Clear transient failure; next sync must retry ONLY localFail (not localOK).
        sharedCloud.failingPushIDs = []
        let secondResult = await sync.synchronize(localScripts: firstResult, enabled: true)
        XCTAssertEqual(sharedCloud.pushCallCount, 2)
        let secondBatchIDs = Set((sharedCloud.pushedScriptBatches.last ?? []).map(\.id))
        XCTAssertEqual(secondBatchIDs, [localFail.id])
        XCTAssertTrue(secondResult.contains(where: { $0.id == localFail.id }))
    }

    @MainActor
    func testCoalescedSyncCarriesOverPassOneRemoteAndPropagatesServerWinningConflicts() async {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let sharedCloud = InMemoryScriptSyncTransport()
        let suite = "ScriptSyncTests.coalesce.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let conflictID = UUID()
        let remotePassOneOnly = DanteScript(
            title: "Delta Pass 1",
            pages: ["Arrived during first fetch"],
            updatedAt: baseDate.addingTimeInterval(20)
        )
        let serverNewer = DanteScript(
            id: conflictID,
            title: "Server Winner",
            pages: ["Newer on server"],
            updatedAt: baseDate.addingTimeInterval(120)
        )
        let localOlder = DanteScript(
            id: conflictID,
            title: "Stale Local",
            pages: ["Older local edit"],
            updatedAt: baseDate
        )
        let concurrentEdit = DanteScript(
            title: "Concurrent Local Edit",
            pages: ["Typed mid-sync"],
            updatedAt: baseDate.addingTimeInterval(30)
        )

        // Seed only remotePassOneOnly for Pass 1 delta.
        sharedCloud.seedRemote([remotePassOneOnly], markAsDelta: true)
        let sync = ScriptSyncCoordinator(transport: sharedCloud, baselineDefaults: defaults)

        var coalescedTask: Task<[DanteScript], Never>?
        var triggerOnce = false
        sharedCloud.onBeforeFetch = {
            guard !triggerOnce else { return }
            triggerOnce = true
            // Queue a coalesced sync while Pass 1 is still fetching.
            coalescedTask = Task { @MainActor in
                await sync.synchronize(localScripts: [localOlder, concurrentEdit], enabled: true)
            }
            await Task.yield()
        }
        // Seed a strictly newer server version right before push so pushWithResult
        // exercises the resolvedServerWinners conflict propagation path.
        var seededConflict = false
        sharedCloud.onBeforePush = {
            guard !seededConflict else { return }
            seededConflict = true
            sharedCloud.seedRemote([serverNewer], markAsDelta: false)
        }

        let passOneResult = await sync.synchronize(localScripts: [localOlder], enabled: true)
        let finalResult = await coalescedTask?.value ?? passOneResult

        // Pass 1 remote script must NOT be dropped by Pass 2's stale local snapshot.
        XCTAssertTrue(finalResult.contains(where: { $0.id == remotePassOneOnly.id }))
        XCTAssertTrue(finalResult.contains(where: { $0.id == concurrentEdit.id }))
        // Server-winning version must be propagated back into finalResult.
        XCTAssertEqual(finalResult.first(where: { $0.id == conflictID })?.title, "Server Winner")
    }

    @MainActor
    func testScriptLibraryStoreMergeFromLANAppliesUpdatesAndBumpsRevision() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteStoreLANTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let persistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))
        let store = ScriptLibraryStore(
            persistence: persistence,
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport(available: false))
        )

        let initialRevision = store.remoteReloadRevision
        let remoteScript = DanteScript(
            title: "From iPhone over Wi-Fi",
            pages: ["Line 1", "Line 2"]
        )
        let firstMerge = store.mergeFromLAN(remoteScripts: [remoteScript])
        XCTAssertTrue(firstMerge.didChange)
        XCTAssertTrue(firstMerge.scripts.contains(where: { $0.id == remoteScript.id }))
        XCTAssertTrue(store.scripts.contains(where: { $0.id == remoteScript.id }))

        // Editing the currently selected active script from LAN must bump remoteReloadRevision.
        var editedActive = try XCTUnwrap(store.activeScript)
        editedActive.pages = ["Updated active page from iPhone"]
        editedActive.updatedAt = DanteScript.nextMonotonicTimestamp(after: editedActive.syncTimestamp)
        let secondMerge = store.mergeFromLAN(remoteScripts: [editedActive])
        XCTAssertTrue(secondMerge.didChange)
        XCTAssertGreaterThan(store.remoteReloadRevision, initialRevision)
        XCTAssertEqual(store.activeScript?.pages, ["Updated active page from iPhone"])
    }
}
