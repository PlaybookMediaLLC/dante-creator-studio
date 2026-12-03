//
//  ScriptTrashTests.swift
//  TextreamTests
//
//  Comprehensive tests for Issue #146 D1 (PR-1.1):
//  - Recently Deleted soft-delete, 30-day countdown, and restore with RehearsalSessionStore preservation.
//  - Scrubbed monotonic `purgedAt` permanent delete preventing CloudKit & LAN v1.14.0 resurrection.
//  - Variant locale-collision unlinking and orphaned-folder cleanup on restore.
//  - `SyncedScriptFingerprint` / `canonicalTieBreakerKey` byte-for-byte parity when `purgedAt == nil`.
//  - `StudioRemotePayloadValidator` duplicate script UUID rejection (`.duplicateScriptID`).
//  - `RehearsalSessionStore` read-error safety, batched no-op short-circuits, and retry ledger.
//  - Monotonic folder LWW timestamps.
//

import XCTest
@testable import Textream

final class ScriptTrashTests: XCTestCase {

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-trash-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSampleRehearsalRecord(scriptID: UUID, title: String = "Test") -> RehearsalSessionRecord {
        let metrics = RehearsalTurnMetrics(
            totalSpokenWords: 40,
            recognizedWordsCount: 39,
            userConfirmedWordsCount: 1,
            observedWPM: 133,
            targetWPM: 140,
            durationSeconds: 18,
            retakeCount: 0,
            longestPauseSeconds: 0.4,
            unmatchedWords: [],
            paceShifts: [],
            optInTelemetry: nil
        )
        return RehearsalSessionRecord(
            scriptID: scriptID,
            scriptTitle: title,
            mode: .fullRead,
            voiceID: "system",
            speakingRate: 1.0,
            metrics: metrics
        )
    }

