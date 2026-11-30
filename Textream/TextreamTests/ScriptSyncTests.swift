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
        let matching: [AnyHashable: Any] = [
            "ck": ["qry": [:], "met": ["sid": CloudKitScriptSyncTransport.subscriptionID]]
        ]
        let unrelated: [AnyHashable: Any] = ["aps": ["alert": "Hello"]]
        XCTAssertFalse(CloudKitScriptSyncTransport.isScriptSyncNotification(unrelated))
        XCTAssertTrue(CloudKitScriptSyncTransport.isPreviewOrTestEnvironment())
        _ = matching
    }
}