    @MainActor
    func testSoftDeleteAndRestorePreservesRehearsalSessions() throws {
        let tempDir = try makeTempDir("soft-restore")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let libraryURL = tempDir.appendingPathComponent("scripts.json")
        let rehearsalDir = tempDir.appendingPathComponent("Rehearsals", isDirectory: true)
        let rehearsalStore = RehearsalSessionStore(directoryURL: rehearsalDir)

        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: libraryURL),
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport(available: false)),
            notifyService: false,
            rehearsalDirectoryURL: rehearsalDir
        )

        let created = store.createScript(title: "Creator Deep Dive", pages: ["Opening hook and main story."])
        XCTAssertTrue(rehearsalStore.save(makeSampleRehearsalRecord(scriptID: created.id, title: created.title)))
        XCTAssertEqual(rehearsalStore.sessions(forScriptID: created.id).count, 1)

        store.deleteScript(id: created.id)
        XCTAssertFalse(store.scripts.contains(where: { $0.id == created.id }))
        XCTAssertEqual(store.recentlyDeletedScripts.count, 1)
        XCTAssertEqual(store.recentlyDeletedScripts.first?.id, created.id)
        XCTAssertEqual(store.recentlyDeletedScripts.first?.daysRemaining, 30)
        // Rehearsal sessions survive soft-delete
        XCTAssertEqual(rehearsalStore.sessions(forScriptID: created.id).count, 1)

        let outcome = store.restoreScript(id: created.id)
        XCTAssertEqual(outcome.restoredScript?.id, created.id)
        XCTAssertTrue(store.scripts.contains(where: { $0.id == created.id }))
        XCTAssertTrue(store.recentlyDeletedScripts.isEmpty)
        XCTAssertEqual(rehearsalStore.sessions(forScriptID: created.id).count, 1)
    }

    @MainActor
    func testPermanentDeleteScrubsContentAndPreventsCloudKitAndLANResurrection() throws {
        let tempDir = try makeTempDir("perm-purge")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let libraryURL = tempDir.appendingPathComponent("scripts.json")
        let rehearsalDir = tempDir.appendingPathComponent("Rehearsals", isDirectory: true)
        let rehearsalStore = RehearsalSessionStore(directoryURL: rehearsalDir)

        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: libraryURL),
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport(available: false)),
            notifyService: false,
            rehearsalDirectoryURL: rehearsalDir
        )

        let secret = store.createScript(
            title: "Confidential Launch",
            pages: ["Top secret product specs."],
            tags: ["Confidential"]
        )
        XCTAssertTrue(rehearsalStore.save(makeSampleRehearsalRecord(scriptID: secret.id, title: secret.title)))
        let stalePeerActiveCopy = secret

        store.deleteScript(id: secret.id)
        let stalePeerSoftDeletedCopy = store.allScriptsSnapshot.first(where: { $0.id == secret.id })!

        store.permanentlyDeleteScript(id: secret.id)

        // Hidden from both active scripts and Recently Deleted
        XCTAssertFalse(store.scripts.contains(where: { $0.id == secret.id }))
        XCTAssertFalse(store.recentlyDeletedScripts.contains(where: { $0.id == secret.id }))

        // Underlying tombstone is scrubbed and marked permanently deleted
        let purged = try XCTUnwrap(store.allScriptsSnapshot.first(where: { $0.id == secret.id }))
        XCTAssertTrue(purged.isDeleted)
        XCTAssertTrue(purged.isPermanentlyDeleted)
        XCTAssertEqual(purged.title, "")
        XCTAssertEqual(purged.pages, [""])
        XCTAssertTrue(purged.tags.isEmpty)

        // Stale LAN peer holding active or soft-deleted copy MUST NOT resurrect it
        _ = store.mergeFromLAN(remoteScripts: [stalePeerActiveCopy])
        XCTAssertFalse(store.scripts.contains(where: { $0.id == secret.id }))
        XCTAssertFalse(store.recentlyDeletedScripts.contains(where: { $0.id == secret.id }))

        _ = store.mergeFromLAN(remoteScripts: [stalePeerSoftDeletedCopy])
        XCTAssertFalse(store.scripts.contains(where: { $0.id == secret.id }))
        XCTAssertFalse(store.recentlyDeletedScripts.contains(where: { $0.id == secret.id }))

        // Stale CloudKit/LWW merge against v1.14.0 peer also scrubs the peer without resurrection
        let peerMerged = DanteScript.merge(local: [stalePeerActiveCopy], remote: [purged])
        let peerRecord = try XCTUnwrap(peerMerged.first(where: { $0.id == secret.id }))
        XCTAssertTrue(peerRecord.isDeleted)
        XCTAssertEqual(peerRecord.title, "")
        XCTAssertEqual(peerRecord.pages, [""])
    }

    func testRestoreResolvesVariantLocaleCollisionAndOrphanedFolder() {
        let deletedFolderID = UUID()
        let activeFolderID = UUID()
        let groupID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let activeEN = DanteScript(
            id: UUID(),
            title: "Launch Video",
            pages: ["English active"],
            createdAt: baseDate,
            updatedAt: baseDate,
            folderID: activeFolderID,
            localeIdentifier: "en-US",
            linkedVariantGroupID: groupID
        )
        let recreatedES = DanteScript(
            id: UUID(),
            title: "Launch Video",
            pages: ["Spanish recreated"],
            createdAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(5),
            folderID: activeFolderID,
            localeIdentifier: "es-ES",
            linkedVariantGroupID: groupID
        )
        let trashedES = DanteScript(
            id: UUID(),
            title: "Launch Video",
            pages: ["Spanish old"],
            createdAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(2),
            deletedAt: baseDate.addingTimeInterval(2),
            folderID: deletedFolderID,
            localeIdentifier: "es-ES",
            linkedVariantGroupID: groupID
        )

        var allScripts = [activeEN, recreatedES, trashedES]
        let outcome = ScriptTrashOperations.restore(
            id: trashedES.id,
            in: &allScripts,
            validFolderIDs: [activeFolderID],
            fallbackLocale: "en-US",
            now: baseDate.addingTimeInterval(10)
        )

        XCTAssertNotNil(outcome.restoredScript)
        XCTAssertTrue(outcome.didUnlinkCollidingVariant)
        XCTAssertTrue(outcome.didResetDeletedFolder)
        XCTAssertNil(outcome.restoredScript?.linkedVariantGroupID)
        XCTAssertNil(outcome.restoredScript?.folderID)
        XCTAssertFalse(outcome.restoredScript?.isDeleted ?? true)
    }

    func testCanonicalTieBreakerKeyUnchangedWhenPurgedAtIsNil() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let script = DanteScript(
            title: "Parity Check",
            pages: ["Line 1"],
            createdAt: now,
            updatedAt: now
        )
        XCTAssertNil(script.purgedAt)
        XCTAssertFalse(script.canonicalTieBreakerKey.contains("\u{1E}pg:"))

        var purged = script
        purged.deletedAt = now
        purged.purgedAt = now
        XCTAssertTrue(purged.canonicalTieBreakerKey.contains("\u{1E}pg:"))
    }

    func testLANValidatorRejectsDuplicateScriptIDsAndForwardsPurgedAt() {
        let now = Date()
        let sharedID = UUID()
        let s1 = DanteScript(id: sharedID, title: "A", pages: ["One"], createdAt: now, updatedAt: now)
        let s2 = DanteScript(id: sharedID, title: "B", pages: ["Two"], createdAt: now, updatedAt: now)

        let dupResult = StudioRemotePayloadValidator.validateSyncScripts([s1, s2], now: now)
        switch dupResult {
        case .failure(let error):
            XCTAssertEqual(error, .duplicateScriptID)
        case .success:
            XCTFail("Expected duplicateScriptID rejection")
        }

        let future = now.addingTimeInterval(3600)
        let purged = DanteScript(
            id: UUID(),
            title: "",
            pages: [""],
            createdAt: now,
            updatedAt: future,
            deletedAt: future,
            purgedAt: future
        )
        let validResult = StudioRemotePayloadValidator.validateSyncScripts([purged], now: now)
        switch validResult {
        case .success(let scripts):
            XCTAssertEqual(scripts.count, 1)
            XCTAssertNotNil(scripts[0].purgedAt)
            XCTAssertLessThanOrEqual(
                scripts[0].purgedAt!.timeIntervalSince(now),
                StudioBonjour.maxFutureClockSkewSeconds + 0.01
            )
        case .failure(let error):
            XCTFail("Unexpected validation failure: \(error)")
        }
    }

    func testRehearsalSessionStoreReadErrorSafetyNoOpShortCircuitAndRetryLedger() throws {
        let tempDir = try makeTempDir("rehearsal-safety")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = RehearsalSessionStore(directoryURL: tempDir)
        let sessionsURL = tempDir.appendingPathComponent("sessions.json")

        // No-op when sessions.json doesn't exist: must NOT create an empty file
        XCTAssertTrue(store.deleteSessions(forScriptIDs: [UUID(), UUID()]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionsURL.path))

        // Corrupt JSON must fail closed without overwriting sessions.json with []
        try Data("{corrupt-json".utf8).write(to: sessionsURL)
        let targetID = UUID()
        XCTAssertFalse(store.deleteSessions(forScriptIDs: [targetID]))
        let rawAfterFailure = try String(contentsOf: sessionsURL, encoding: .utf8)
        XCTAssertEqual(rawAfterFailure, "{corrupt-json")

        // Retry ledger records failed purge ID and drains cleanly once readable again
        XCTAssertFalse(store.drainPendingPurges(adding: [targetID]))
        try FileManager.default.removeItem(at: sessionsURL)
        let keeperID = UUID()
        XCTAssertTrue(store.save(makeSampleRehearsalRecord(scriptID: targetID, title: "Gone")))
        XCTAssertTrue(store.save(makeSampleRehearsalRecord(scriptID: keeperID, title: "Keep")))

        XCTAssertTrue(store.drainPendingPurges())
        XCTAssertTrue(store.sessions(forScriptID: targetID).isEmpty)
        XCTAssertEqual(store.sessions(forScriptID: keeperID).count, 1)
    }

    @MainActor
    func testFolderCRUDUsesMonotonicTimestampsAgainstFutureSkew() throws {
        let tempDir = try makeTempDir("folder-monotonic")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let libraryURL = tempDir.appendingPathComponent("scripts.json")
        let persistence = ScriptLibraryPersistence(fileURL: libraryURL)
        let future = Date().addingTimeInterval(600)
        let seededFolder = DanteFolder(name: "Future Folder", createdAt: future, updatedAt: future)
        persistence.saveFolders([seededFolder])

        let store = ScriptLibraryStore(
            persistence: persistence,
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport(available: false)),
            notifyService: false
        )

        store.renameFolder(id: seededFolder.id, to: "Renamed Folder")
        let renamed = try XCTUnwrap(store.folders.first(where: { $0.id == seededFolder.id }))
        XCTAssertGreaterThan(renamed.updatedAt, future)

        let beforeDelete = renamed.updatedAt
        store.deleteFolder(id: seededFolder.id)
        let savedFolders = persistence.loadFolders()
        let deleted = try XCTUnwrap(savedFolders.first(where: { $0.id == seededFolder.id }))
        XCTAssertTrue(deleted.isDeleted)
        XCTAssertGreaterThan(deleted.syncTimestamp, beforeDelete)
    }
}
