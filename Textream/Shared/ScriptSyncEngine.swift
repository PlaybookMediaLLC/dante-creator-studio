//
//  ScriptSyncEngine.swift
//  Dante for Creators
//
//  Cross-device iCloud (CloudKit private database) script synchronization engine
//  with CKDatabaseSubscription real-time push sync, CKServerChangeToken delta
//  fetching, deterministic last-write-wins merging, runtime entitlement safety
//  for Developer ID DMG builds, and a shared LANScriptSyncBridge contract for
//  local Wi-Fi Bonjour sync.
//

import Foundation
#if canImport(CloudKit)
@preconcurrency import CloudKit
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if os(macOS)
import Security
#endif

nonisolated enum ScriptSyncChannel: String, Equatable, Sendable {
    case iCloud
    case localWiFi
}

nonisolated enum BackgroundPullResult: Equatable, Sendable {
    case newData
    case noData
    case failed
}

nonisolated enum ScriptSyncAvailability: Equatable, Sendable {
    case available
    case temporarilyUnavailable
    case unavailable(String)
}

nonisolated enum ScriptSyncStatus: Equatable, Sendable {
    case disabled
    case idle(lastSynced: Date?)
    case syncing
    case offline
    case unavailable(String)

    var label: String {
        switch self {
        case .disabled:
            return "iCloud Off"
        case .idle(let date):
            if date != nil {
                return "Synced"
            }
            return "iCloud Ready"
        case .syncing:
            return "Syncing…"
        case .offline:
            return "Offline"
        case .unavailable:
            return "Local Only"
        }
    }

    var systemImage: String {
        switch self {
        case .disabled:    return "icloud.slash"
        case .idle:        return "icloud"
        case .syncing:     return "arrow.triangle.2.circlepath.icloud"
        case .offline:     return "icloud.slash"
        case .unavailable: return "internaldrive"
        }
    }
}

nonisolated struct ScriptZoneChangesResult: Equatable, Sendable {
    let changedScripts: [DanteScript]
    let deletedScriptIDs: [UUID]
    let isFullSnapshot: Bool

    init(
        changedScripts: [DanteScript],
        deletedScriptIDs: [UUID] = [],
        isFullSnapshot: Bool
    ) {
        self.changedScripts = changedScripts
        self.deletedScriptIDs = deletedScriptIDs
        self.isFullSnapshot = isFullSnapshot
    }
}

nonisolated struct ScriptPushResult: Equatable, Sendable {
    let savedIDs: Set<UUID>
    let failedCount: Int
    let resolvedServerWinners: [DanteScript]

    init(
        savedIDs: Set<UUID>,
        failedCount: Int,
        resolvedServerWinners: [DanteScript] = []
    ) {
        self.savedIDs = savedIDs
        self.failedCount = failedCount
        self.resolvedServerWinners = resolvedServerWinners
    }

    var allSucceeded: Bool { failedCount == 0 }
}

nonisolated struct ScriptLibrarySyncSnapshot: Equatable, Sendable {
    let scripts: [DanteScript]
    let folders: [DanteFolder]
    let snippets: [StudioSnippet]

    nonisolated init(
        scripts: [DanteScript],
        folders: [DanteFolder],
        snippets: [StudioSnippet] = []
    ) {
        self.scripts = scripts
        self.folders = folders
        self.snippets = snippets
    }
}

/// Platform-agnostic 1-RTT local Wi-Fi Bonjour sync bridge implemented by
/// `StudioRemoteClient` on iOS/iPadOS and mockable in both macOS and iOS tests.
@MainActor
protocol LANScriptSyncBridge: AnyObject, Sendable {
    var isLANSyncReady: Bool { get }
    var connectedHostDisplayName: String? { get }
    func syncScripts(localScripts: [DanteScript]) async throws -> [DanteScript]
    func syncLibrary(
        localScripts: [DanteScript],
        localSnippets: [StudioSnippet]
    ) async throws -> (scripts: [DanteScript], snippets: [StudioSnippet]?)
}

extension LANScriptSyncBridge {
    func syncLibrary(
        localScripts: [DanteScript],
        localSnippets: [StudioSnippet]
    ) async throws -> (scripts: [DanteScript], snippets: [StudioSnippet]?) {
        let scripts = try await syncScripts(localScripts: localScripts)
        return (scripts: scripts, snippets: nil)
    }
}

nonisolated struct ThumbnailPushOutcome: Equatable, Sendable {
    var uploadedIDs: Set<String>
    var nonFatalSkippedIDs: Set<String>
    var schemaUnavailableIDs: Set<String>

    nonisolated init(
        uploadedIDs: Set<String> = [],
        nonFatalSkippedIDs: Set<String> = [],
        schemaUnavailableIDs: Set<String> = []
    ) {
        self.uploadedIDs = uploadedIDs
        self.nonFatalSkippedIDs = nonFatalSkippedIDs
        self.schemaUnavailableIDs = schemaUnavailableIDs
    }

    nonisolated mutating func formUnion(_ other: ThumbnailPushOutcome) {
        uploadedIDs.formUnion(other.uploadedIDs)
        nonFatalSkippedIDs.formUnion(other.nonFatalSkippedIDs)
        schemaUnavailableIDs.formUnion(other.schemaUnavailableIDs)
    }
}

@MainActor
protocol ScriptSyncTransport: Sendable {
    func isAvailable() async -> Bool
    func availability() async -> ScriptSyncAvailability
    func fetchAllScripts() async throws -> [DanteScript]
    func fetchChanges() async throws -> ScriptZoneChangesResult
    func push(scripts: [DanteScript]) async throws
    func pushWithResult(scripts: [DanteScript]) async throws -> ScriptPushResult
    func ensureSubscription() async throws
    func deleteExpiredRecords(ids: [UUID]) async throws
    func resetAccountState() async
    func fetchAllFolders() async throws -> [DanteFolder]
    func push(folders: [DanteFolder]) async throws
    func fetchAllSnippets() async throws -> [StudioSnippet]
    func push(snippets: [StudioSnippet]) async throws
    func fetchSnapshot() async throws -> ScriptLibrarySyncSnapshot
    func pushThumbnails(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        forceVerify: Bool
    ) async throws -> Set<String>
    func pushThumbnailsWithOutcome(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        forceVerify: Bool
    ) async throws -> ThumbnailPushOutcome
    func fetchThumbnails(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        keepingReferencedIDs: Set<String>?
    ) async throws -> Set<String>
    func deleteOrphanedThumbnails(assetIDs: Set<String>) async throws -> Set<String>
    func consumePendingCoordinatorStateReset() async -> Bool
}

extension ScriptSyncTransport {
    func availability() async -> ScriptSyncAvailability {
        await isAvailable() ? .available : .unavailable(ScriptSyncCoordinator.defaultUnavailableMessage())
    }

    func fetchChanges() async throws -> ScriptZoneChangesResult {
        let scripts = try await fetchAllScripts()
        return ScriptZoneChangesResult(changedScripts: scripts, deletedScriptIDs: [], isFullSnapshot: true)
    }

    func pushWithResult(scripts: [DanteScript]) async throws -> ScriptPushResult {
        try await push(scripts: scripts)
        return ScriptPushResult(savedIDs: Set(scripts.map(\.id)), failedCount: 0)
    }

    func ensureSubscription() async throws {}
    func deleteExpiredRecords(ids: [UUID]) async throws {}
    func resetAccountState() async {}
    func fetchAllFolders() async throws -> [DanteFolder] { [] }
    func push(folders: [DanteFolder]) async throws {}
    func fetchAllSnippets() async throws -> [StudioSnippet] { [] }
    func push(snippets: [StudioSnippet]) async throws {}
    func fetchSnapshot() async throws -> ScriptLibrarySyncSnapshot {
        let scripts = try await fetchAllScripts()
        let folders = try await fetchAllFolders()
        let snippets = try await fetchAllSnippets()
        return ScriptLibrarySyncSnapshot(scripts: scripts, folders: folders, snippets: snippets)
    }
    func pushThumbnails(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        forceVerify: Bool
    ) async throws -> Set<String> { [] }
    func pushThumbnails(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore
    ) async throws -> Set<String> {
        try await pushThumbnails(assetIDs: assetIDs, thumbnailStore: thumbnailStore, forceVerify: false)
    }
    func pushThumbnailsWithOutcome(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        forceVerify: Bool
    ) async throws -> ThumbnailPushOutcome {
        let uploaded = try await pushThumbnails(
            assetIDs: assetIDs,
            thumbnailStore: thumbnailStore,
            forceVerify: forceVerify
        )
        return ThumbnailPushOutcome(uploadedIDs: uploaded)
    }
    func fetchThumbnails(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        keepingReferencedIDs: Set<String>?
    ) async throws -> Set<String> { [] }
    func fetchThumbnails(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore
    ) async throws -> Set<String> {
        try await fetchThumbnails(assetIDs: assetIDs, thumbnailStore: thumbnailStore, keepingReferencedIDs: nil)
    }
    func deleteOrphanedThumbnails(assetIDs: Set<String>) async throws -> Set<String> { [] }
    func consumePendingCoordinatorStateReset() async -> Bool { false }
}

/// Deterministic in-memory transport used by automated unit tests to simulate
/// bidirectional CloudKit sync, delta fetches, subscription registration,
/// token-expiry fallback, and partial push failures without requiring an Apple ID.
@MainActor
final class InMemoryScriptSyncTransport: ScriptSyncTransport {
    private var storage: [UUID: DanteScript] = [:]
    private var folderStorage: [UUID: DanteFolder] = [:]
    private var snippetStorage: [UUID: StudioSnippet] = [:]
    private var thumbnailStorage: [String: Data] = [:]
    private var available: Bool
    private var hasRegisteredSubscription = false
    var availabilityOverride: ScriptSyncAvailability?
    var pendingDeltaChangedIDs: Set<UUID>?
    var pendingDeletedRecordIDs: [UUID] = []
    var simulateChangeTokenExpiryOnce = false
    var failingPushIDs: Set<UUID> = []
    var failingThumbnailPushIDs: Set<String> = []
    var failingThumbnailFetchIDs: Set<String> = []
    var simulateUnknownItemThumbnailSchema = false
    var simulatedAccountOrZoneResetPending = false
    var onBeforeFetch: (() async -> Void)?
    var onBeforePush: (() -> Void)?

    private(set) var subscriptionRegisteredCount = 0
    private(set) var pushCallCount = 0
    private(set) var folderPushCallCount = 0
    private(set) var snippetPushCallCount = 0
    private(set) var thumbnailPushCallCount = 0
    private(set) var thumbnailFetchCallCount = 0
    private(set) var lastPushThumbnailsForceVerify = false
    private(set) var lastFetchThumbnailsKeepingReferencedIDs: Set<String>?
    private(set) var pushedScriptBatches: [[DanteScript]] = []
    private(set) var lastPushedFolders: [DanteFolder] = []
    private(set) var lastPushedSnippets: [StudioSnippet] = []
    private(set) var expiredDeletedIDs: [UUID] = []
    private(set) var deletedThumbnailIDs: [String] = []
    private(set) var accountResetCount = 0

    init(
        initialScripts: [DanteScript] = [],
        initialFolders: [DanteFolder] = [],
        initialSnippets: [StudioSnippet] = [],
        initialThumbnails: [String: Data] = [:],
        available: Bool = true
    ) {
        self.available = available
        for script in initialScripts {
            storage[script.id] = script
        }
        for folder in initialFolders {
            folderStorage[folder.id] = folder
        }
        for snippet in initialSnippets {
            snippetStorage[snippet.id] = snippet
        }
        self.thumbnailStorage = initialThumbnails
    }

    func seedRemoteThumbnail(assetID: String, data: Data) {
        thumbnailStorage[assetID] = data
    }

    func storedThumbnail(assetID: String) -> Data? {
        thumbnailStorage[assetID]
    }

    func setAvailable(_ value: Bool) {
        available = value
    }

    func seedRemote(_ scripts: [DanteScript], markAsDelta: Bool = false) {
        var changed: Set<UUID> = []
        for script in scripts {
            storage[script.id] = script
            changed.insert(script.id)
        }
        if markAsDelta {
            pendingDeltaChangedIDs = (pendingDeltaChangedIDs ?? []).union(changed)
        }
    }

    func seedRemoteSnippets(_ snippets: [StudioSnippet]) {
        for snippet in snippets {
            snippetStorage[snippet.id] = snippet
        }
    }

    func removeRemoteHard(id: UUID) {
        storage.removeValue(forKey: id)
        pendingDeletedRecordIDs.append(id)
    }

    func storedScripts() -> [DanteScript] {
        Array(storage.values)
    }

    func storedFolders() -> [DanteFolder] {
        Array(folderStorage.values)
    }

    func storedSnippets() -> [StudioSnippet] {
        Array(snippetStorage.values)
    }

    func fetchAllFolders() async throws -> [DanteFolder] {
        Array(folderStorage.values)
    }

    func push(folders: [DanteFolder]) async throws {
        folderPushCallCount += 1
        lastPushedFolders = folders
        for folder in folders {
            folderStorage[folder.id] = folder
        }
    }

    func fetchAllSnippets() async throws -> [StudioSnippet] {
        Array(snippetStorage.values)
    }

    func push(snippets: [StudioSnippet]) async throws {
        guard await isAvailable() else {
            throw NSError(domain: "DanteSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        snippetPushCallCount += 1
        lastPushedSnippets = snippets
        let merged = StudioSnippet.merge(local: Array(snippetStorage.values), remote: snippets)
        snippetStorage.removeAll(keepingCapacity: true)
        for snippet in merged {
            snippetStorage[snippet.id] = snippet
        }
    }

    func isAvailable() async -> Bool {
        if let availabilityOverride {
            return availabilityOverride == .available
        }
        return available
    }

    func availability() async -> ScriptSyncAvailability {
        if let availabilityOverride {
            return availabilityOverride
        }
        return available ? .available : .unavailable(ScriptSyncCoordinator.defaultUnavailableMessage())
    }

    func ensureSubscription() async throws {
        guard await isAvailable(), !hasRegisteredSubscription else { return }
        hasRegisteredSubscription = true
        subscriptionRegisteredCount += 1
    }

    func fetchAllScripts() async throws -> [DanteScript] {
        if let onBeforeFetch {
            await onBeforeFetch()
        }
        guard await isAvailable() else {
            throw NSError(domain: "DanteSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        pendingDeltaChangedIDs = nil
        pendingDeletedRecordIDs.removeAll()
        return Array(storage.values)
    }

    func fetchChanges() async throws -> ScriptZoneChangesResult {
        if let onBeforeFetch {
            await onBeforeFetch()
        }
        guard await isAvailable() else {
            throw NSError(domain: "DanteSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        if simulateChangeTokenExpiryOnce {
            simulateChangeTokenExpiryOnce = false
            pendingDeltaChangedIDs = nil
            pendingDeletedRecordIDs.removeAll()
            return ScriptZoneChangesResult(
                changedScripts: Array(storage.values),
                deletedScriptIDs: [],
                isFullSnapshot: true
            )
        }
        if let deltaIDs = pendingDeltaChangedIDs {
            pendingDeltaChangedIDs = nil
            let deleted = pendingDeletedRecordIDs
            pendingDeletedRecordIDs.removeAll()
            let changed = deltaIDs.compactMap { storage[$0] }
            return ScriptZoneChangesResult(
                changedScripts: changed,
                deletedScriptIDs: deleted,
                isFullSnapshot: false
            )
        }
        let deleted = pendingDeletedRecordIDs
        pendingDeletedRecordIDs.removeAll()
        if !deleted.isEmpty {
            return ScriptZoneChangesResult(
                changedScripts: [],
                deletedScriptIDs: deleted,
                isFullSnapshot: false
            )
        }
        return ScriptZoneChangesResult(
            changedScripts: Array(storage.values),
            deletedScriptIDs: [],
            isFullSnapshot: true
        )
    }

    func push(scripts: [DanteScript]) async throws {
        _ = try await pushWithResult(scripts: scripts)
    }

    func pushWithResult(scripts: [DanteScript]) async throws -> ScriptPushResult {
        onBeforePush?()
        guard await isAvailable() else {
            throw NSError(domain: "DanteSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        pushCallCount += 1
        pushedScriptBatches.append(scripts)

        var savedIDs: Set<UUID> = []
        var failedCount = 0
        var accepted: [DanteScript] = []
        var serverWinners: [DanteScript] = []

        for script in scripts {
            if failingPushIDs.contains(script.id) {
                failedCount += 1
            } else {
                if let existing = storage[script.id] {
                    let resolved = DanteScript.merge(local: [script], remote: [existing])
                        .first(where: { $0.id == script.id }) ?? script
                    if resolved == existing && resolved != script {
                        savedIDs.insert(script.id)
                        serverWinners.append(existing)
                        continue
                    }
                }
                accepted.append(script)
                savedIDs.insert(script.id)
            }
        }

        if !accepted.isEmpty {
            let merged = DanteScript.merge(local: Array(storage.values), remote: accepted)
            storage.removeAll(keepingCapacity: true)
            for script in merged {
                storage[script.id] = script
            }
        }
        return ScriptPushResult(
            savedIDs: savedIDs,
            failedCount: failedCount,
            resolvedServerWinners: serverWinners
        )
    }

    func deleteExpiredRecords(ids: [UUID]) async throws {
        expiredDeletedIDs.append(contentsOf: ids)
        for id in ids {
            storage.removeValue(forKey: id)
        }
    }

    func pushThumbnails(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        forceVerify: Bool
    ) async throws -> Set<String> {
        try await pushThumbnailsWithOutcome(
            assetIDs: assetIDs,
            thumbnailStore: thumbnailStore,
            forceVerify: forceVerify
        ).uploadedIDs
    }

    func pushThumbnailsWithOutcome(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        forceVerify: Bool
    ) async throws -> ThumbnailPushOutcome {
        guard await isAvailable() else {
            throw NSError(domain: "DanteSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        guard !assetIDs.isEmpty else { return ThumbnailPushOutcome() }
        thumbnailPushCallCount += 1
        lastPushThumbnailsForceVerify = forceVerify
        let validIDs = Set(assetIDs.compactMap { ScriptPackaging.validatedThumbnailAssetID($0) })
        if simulateUnknownItemThumbnailSchema {
            return ThumbnailPushOutcome(
                uploadedIDs: [],
                nonFatalSkippedIDs: validIDs,
                schemaUnavailableIDs: validIDs
            )
        }
        var outcome = ThumbnailPushOutcome()
        for validID in validIDs.sorted() {
            guard !failingThumbnailPushIDs.contains(validID) else { continue }
            if !forceVerify, thumbnailStorage[validID] != nil {
                outcome.uploadedIDs.insert(validID)
                continue
            }
            if let copy = try? await thumbnailStore.makeTemporaryUploadCopy(forAssetID: validID) {
                defer { try? FileManager.default.removeItem(at: copy.url) }
                if let data = try? Data(contentsOf: copy.url) {
                    thumbnailStorage[validID] = data
                    outcome.uploadedIDs.insert(validID)
                    continue
                }
            }
            if thumbnailStorage[validID] != nil {
                outcome.uploadedIDs.insert(validID)
            } else {
                // Local file missing or corrupt (`hashMismatch`): skip non-fatally so script/folder/snippet sync never wedges.
                outcome.nonFatalSkippedIDs.insert(validID)
            }
        }
        return outcome
    }

    func fetchThumbnails(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        keepingReferencedIDs: Set<String>?
    ) async throws -> Set<String> {
        guard await isAvailable() else {
            throw NSError(domain: "DanteSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        guard !assetIDs.isEmpty else { return [] }
        thumbnailFetchCallCount += 1
        lastFetchThumbnailsKeepingReferencedIDs = keepingReferencedIDs
        var fetched = Set<String>()
        for rawID in assetIDs.sorted() {
            guard let validID = ScriptPackaging.validatedThumbnailAssetID(rawID) else { continue }
            guard !failingThumbnailFetchIDs.contains(validID) else { continue }
            guard let data = thumbnailStorage[validID] else { continue }
            if (try? await thumbnailStore.storeVerifiedRemoteBytes(
                data,
                expectedAssetID: validID,
                keepingReferencedIDs: keepingReferencedIDs
            )) != nil {
                fetched.insert(validID)
            }
        }
        return fetched
    }

    func deleteOrphanedThumbnails(assetIDs: Set<String>) async throws -> Set<String> {
        guard await isAvailable() else {
            throw NSError(domain: "DanteSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        var removed = Set<String>()
        for rawID in assetIDs.sorted() {
            guard let validID = ScriptPackaging.validatedThumbnailAssetID(rawID) else { continue }
            thumbnailStorage.removeValue(forKey: validID)
            deletedThumbnailIDs.append(validID)
            removed.insert(validID)
        }
        return removed
    }

    func consumePendingCoordinatorStateReset() async -> Bool {
        defer { simulatedAccountOrZoneResetPending = false }
        return simulatedAccountOrZoneResetPending
    }

    func resetAccountState() async {
        hasRegisteredSubscription = false
        simulatedAccountOrZoneResetPending = false
        accountResetCount += 1
    }
}

// MARK: - CloudKit Private Database Transport

#if canImport(CloudKit)
@MainActor
final class CloudKitScriptSyncTransport: ScriptSyncTransport {
    nonisolated static let containerIdentifier = "iCloud.com.playbookinteractivemediallc.app"
    nonisolated static let databaseSubscriptionID = "dante-private-db-changes"
    private static let zoneName = "DanteScriptsZone"
    private static let thumbnailsZoneName = "DanteThumbnailsZone"
    private static let recordType = "DanteScriptRecord"
    private static let folderRecordType = "DanteFolderRecord"
    private static let snippetRecordType = "DanteSnippetRecord"
    internal static let thumbnailRecordType = "DanteThumbnailRecord"
    private static let zoneChangeTokenDefaultsKey = "dante.cloudkit.zoneChangeToken.DanteScriptsZone"
    private static let cachedFoldersDefaultsKey = "dante.cloudkit.cachedFolders.v1"
    private static let cachedSnippetsDefaultsKey = "dante.cloudkit.cachedSnippets.v1"
    private static let didHydrateSnippetsDefaultsKey = "dante.cloudkit.didHydrateSnippets.v1"
    private static let didHydratePackagingDefaultsKey = "dante.cloudkit.didHydratePackaging.v1"
    private static let uploadedThumbnailsDefaultsKey = "dante.cloudkit.uploadedThumbnails.v1"
    private static let accountFingerprintDefaultsKey = "dante.cloudkit.accountFingerprint.v1"
    private static let maxBatchRecordCount = 100
    private static let maxBatchByteSize = 500 * 1024
    private static let maxThumbnailUploadBatchCount = 2
    private static let maxThumbnailFetchBatchCount = 4
    private static let maxPaginationPages = 50

    private static var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
    }

    internal static var thumbnailsZoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: thumbnailsZoneName, ownerName: CKCurrentUserDefaultName)
    }

    private let defaults: UserDefaults
    private let snippetCacheFileURL: URL
    private var cachedContainer: CKContainer?
    private var hasVerifiedZoneThisLaunch = false
    private var hasVerifiedThumbnailsZoneThisLaunch = false
    private var hasVerifiedSubscriptionThisLaunch = false
    private var hasVerifiedAccountThisLaunch = false
    private var pendingCoordinatorStateReset = false
    private var cachedSystemFieldsByID: [UUID: Data] = [:]
    private var cachedSnippetSystemFieldsByID: [UUID: Data] = [:]
    private var cachedRemoteFoldersByID: [UUID: DanteFolder]
    private var cachedRemoteSnippetsByID: [UUID: StudioSnippet]
    private var uploadedThumbnailAssetIDs: Set<String>

    init(defaults: UserDefaults = .standard, snippetCacheFileURL: URL? = nil) {
        self.defaults = defaults
        let resolvedCacheURL: URL
        if let snippetCacheFileURL {
            resolvedCacheURL = snippetCacheFileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            resolvedCacheURL = base
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("cloudkit-snippets-cache.json")
        }
        self.snippetCacheFileURL = resolvedCacheURL
        self.cachedRemoteFoldersByID = Self.loadCachedFolders(from: defaults)
        self.cachedRemoteSnippetsByID = Self.loadCachedSnippets(from: resolvedCacheURL, legacyDefaults: defaults)
        self.uploadedThumbnailAssetIDs = Self.loadUploadedThumbnailIDs(from: defaults)
    }

    nonisolated static func isPreviewOrTestEnvironment() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil {
            return true
        }
        #if DEBUG
        if env["DANTE_DISABLE_CLOUDKIT"] == "1" {
            return true
        }
        let args = ProcessInfo.processInfo.arguments
        let previewFlags: Set<String> = [
            "-DanteThemeDark",
            "-DanteThemeLight",
            "-DanteSeedDemoScripts",
            "-DanteResetOnboarding",
            "-DanteSkipOnboarding",
            "-DanteInitialStage",
            "-DanteClassicMode",
            "-TextreamGalleryPreview",
            "-TextreamSettingsPreview",
            "-TextreamPromptPreview",
            "-TextreamOuterDisplayPreview",
            "-DanteLibraryPreview",
            "-DanteQuickComposerPreview",
            "-DanteStudioRemotePreview",
            "-DanteStudioRemoteScriptsPreview",
            "-DanteCameraRigPreview",
            "-DanteRamblePreview"
        ]
        if args.contains(where: { previewFlags.contains($0) }) {
            return true
        }
        #endif
        return false
    }

    nonisolated static func hasCloudKitEntitlement() -> Bool {
        if isPreviewOrTestEnvironment() {
            return false
        }
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let raw = SecTaskCopyValueForEntitlement(
                task,
                "com.apple.developer.icloud-container-identifiers" as CFString,
                nil
              ) as? [String] else {
            return false
        }
        return raw.contains(containerIdentifier)
        #elseif os(iOS)
        #if targetEnvironment(simulator)
        // Unsigned CI Simulator builds lack iCloud entitlements; avoid CKException
        // when no iCloud identity is active in Simulator.
        return FileManager.default.ubiquityIdentityToken != nil
        #else
        // Signed iOS device builds always embed TextreamiOS.entitlements with CloudKit,
        // even if the user disabled iCloud Drive (where ubiquityIdentityToken is nil).
        return true
        #endif
        #else
        return false
        #endif
    }

    nonisolated static func hasAPNSEntitlement() -> Bool {
        if isPreviewOrTestEnvironment() {
            return false
        }
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let env = SecTaskCopyValueForEntitlement(
                task,
                "com.apple.developer.aps-environment" as CFString,
                nil
              ) as? String else {
            return false
        }
        return !env.isEmpty
        #elseif os(iOS)
        return hasCloudKitEntitlement()
        #else
        return false
        #endif
    }

    /// Synchronous, Swift 6-safe matcher for incoming APNs silent push payloads.
    nonisolated static func isScriptSyncNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let notification = CKNotification(fromRemoteNotificationDictionary: userInfo) else {
            return false
        }
        if notification.subscriptionID == Self.databaseSubscriptionID {
            return true
        }
        if let dbNotification = notification as? CKDatabaseNotification,
           dbNotification.databaseScope == .private,
           dbNotification.containerIdentifier == Self.containerIdentifier {
            return true
        }
        return false
    }

    private func containerIfEntitled() -> CKContainer? {
        guard Self.hasCloudKitEntitlement() else { return nil }
        if let cachedContainer { return cachedContainer }
        let container = CKContainer(identifier: Self.containerIdentifier)
        cachedContainer = container
        return container
    }

    func isAvailable() async -> Bool {
        await availability() == .available
    }

    func availability() async -> ScriptSyncAvailability {
        guard let container = containerIfEntitled() else {
            return .unavailable(ScriptSyncCoordinator.defaultUnavailableMessage())
        }
        do {
            let status = try await container.accountStatus()
            switch status {
            case .available:
                await verifyAccountFingerprintIfNeeded(in: container)
                return .available
            case .temporarilyUnavailable:
                return .temporarilyUnavailable
            case .noAccount, .restricted, .couldNotDetermine:
                return .unavailable("Sign in to iCloud to sync scripts across Mac, iPhone, and iPad.")
            @unknown default:
                return .unavailable("iCloud is currently unavailable.")
            }
        } catch {
            return .temporarilyUnavailable
        }
    }

    func ensureSubscription() async throws {
        guard let container = containerIfEntitled() else { return }
        guard !hasVerifiedSubscriptionThisLaunch else { return }
        let db = container.privateCloudDatabase
        try await ensureZoneExists(in: db)

        let subscription = CKDatabaseSubscription(subscriptionID: Self.databaseSubscriptionID)
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info

        let result = try await db.modifySubscriptions(saving: [subscription], deleting: [])
        if let saveOutcome = result.saveResults[Self.databaseSubscriptionID] {
            _ = try saveOutcome.get()
        }
        hasVerifiedSubscriptionThisLaunch = true
    }

    func fetchAllScripts() async throws -> [DanteScript] {
        let result = try await fetchZoneChanges(since: nil)
        return result.changedScripts
    }

    func fetchChanges() async throws -> ScriptZoneChangesResult {
        // One-time upgrade hydration: if a zone token predates folder, snippet, or packaging persistence,
        // run a single full-zone text-only fetch so pre-existing remote records are hydrated once.
        let savedToken = (needsOneTimeFolderHydration || needsOneTimeSnippetHydration || needsOneTimePackagingHydration)
            ? nil
            : loadSavedChangeToken()
        do {
            return try await fetchZoneChanges(since: savedToken)
        } catch {
            if Self.isZoneOrTokenResetError(error) {
                invalidateAllZoneCaches()
                return try await fetchZoneChanges(since: nil)
            }
            throw error
        }
    }

    private func fetchZoneChanges(since initialToken: CKServerChangeToken?) async throws -> ScriptZoneChangesResult {
        guard let container = containerIfEntitled() else {
            return ScriptZoneChangesResult(changedScripts: [], deletedScriptIDs: [], isFullSnapshot: true)
        }
        let db = container.privateCloudDatabase
        try await ensureZoneExists(in: db)

        var cursorToken = initialToken
        var workingFoldersByID = initialToken == nil ? [:] : cachedRemoteFoldersByID
        var workingSnippetsByID = initialToken == nil ? [:] : cachedRemoteSnippetsByID
        var scriptsByID: [UUID: DanteScript] = [:]
        var deletedIDs: Set<UUID> = []
        var pagesFetched = 0
        var reachedEnd = true

        while pagesFetched < Self.maxPaginationPages {
            pagesFetched += 1
            let tokenToSend = cursorToken
            let page = try await db.recordZoneChanges(
                inZoneWith: Self.zoneID,
                since: tokenToSend,
                resultsLimit: nil
            )

            for (_, modificationResult) in page.modificationResultsByID {
                if case .success(let modification) = modificationResult {
                    let record = modification.record
                    if record.recordType == Self.recordType, let parsed = Self.script(from: record) {
                        scriptsByID[parsed.id] = parsed
                        deletedIDs.remove(parsed.id)
                        cacheSystemFields(from: record, for: parsed.id)
                    } else if record.recordType == Self.folderRecordType, let parsedFolder = Self.folder(from: record) {
                        workingFoldersByID[parsedFolder.id] = parsedFolder
                        cacheSystemFields(from: record, for: parsedFolder.id)
                    } else if record.recordType == Self.snippetRecordType, let parsedSnippet = Self.snippet(from: record) {
                        workingSnippetsByID[parsedSnippet.id] = parsedSnippet
                        cacheSnippetSystemFields(from: record, for: parsedSnippet.id)
                    }
                }
            }

            for deletion in page.deletions {
                if deletion.recordType == Self.recordType,
                   let id = UUID(uuidString: deletion.recordID.recordName) {
                    scriptsByID.removeValue(forKey: id)
                    cachedSystemFieldsByID.removeValue(forKey: id)
                    deletedIDs.insert(id)
                } else if deletion.recordType == Self.folderRecordType,
                          let id = UUID(uuidString: deletion.recordID.recordName) {
                    workingFoldersByID.removeValue(forKey: id)
                    cachedSystemFieldsByID.removeValue(forKey: id)
                } else if deletion.recordType == Self.snippetRecordType,
                          let id = UUID(uuidString: deletion.recordID.recordName) {
                    workingSnippetsByID.removeValue(forKey: id)
                    cachedSnippetSystemFieldsByID.removeValue(forKey: id)
                }
            }

            let nextToken = page.changeToken
            let didAdvance = nextToken != cursorToken
            cursorToken = nextToken

            if !page.moreComing || !didAdvance {
                reachedEnd = !page.moreComing
                break
            }
            reachedEnd = false
        }

        let completedFullSnapshot = initialToken == nil && reachedEnd
        if let finalToken = cursorToken {
            saveChangeToken(finalToken)
        }
        if completedFullSnapshot {
            defaults.set(true, forKey: Self.didHydratePackagingDefaultsKey)
        }
        cachedRemoteFoldersByID = workingFoldersByID
        saveCachedFolders()
        cachedRemoteSnippetsByID = workingSnippetsByID
        saveCachedSnippets()

        return ScriptZoneChangesResult(
            changedScripts: Array(scriptsByID.values),
            deletedScriptIDs: Array(deletedIDs),
            isFullSnapshot: completedFullSnapshot
        )
    }

    func push(scripts: [DanteScript]) async throws {
        let result = try await pushWithResult(scripts: scripts)
        if !result.allSucceeded && result.savedIDs.isEmpty {
            throw NSError(
                domain: "DanteSync",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to save scripts to iCloud."]
            )
        }
    }

    func pushWithResult(scripts: [DanteScript]) async throws -> ScriptPushResult {
        guard let container = containerIfEntitled(), !scripts.isEmpty else {
            return ScriptPushResult(savedIDs: [], failedCount: 0)
        }
        let db = container.privateCloudDatabase
        try await ensureZoneExists(in: db)

        let batches = Self.chunkScriptsForCloudKit(scripts)
        var savedIDs: Set<UUID> = []
        var failedCount = 0
        var serverWinners: [DanteScript] = []

        for batch in batches {
            let outcome = try await pushBatch(batch, in: db, allowSplit: true, allowZoneRetry: true)
            savedIDs.formUnion(outcome.savedIDs)
            failedCount += outcome.failedCount
            serverWinners.append(contentsOf: outcome.resolvedServerWinners)
        }
        return ScriptPushResult(
            savedIDs: savedIDs,
            failedCount: failedCount,
            resolvedServerWinners: serverWinners
        )
    }

    private func pushBatch(
        _ batch: [DanteScript],
        in db: CKDatabase,
        allowSplit: Bool,
        allowZoneRetry: Bool
    ) async throws -> ScriptPushResult {
        guard !batch.isEmpty else { return ScriptPushResult(savedIDs: [], failedCount: 0) }
        let records = batch.map { makeRecord(from: $0) }
        let scriptsByRecordID = Dictionary(uniqueKeysWithValues: batch.map {
            (CKRecord.ID(recordName: $0.id.uuidString, zoneID: Self.zoneID), $0)
        })

        do {
            let result = try await db.modifyRecords(
                saving: records,
                deleting: [],
                savePolicy: .ifServerRecordUnchanged,
                atomically: false
            )
            var savedIDs: Set<UUID> = []
            var failedCount = 0
            var conflictRetries: [CKRecord] = []
            var serverWinners: [DanteScript] = []

            for (recordID, outcome) in result.saveResults {
                guard let id = UUID(uuidString: recordID.recordName) else { continue }
                switch outcome {
                case .success(let savedRecord):
                    savedIDs.insert(id)
                    cacheSystemFields(from: savedRecord, for: id)
                case .failure(let error):
                    if let ckError = error as? CKError {
                        if Self.isZoneOrTokenResetError(ckError) {
                            hasVerifiedZoneThisLaunch = false
                            cachedSystemFieldsByID.removeValue(forKey: id)
                            failedCount += 1
                            continue
                        }
                        if ckError.code == .serverRecordChanged,
                           let serverRecord = ckError.serverRecord,
                           let localScript = scriptsByRecordID[recordID] {
                            if let serverScript = Self.script(from: serverRecord) {
                                let resolved = DanteScript.merge(local: [localScript], remote: [serverScript])
                                    .first(where: { $0.id == localScript.id }) ?? localScript
                                if resolved == serverScript {
                                    // Server version won LWW: keep server record without echoing a write back.
                                    cacheSystemFields(from: serverRecord, for: id)
                                    savedIDs.insert(id)
                                    serverWinners.append(serverScript)
                                    continue
                                }
                                Self.applyFields(from: resolved, onto: serverRecord)
                            } else {
                                Self.applyFields(from: localScript, onto: serverRecord)
                            }
                            conflictRetries.append(serverRecord)
                            continue
                        }
                    }
                    failedCount += 1
                }
            }

            if !conflictRetries.isEmpty {
                let retryResult = try await db.modifyRecords(
                    saving: conflictRetries,
                    deleting: [],
                    savePolicy: .ifServerRecordUnchanged,
                    atomically: false
                )
                for (recordID, outcome) in retryResult.saveResults {
                    guard let id = UUID(uuidString: recordID.recordName) else { continue }
                    switch outcome {
                    case .success(let savedRecord):
                        savedIDs.insert(id)
                        cacheSystemFields(from: savedRecord, for: id)
                    case .failure:
                        failedCount += 1
                    }
                }
            }

            return ScriptPushResult(
                savedIDs: savedIDs,
                failedCount: failedCount,
                resolvedServerWinners: serverWinners
            )
        } catch {
            if let ckError = error as? CKError {
                if ckError.code == .limitExceeded, allowSplit, batch.count > 1 {
                    let mid = batch.count / 2
                    let first = try await pushBatch(Array(batch[..<mid]), in: db, allowSplit: true, allowZoneRetry: allowZoneRetry)
                    let second = try await pushBatch(Array(batch[mid...]), in: db, allowSplit: true, allowZoneRetry: allowZoneRetry)
                    return ScriptPushResult(
                        savedIDs: first.savedIDs.union(second.savedIDs),
                        failedCount: first.failedCount + second.failedCount,
                        resolvedServerWinners: first.resolvedServerWinners + second.resolvedServerWinners
                    )
                }
                if Self.isZoneOrTokenResetError(ckError), allowZoneRetry {
                    invalidateAllZoneCaches()
                    try await ensureZoneExists(in: db)
                    return try await pushBatch(batch, in: db, allowSplit: false, allowZoneRetry: false)
                }
                if let retryAfter = ckError.retryAfterSeconds,
                   retryAfter > 0,
                   retryAfter <= 10,
                   allowSplit {
                    try? await Task.sleep(for: .seconds(retryAfter))
                    return try await pushBatch(batch, in: db, allowSplit: false, allowZoneRetry: allowZoneRetry)
                }
            }
            throw error
        }
    }

    func deleteExpiredRecords(ids: [UUID]) async throws {
        guard let container = containerIfEntitled(), !ids.isEmpty else { return }
        let db = container.privateCloudDatabase
        let recordIDs = ids.map { CKRecord.ID(recordName: $0.uuidString, zoneID: Self.zoneID) }
        var offset = 0
        while offset < recordIDs.count {
            let end = min(offset + Self.maxBatchRecordCount, recordIDs.count)
            let slice = Array(recordIDs[offset..<end])
            _ = try? await db.modifyRecords(saving: [], deleting: slice, atomically: false)
            for id in ids[offset..<end] {
                cachedSystemFieldsByID.removeValue(forKey: id)
            }
            offset = end
        }
    }

    func consumePendingCoordinatorStateReset() async -> Bool {
        defer { pendingCoordinatorStateReset = false }
        return pendingCoordinatorStateReset
    }

    func resetAccountState() async {
        hasVerifiedZoneThisLaunch = false
        hasVerifiedThumbnailsZoneThisLaunch = false
        hasVerifiedSubscriptionThisLaunch = false
        hasVerifiedAccountThisLaunch = false
        pendingCoordinatorStateReset = false
        cachedSystemFieldsByID.removeAll()
        cachedSnippetSystemFieldsByID.removeAll()
        clearCachedFolders()
        clearCachedSnippets()
        clearUploadedThumbnailIDs()
        defaults.removeObject(forKey: Self.didHydratePackagingDefaultsKey)
        if let container = containerIfEntitled() {
            await verifyAccountFingerprintIfNeeded(in: container)
            // Coordinator already reset its own state immediately before calling `resetAccountState()`.
            pendingCoordinatorStateReset = false
        }
    }

    private func verifyAccountFingerprintIfNeeded(in container: CKContainer) async {
        guard !hasVerifiedAccountThisLaunch else { return }
        do {
            let userRecordID = try await container.userRecordID()
            let digest = Self.sha256Hex(userRecordID.recordName)
            let previous = defaults.string(forKey: Self.accountFingerprintDefaultsKey)
            if let previous, previous != digest {
                clearSavedChangeToken()
                cachedSystemFieldsByID.removeAll()
                cachedSnippetSystemFieldsByID.removeAll()
                clearCachedFolders()
                clearCachedSnippets()
                clearUploadedThumbnailIDs()
                defaults.removeObject(forKey: Self.didHydratePackagingDefaultsKey)
                hasVerifiedZoneThisLaunch = false
                hasVerifiedThumbnailsZoneThisLaunch = false
                hasVerifiedSubscriptionThisLaunch = false
                pendingCoordinatorStateReset = true
            }
            defaults.set(digest, forKey: Self.accountFingerprintDefaultsKey)
            hasVerifiedAccountThisLaunch = true
        } catch {
            // Never wipe change tokens on transient offline/network errors.
        }
    }

    private func ensureZoneExists(in db: CKDatabase) async throws {
        guard !hasVerifiedZoneThisLaunch else { return }
        let zone = CKRecordZone(zoneID: Self.zoneID)
        let result = try await db.modifyRecordZones(saving: [zone], deleting: [])
        if let saveOutcome = result.saveResults[Self.zoneID] {
            _ = try saveOutcome.get()
        }
        hasVerifiedZoneThisLaunch = true
    }

    private func ensureThumbnailsZoneExists(in db: CKDatabase) async throws {
        guard !hasVerifiedThumbnailsZoneThisLaunch else { return }
        let zone = CKRecordZone(zoneID: Self.thumbnailsZoneID)
        let result = try await db.modifyRecordZones(saving: [zone], deleting: [])
        if let saveOutcome = result.saveResults[Self.thumbnailsZoneID] {
            _ = try saveOutcome.get()
        }
        hasVerifiedThumbnailsZoneThisLaunch = true
    }

    private func makeRecord(from script: DanteScript) -> CKRecord {
        let record: CKRecord
        if let encodedFields = cachedSystemFieldsByID[script.id],
           let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: encodedFields) {
            unarchiver.requiresSecureCoding = true
            if let restored = CKRecord(coder: unarchiver) {
                record = restored
            } else {
                let recordID = CKRecord.ID(recordName: script.id.uuidString, zoneID: Self.zoneID)
                record = CKRecord(recordType: Self.recordType, recordID: recordID)
            }
            unarchiver.finishDecoding()
        } else {
            let recordID = CKRecord.ID(recordName: script.id.uuidString, zoneID: Self.zoneID)
            record = CKRecord(recordType: Self.recordType, recordID: recordID)
        }
        Self.applyFields(from: script, onto: record)
        return record
    }

    private func cacheSystemFields(from record: CKRecord, for id: UUID) {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        cachedSystemFieldsByID[id] = archiver.encodedData
    }

    internal static func applyFields(from script: DanteScript, onto record: CKRecord) {
        record["title"] = script.title as CKRecordValue
        if let pagesData = try? JSONEncoder().encode(script.pages),
           let pagesJSON = String(data: pagesData, encoding: .utf8) {
            record["pagesJSON"] = pagesJSON as CKRecordValue
        }
        record["presetID"] = script.presetID?.rawValue as CKRecordValue?
        record["targetWPM"] = NSNumber(value: script.targetWPM)
        record["isPinned"] = NSNumber(value: script.isPinned ? 1 : 0)
        record["folderID"] = script.folderID?.uuidString as CKRecordValue?
        record["localeIdentifier"] = script.localeIdentifier as CKRecordValue?
        record["linkedVariantGroupID"] = script.linkedVariantGroupID?.uuidString as CKRecordValue?
        if let assignments = script.speakerVoiceAssignments,
           let data = try? JSONEncoder().encode(assignments),
           let json = String(data: data, encoding: .utf8) {
            record["speakerVoiceAssignmentsJSON"] = json as CKRecordValue
        } else {
            record["speakerVoiceAssignmentsJSON"] = nil
        }
        if !script.hookVariants.isEmpty,
           let hooksData = try? JSONEncoder().encode(Array(script.hookVariants.prefix(DanteScript.maxHookVariantsCount))),
           let hooksJSON = String(data: hooksData, encoding: .utf8) {
            record["hookVariantsJSON"] = hooksJSON as CKRecordValue
            record["activeHookVariantIndex"] = NSNumber(value: script.clampedActiveHookVariantIndex)
        } else {
            record["hookVariantsJSON"] = nil
            record["activeHookVariantIndex"] = nil
        }
        if let packaging = script.normalizedPackaging,
           let packagingData = try? JSONEncoder().encode(packaging),
           packagingData.count <= ScriptPackaging.maxCloudKitPackagingJSONBytes,
           let packagingJSON = String(data: packagingData, encoding: .utf8) {
            record["packagingJSON"] = packagingJSON as CKRecordValue
        } else {
            record["packagingJSON"] = nil
        }
        if let tagsData = try? JSONEncoder().encode(script.tags),
           let tagsJSON = String(data: tagsData, encoding: .utf8) {
            record["tagsJSON"] = tagsJSON as CKRecordValue
        }
        if let titlesData = try? JSONEncoder().encode(script.pageTitles),
           let titlesJSON = String(data: titlesData, encoding: .utf8) {
            record["pageTitlesJSON"] = titlesJSON as CKRecordValue
        }
        record["createdAt"] = script.createdAt as CKRecordValue
        record["updatedAt"] = script.updatedAt as CKRecordValue
        record["deletedAt"] = script.deletedAt as CKRecordValue?
        record["purgedAt"] = script.purgedAt as CKRecordValue?
    }

    private nonisolated struct BoundedHookVariantsPayload: Decodable {
        let values: [String]

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            var result: [String] = []
            var visited = 0
            while !container.isAtEnd && visited < DanteScript.maxHookVariantsCount {
                visited += 1
                let before = container.currentIndex
                if let text = try? container.decode(String.self) {
                    result.append(text)
                } else {
                    break
                }
                if container.currentIndex == before { break }
            }
            self.values = result
        }
    }

    internal static func script(from record: CKRecord) -> DanteScript? {
        guard let id = UUID(uuidString: record.recordID.recordName) else { return nil }
        let title = record["title"] as? String ?? ""
        let pages: [String]
        if let pagesJSON = record["pagesJSON"] as? String,
           let data = pagesJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data),
           !decoded.isEmpty {
            pages = decoded
        } else {
            pages = [""]
        }
        let presetID = (record["presetID"] as? String).flatMap(CreatorPresetID.init(rawValue:))
        let targetWPM = (record["targetWPM"] as? NSNumber)?.intValue ?? ScriptMetrics.defaultWPM
        let isPinned = ((record["isPinned"] as? NSNumber)?.intValue ?? 0) != 0
        let folderID = (record["folderID"] as? String).flatMap(UUID.init(uuidString:))
        let localeIdentifier = ScriptLanguageVariants.normalizeLocaleIdentifier(record["localeIdentifier"] as? String)
        let linkedVariantGroupID = ScriptLanguageVariants.validatedGroupID(
            (record["linkedVariantGroupID"] as? String).flatMap(UUID.init(uuidString:))
        )
        let speakerAssignments: [String: SpeakerVoiceAssignment]?
        if let json = record["speakerVoiceAssignmentsJSON"] as? String,
           let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String: SpeakerVoiceAssignment].self, from: data) {
            speakerAssignments = decoded
        } else {
            speakerAssignments = nil
        }
        let hookVariants: [String]
        if let hooksJSON = record["hookVariantsJSON"] as? String,
           hooksJSON.utf8.count <= StudioBonjour.maxSingleScriptBytes,
           let data = hooksJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(BoundedHookVariantsPayload.self, from: data) {
            hookVariants = decoded.values
        } else {
            hookVariants = []
        }
        let activeHookVariantIndex = (record["activeHookVariantIndex"] as? NSNumber)?.intValue ?? 0
        let packaging: ScriptPackaging?
        if let packagingJSON = record["packagingJSON"] as? String,
           packagingJSON.utf8.count <= ScriptPackaging.maxCloudKitPackagingJSONBytes,
           let data = packagingJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(ScriptPackaging.self, from: data) {
            packaging = decoded.normalizedOrNil()
        } else {
            packaging = nil
        }
        let tags: [String]
        if let tagsJSON = record["tagsJSON"] as? String,
           let data = tagsJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            tags = decoded
        } else {
            tags = []
        }
        let pageTitles: [String]
        if let titlesJSON = record["pageTitlesJSON"] as? String,
           let data = titlesJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            pageTitles = decoded
        } else {
            pageTitles = []
        }
        let createdAt = record["createdAt"] as? Date ?? Date()
        let updatedAt = record["updatedAt"] as? Date ?? createdAt
        let deletedAt = record["deletedAt"] as? Date
        let purgedAt = record["purgedAt"] as? Date
        return DanteScript(
            id: id,
            title: title,
            pages: pages,
            presetID: presetID,
            targetWPM: targetWPM,
            isPinned: isPinned,
            createdAt: createdAt,
            updatedAt: updatedAt,
            deletedAt: deletedAt,
            folderID: folderID,
            tags: tags,
            pageTitles: pageTitles,
            localeIdentifier: localeIdentifier,
            speakerVoiceAssignments: speakerAssignments,
            linkedVariantGroupID: linkedVariantGroupID,
            hookVariants: hookVariants,
            activeHookVariantIndex: activeHookVariantIndex,
            purgedAt: purgedAt,
            packaging: packaging
        )
    }

    func fetchAllFolders() async throws -> [DanteFolder] {
        guard containerIfEntitled() != nil else { return [] }
        return Array(cachedRemoteFoldersByID.values)
    }

    func push(folders: [DanteFolder]) async throws {
        guard !folders.isEmpty else { return }
        guard let container = containerIfEntitled() else { return }
        let db = container.privateCloudDatabase
        try await ensureZoneExists(in: db)

        let foldersByID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        var didSaveAny = false
        defer {
            if didSaveAny {
                saveCachedFolders()
            }
        }

        var firstError: Error?
        var offset = 0
        while offset < folders.count {
            let end = min(offset + Self.maxBatchRecordCount, folders.count)
            let chunk = Array(folders[offset..<end])
            offset = end

            let records = chunk.map { makeFolderRecord(from: $0) }
            let result = try await db.modifyRecords(
                saving: records,
                deleting: [],
                savePolicy: .changedKeys,
                atomically: false
            )
            for (_, saveOutcome) in result.saveResults {
                if case .success(let saved) = saveOutcome,
                   let id = UUID(uuidString: saved.recordID.recordName) {
                    cacheSystemFields(from: saved, for: id)
                    if let savedFolder = foldersByID[id] {
                        cachedRemoteFoldersByID[id] = savedFolder
                        didSaveAny = true
                    }
                } else if case .failure(let error) = saveOutcome, firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            throw firstError
        }
    }

    var needsOneTimeFolderHydration: Bool {
        defaults.data(forKey: Self.cachedFoldersDefaultsKey) == nil
    }

    var cachedRemoteFoldersSnapshot: [DanteFolder] {
        ScriptLibraryPersistence.sortedFolders(Array(cachedRemoteFoldersByID.values))
    }

    static func loadCachedFolders(from defaults: UserDefaults) -> [UUID: DanteFolder] {
        guard let data = defaults.data(forKey: cachedFoldersDefaultsKey) else { return [:] }
        let folders = ScriptLibraryJSONCodec.decodeArrayLossy(DanteFolder.self, from: data)
        return Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
    }

    private func saveCachedFolders() {
        let sorted = ScriptLibraryPersistence.sortedFolders(Array(cachedRemoteFoldersByID.values))
        if let data = try? ScriptLibraryJSONCodec.encode(sorted) {
            defaults.set(data, forKey: Self.cachedFoldersDefaultsKey)
        }
    }

    private func clearCachedFolders() {
        cachedRemoteFoldersByID.removeAll()
        defaults.removeObject(forKey: Self.cachedFoldersDefaultsKey)
    }

    // MARK: - Studio Snippets (`DanteSnippetRecord`)

    func fetchAllSnippets() async throws -> [StudioSnippet] {
        guard containerIfEntitled() != nil else { return [] }
        return Array(cachedRemoteSnippetsByID.values)
    }

    func push(snippets: [StudioSnippet]) async throws {
        guard !snippets.isEmpty else { return }
        guard let container = containerIfEntitled() else { return }
        let db = container.privateCloudDatabase
        try await ensureZoneExists(in: db)

        let chunks = Self.chunkSnippetsForCloudKit(snippets)
        var didUpdateCache = false
        defer {
            if didUpdateCache {
                saveCachedSnippets()
            }
        }
        var firstError: Error?
        for chunk in chunks {
            do {
                let (updated, batchError) = try await pushSnippetBatch(
                    chunk,
                    in: db,
                    allowSplit: true,
                    allowZoneRetry: true
                )
                if updated { didUpdateCache = true }
                if firstError == nil, let batchError {
                    firstError = batchError
                }
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            throw firstError
        }
    }

    private func pushSnippetBatch(
        _ batch: [StudioSnippet],
        in db: CKDatabase,
        allowSplit: Bool,
        allowZoneRetry: Bool
    ) async throws -> (didUpdateCache: Bool, firstError: Error?) {
        guard !batch.isEmpty else { return (false, nil) }
        let records = batch.map { makeSnippetRecord(from: $0) }
        let snippetsByRecordID = Dictionary(
            batch.map { (CKRecord.ID(recordName: $0.id.uuidString, zoneID: Self.zoneID), $0) },
            uniquingKeysWith: { _, newer in newer }
        )

        do {
            let result = try await db.modifyRecords(
                saving: records,
                deleting: [],
                savePolicy: .ifServerRecordUnchanged,
                atomically: false
            )
            var didUpdateCache = false
            var firstError: Error?
            var conflictRetries: [(record: CKRecord, snippet: StudioSnippet)] = []

            for (recordID, saveOutcome) in result.saveResults {
                guard let id = UUID(uuidString: recordID.recordName) else { continue }
                switch saveOutcome {
                case .success(let saved):
                    cacheSnippetSystemFields(from: saved, for: id)
                    if let savedSnippet = snippetsByRecordID[recordID] {
                        cachedRemoteSnippetsByID[id] = savedSnippet
                        didUpdateCache = true
                    }
                case .failure(let error):
                    if let ckError = error as? CKError {
                        if Self.isZoneOrTokenResetError(ckError) {
                            hasVerifiedZoneThisLaunch = false
                            cachedSnippetSystemFieldsByID.removeValue(forKey: id)
                            if firstError == nil { firstError = ckError }
                            continue
                        }
                        if ckError.code == .serverRecordChanged,
                           let serverRecord = ckError.serverRecord,
                           let localSnippet = snippetsByRecordID[recordID] {
                            if let serverSnippet = Self.snippet(from: serverRecord) {
                                let resolved = StudioSnippet.merge(local: [localSnippet], remote: [serverSnippet])
                                    .first(where: { $0.id == localSnippet.id }) ?? localSnippet
                                if resolved == serverSnippet {
                                    cacheSnippetSystemFields(from: serverRecord, for: id)
                                    cachedRemoteSnippetsByID[id] = serverSnippet
                                    didUpdateCache = true
                                    continue
                                }
                                Self.applySnippetFields(from: resolved, onto: serverRecord)
                                conflictRetries.append((record: serverRecord, snippet: resolved))
                            } else {
                                Self.applySnippetFields(from: localSnippet, onto: serverRecord)
                                conflictRetries.append((record: serverRecord, snippet: localSnippet))
                            }
                            continue
                        }
                    }
                    if firstError == nil {
                        firstError = error
                    }
                }
            }

            if !conflictRetries.isEmpty {
                let retrySnippetsByID = Dictionary(
                    conflictRetries.map { ($0.record.recordID, $0.snippet) },
                    uniquingKeysWith: { _, newer in newer }
                )
                let retryResult = try await db.modifyRecords(
                    saving: conflictRetries.map(\.record),
                    deleting: [],
                    savePolicy: .ifServerRecordUnchanged,
                    atomically: false
                )
                for (recordID, outcome) in retryResult.saveResults {
                    guard let id = UUID(uuidString: recordID.recordName) else { continue }
                    switch outcome {
                    case .success(let saved):
                        cacheSnippetSystemFields(from: saved, for: id)
                        if let resolved = retrySnippetsByID[recordID] {
                            cachedRemoteSnippetsByID[id] = resolved
                            didUpdateCache = true
                        }
                    case .failure(let error):
                        if firstError == nil { firstError = error }
                    }
                }
            }

            return (didUpdateCache, firstError)
        } catch {
            if let ckError = error as? CKError {
                if ckError.code == .limitExceeded, allowSplit, batch.count > 1 {
                    let mid = batch.count / 2
                    let first = try await pushSnippetBatch(Array(batch[..<mid]), in: db, allowSplit: true, allowZoneRetry: allowZoneRetry)
                    let second = try await pushSnippetBatch(Array(batch[mid...]), in: db, allowSplit: true, allowZoneRetry: allowZoneRetry)
                    return (first.didUpdateCache || second.didUpdateCache, first.firstError ?? second.firstError)
                }
                if Self.isZoneOrTokenResetError(ckError), allowZoneRetry {
                    invalidateAllZoneCaches()
                    try await ensureZoneExists(in: db)
                    return try await pushSnippetBatch(batch, in: db, allowSplit: false, allowZoneRetry: false)
                }
            }
            throw error
        }
    }

    private func invalidateAllZoneCaches() {
        clearSavedChangeToken()
        clearCachedFolders()
        clearCachedSnippets()
        clearUploadedThumbnailIDs()
        defaults.removeObject(forKey: Self.didHydratePackagingDefaultsKey)
        hasVerifiedZoneThisLaunch = false
        hasVerifiedThumbnailsZoneThisLaunch = false
        pendingCoordinatorStateReset = true
        cachedSystemFieldsByID.removeAll()
        cachedSnippetSystemFieldsByID.removeAll()
    }

    var needsOneTimeSnippetHydration: Bool {
        !defaults.bool(forKey: Self.didHydrateSnippetsDefaultsKey)
            && defaults.data(forKey: Self.cachedSnippetsDefaultsKey) == nil
    }

    var needsOneTimePackagingHydration: Bool {
        !defaults.bool(forKey: Self.didHydratePackagingDefaultsKey)
    }

    var cachedRemoteSnippetsSnapshot: [StudioSnippet] {
        StudioSnippet.sorted(Array(cachedRemoteSnippetsByID.values))
    }

    static func loadCachedSnippets(from fileURL: URL, legacyDefaults: UserDefaults) -> [UUID: StudioSnippet] {
        if let fileData = try? Data(contentsOf: fileURL) {
            let snippets = ScriptLibraryJSONCodec.decodeArrayLossy(StudioSnippet.self, from: fileData)
            return Dictionary(snippets.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        }
        guard let legacyData = legacyDefaults.data(forKey: cachedSnippetsDefaultsKey) else { return [:] }
        let snippets = ScriptLibraryJSONCodec.decodeArrayLossy(StudioSnippet.self, from: legacyData)
        return Dictionary(snippets.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
    }

    private func saveCachedSnippets() {
        let sorted = StudioSnippet.sorted(Array(cachedRemoteSnippetsByID.values))
        let encoder = ScriptLibraryJSONCodec.makeEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(sorted) else { return }
        let directory = snippetCacheFileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            #if os(iOS)
            try data.write(to: snippetCacheFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: snippetCacheFileURL, options: .atomic)
            #endif
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snippetCacheFileURL.path)
            defaults.set(true, forKey: Self.didHydrateSnippetsDefaultsKey)
            defaults.removeObject(forKey: Self.cachedSnippetsDefaultsKey)
        } catch {
            // Preserve previous cache state on transient write failure rather than leaving stale data marked hydrated.
        }
    }

    private func clearCachedSnippets() {
        cachedRemoteSnippetsByID.removeAll()
        defaults.removeObject(forKey: Self.didHydrateSnippetsDefaultsKey)
        defaults.removeObject(forKey: Self.cachedSnippetsDefaultsKey)
        try? FileManager.default.removeItem(at: snippetCacheFileURL)
    }

    private func cacheSnippetSystemFields(from record: CKRecord, for id: UUID) {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        cachedSnippetSystemFieldsByID[id] = archiver.encodedData
    }

    private func makeSnippetRecord(from snippet: StudioSnippet) -> CKRecord {
        let record: CKRecord
        if let encodedFields = cachedSnippetSystemFieldsByID[snippet.id],
           let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: encodedFields) {
            unarchiver.requiresSecureCoding = true
            if let restored = CKRecord(coder: unarchiver),
               restored.recordType == Self.snippetRecordType {
                record = restored
            } else {
                let recordID = CKRecord.ID(recordName: snippet.id.uuidString, zoneID: Self.zoneID)
                record = CKRecord(recordType: Self.snippetRecordType, recordID: recordID)
            }
            unarchiver.finishDecoding()
        } else {
            let recordID = CKRecord.ID(recordName: snippet.id.uuidString, zoneID: Self.zoneID)
            record = CKRecord(recordType: Self.snippetRecordType, recordID: recordID)
        }
        Self.applySnippetFields(from: snippet, onto: record)
        return record
    }

    private static func applySnippetFields(from snippet: StudioSnippet, onto record: CKRecord) {
        record["trigger"] = snippet.trigger as CKRecordValue
        record["title"] = snippet.title as CKRecordValue
        record["body"] = snippet.body as CKRecordValue
        record["isLocked"] = NSNumber(value: snippet.isLocked ? 1 : 0)
        record["createdAt"] = snippet.createdAt as CKRecordValue
        record["updatedAt"] = snippet.updatedAt as CKRecordValue
        record["deletedAt"] = snippet.deletedAt as CKRecordValue?
    }

    private static func snippet(from record: CKRecord) -> StudioSnippet? {
        guard let id = UUID(uuidString: record.recordID.recordName) else { return nil }
        let trigger = record["trigger"] as? String ?? ""
        let title = record["title"] as? String ?? ""
        let body = record["body"] as? String ?? ""
        let isLocked = ((record["isLocked"] as? NSNumber)?.intValue ?? 0) != 0
        let createdAt = record["createdAt"] as? Date ?? Date()
        let updatedAt = record["updatedAt"] as? Date ?? createdAt
        let deletedAt = record["deletedAt"] as? Date
        return StudioSnippet(
            id: id,
            trigger: trigger,
            title: title,
            body: body,
            isLocked: isLocked,
            createdAt: createdAt,
            updatedAt: updatedAt,
            deletedAt: deletedAt
        )
    }

    private static func chunkSnippetsForCloudKit(_ snippets: [StudioSnippet]) -> [[StudioSnippet]] {
        var chunks: [[StudioSnippet]] = []
        var current: [StudioSnippet] = []
        var currentBytes = 0

        for snippet in snippets {
            let estimatedBytes = snippet.trigger.utf8.count
                + snippet.title.utf8.count
                + snippet.body.utf8.count
                + 256
            if !current.isEmpty,
               (current.count >= maxBatchRecordCount || currentBytes + estimatedBytes > maxBatchByteSize) {
                chunks.append(current)
                current = []
                currentBytes = 0
            }
            current.append(snippet)
            currentBytes += estimatedBytes
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    nonisolated static func isUnknownItemError(_ error: Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        if ckError.code == .unknownItem { return true }
        if ckError.code == .partialFailure, let partials = ckError.partialErrorsByItemID, !partials.isEmpty {
            return partials.values.allSatisfy { itemError in
                (itemError as? CKError)?.code == .unknownItem
            }
        }
        return false
    }

    private func makeFolderRecord(from folder: DanteFolder) -> CKRecord {
        let record: CKRecord
        if let encodedFields = cachedSystemFieldsByID[folder.id],
           let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: encodedFields) {
            unarchiver.requiresSecureCoding = true
            if let restored = CKRecord(coder: unarchiver) {
                record = restored
            } else {
                let recordID = CKRecord.ID(recordName: folder.id.uuidString, zoneID: Self.zoneID)
                record = CKRecord(recordType: Self.folderRecordType, recordID: recordID)
            }
            unarchiver.finishDecoding()
        } else {
            let recordID = CKRecord.ID(recordName: folder.id.uuidString, zoneID: Self.zoneID)
            record = CKRecord(recordType: Self.folderRecordType, recordID: recordID)
        }
        record["name"] = folder.name as CKRecordValue
        record["colorToken"] = folder.colorToken.rawValue as CKRecordValue
        record["iconName"] = folder.iconName as CKRecordValue
        record["sortOrder"] = NSNumber(value: folder.sortOrder)
        record["createdAt"] = folder.createdAt as CKRecordValue
        record["updatedAt"] = folder.updatedAt as CKRecordValue
        record["deletedAt"] = folder.deletedAt as CKRecordValue?
        return record
    }

    private static func folder(from record: CKRecord) -> DanteFolder? {
        guard let id = UUID(uuidString: record.recordID.recordName) else { return nil }
        let name = record["name"] as? String ?? "Untitled Project"
        let colorRaw = record["colorToken"] as? String ?? ""
        let colorToken = FolderColorToken(rawValue: colorRaw) ?? .blue
        let iconName = record["iconName"] as? String ?? DanteFolder.defaultIconName
        let sortOrder = (record["sortOrder"] as? NSNumber)?.intValue ?? 0
        let createdAt = record["createdAt"] as? Date ?? Date()
        let updatedAt = record["updatedAt"] as? Date ?? createdAt
        let deletedAt = record["deletedAt"] as? Date
        return DanteFolder(
            id: id,
            name: name,
            colorToken: colorToken,
            iconName: iconName,
            sortOrder: sortOrder,
            createdAt: createdAt,
            updatedAt: updatedAt,
            deletedAt: deletedAt
        )
    }

    // MARK: - Packaging Thumbnails (`DanteThumbnailRecord` in `DanteThumbnailsZone`)

    internal static func thumbnailRecordID(forAssetID assetID: String) -> CKRecord.ID? {
        guard let validID = ScriptPackaging.validatedThumbnailAssetID(assetID) else { return nil }
        return CKRecord.ID(recordName: validID, zoneID: thumbnailsZoneID)
    }

    internal static func makeThumbnailRecord(
        assetID: String,
        fileURL: URL,
        byteCount: Int,
        createdAt: Date = Date()
    ) -> CKRecord? {
        guard let recordID = thumbnailRecordID(forAssetID: assetID) else { return nil }
        let record = CKRecord(recordType: thumbnailRecordType, recordID: recordID)
        record["asset"] = CKAsset(fileURL: fileURL)
        record["sha256"] = recordID.recordName as CKRecordValue
        record["byteCount"] = NSNumber(value: max(0, byteCount))
        record["createdAt"] = createdAt as CKRecordValue
        return record
    }

    internal static func thumbnailAssetMetadata(
        from record: CKRecord
    ) -> (assetID: String, fileURL: URL, byteCount: Int)? {
        guard record.recordType == thumbnailRecordType,
              let validID = ScriptPackaging.validatedThumbnailAssetID(record.recordID.recordName),
              let asset = record["asset"] as? CKAsset,
              let fileURL = asset.fileURL else {
            return nil
        }
        if let declaredSHA = record["sha256"] as? String,
           declaredSHA != validID {
            return nil
        }
        let byteCount = (record["byteCount"] as? NSNumber)?.intValue ?? 0
        return (validID, fileURL, byteCount)
    }

    func pushThumbnails(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        forceVerify: Bool
    ) async throws -> Set<String> {
        try await pushThumbnailsWithOutcome(
            assetIDs: assetIDs,
            thumbnailStore: thumbnailStore,
            forceVerify: forceVerify
        ).uploadedIDs
    }

    func pushThumbnailsWithOutcome(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        forceVerify: Bool
    ) async throws -> ThumbnailPushOutcome {
        let validIDs = Set(assetIDs.compactMap { ScriptPackaging.validatedThumbnailAssetID($0) })
        guard !validIDs.isEmpty else { return ThumbnailPushOutcome() }
        let alreadyUploaded = forceVerify ? Set<String>() : validIDs.intersection(uploadedThumbnailAssetIDs)
        let pending = (forceVerify ? validIDs : validIDs.subtracting(uploadedThumbnailAssetIDs)).sorted()
        guard !pending.isEmpty else { return ThumbnailPushOutcome(uploadedIDs: alreadyUploaded) }
        guard let container = containerIfEntitled() else {
            return ThumbnailPushOutcome(uploadedIDs: alreadyUploaded, nonFatalSkippedIDs: Set(pending))
        }

        let db = container.privateCloudDatabase
        do {
            try await ensureThumbnailsZoneExists(in: db)
        } catch {
            if Self.isUnknownItemError(error) {
                let pendingSet = Set(pending)
                return ThumbnailPushOutcome(
                    uploadedIDs: alreadyUploaded,
                    nonFatalSkippedIDs: pendingSet,
                    schemaUnavailableIDs: pendingSet
                )
            }
            throw error
        }

        var outcome = ThumbnailPushOutcome(uploadedIDs: alreadyUploaded)
        var newlyUploaded = Set<String>()
        defer {
            if !newlyUploaded.isEmpty {
                uploadedThumbnailAssetIDs.formUnion(newlyUploaded)
                saveUploadedThumbnailIDs()
            }
        }

        var offset = 0
        while offset < pending.count {
            let end = min(offset + Self.maxThumbnailUploadBatchCount, pending.count)
            let chunk = Array(pending[offset..<end])
            offset = end
            let batchOutcome = try await pushThumbnailBatch(
                chunk,
                in: db,
                thumbnailStore: thumbnailStore,
                allowSplit: true,
                allowZoneRetry: true
            )
            newlyUploaded.formUnion(batchOutcome.uploadedIDs)
            outcome.formUnion(batchOutcome)
        }
        return outcome
    }

    private func pushThumbnailBatch(
        _ batch: [String],
        in db: CKDatabase,
        thumbnailStore: ScriptThumbnailStore,
        allowSplit: Bool,
        allowZoneRetry: Bool
    ) async throws -> ThumbnailPushOutcome {
        guard !batch.isEmpty else { return ThumbnailPushOutcome() }

        var outcome = ThumbnailPushOutcome()
        var records: [CKRecord] = []
        var tempURLs: [URL] = []
        defer {
            for tempURL in tempURLs {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        for assetID in batch {
            // Skip missing or corrupt (`hashMismatch`) local assets non-fatally so script/folder/snippet sync never wedges (`FAIL-3`).
            guard let uploadCopy = try? await thumbnailStore.makeTemporaryUploadCopy(forAssetID: assetID),
                  let record = Self.makeThumbnailRecord(
                    assetID: assetID,
                    fileURL: uploadCopy.url,
                    byteCount: uploadCopy.byteCount
                  ) else {
                outcome.nonFatalSkippedIDs.insert(assetID)
                continue
            }
            tempURLs.append(uploadCopy.url)
            records.append(record)
        }
        guard !records.isEmpty else { return outcome }

        do {
            let result = try await db.modifyRecords(
                saving: records,
                deleting: [],
                savePolicy: .ifServerRecordUnchanged,
                atomically: false
            )
            var zoneResetFailedIDs: [String] = []
            for (recordID, saveResult) in result.saveResults {
                guard let validID = ScriptPackaging.validatedThumbnailAssetID(recordID.recordName) else { continue }
                switch saveResult {
                case .success:
                    outcome.uploadedIDs.insert(validID)
                case .failure(let error):
                    if let ckError = error as? CKError {
                        if ckError.code == .serverRecordChanged {
                            // Content-addressed record already exists identically on server -> idempotent success.
                            outcome.uploadedIDs.insert(validID)
                            continue
                        }
                        if Self.isZoneOrTokenResetError(ckError) {
                            zoneResetFailedIDs.append(validID)
                            continue
                        }
                        if Self.isUnknownItemError(ckError) {
                            // Pre-Production schema rollout: non-fatal skip, kept in pending uploads until schema deploys.
                            outcome.nonFatalSkippedIDs.insert(validID)
                            outcome.schemaUnavailableIDs.insert(validID)
                            continue
                        }
                    }
                }
            }
            if !zoneResetFailedIDs.isEmpty {
                clearUploadedThumbnailIDs()
                hasVerifiedThumbnailsZoneThisLaunch = false
                if allowZoneRetry {
                    try await ensureThumbnailsZoneExists(in: db)
                    let retried = try await pushThumbnailBatch(
                        zoneResetFailedIDs,
                        in: db,
                        thumbnailStore: thumbnailStore,
                        allowSplit: false,
                        allowZoneRetry: false
                    )
                    outcome.formUnion(retried)
                }
            }
            return outcome
        } catch {
            if let ckError = error as? CKError {
                if ckError.code == .limitExceeded, allowSplit, batch.count > 1 {
                    let mid = batch.count / 2
                    var combined = try await pushThumbnailBatch(
                        Array(batch[..<mid]),
                        in: db,
                        thumbnailStore: thumbnailStore,
                        allowSplit: true,
                        allowZoneRetry: allowZoneRetry
                    )
                    let second = try await pushThumbnailBatch(
                        Array(batch[mid...]),
                        in: db,
                        thumbnailStore: thumbnailStore,
                        allowSplit: true,
                        allowZoneRetry: allowZoneRetry
                    )
                    combined.formUnion(second)
                    return combined
                }
                if Self.isZoneOrTokenResetError(ckError), allowZoneRetry {
                    clearUploadedThumbnailIDs()
                    hasVerifiedThumbnailsZoneThisLaunch = false
                    try await ensureThumbnailsZoneExists(in: db)
                    return try await pushThumbnailBatch(
                        batch,
                        in: db,
                        thumbnailStore: thumbnailStore,
                        allowSplit: false,
                        allowZoneRetry: false
                    )
                }
                if Self.isUnknownItemError(ckError) {
                    let attemptedIDs = Set(records.compactMap {
                        ScriptPackaging.validatedThumbnailAssetID($0.recordID.recordName)
                    })
                    outcome.nonFatalSkippedIDs.formUnion(attemptedIDs)
                    outcome.schemaUnavailableIDs.formUnion(attemptedIDs)
                    return outcome
                }
            }
            throw error
        }
    }

    func fetchThumbnails(
        assetIDs: Set<String>,
        thumbnailStore: ScriptThumbnailStore,
        keepingReferencedIDs: Set<String>?
    ) async throws -> Set<String> {
        let validIDs = Set(assetIDs.compactMap { ScriptPackaging.validatedThumbnailAssetID($0) })
        guard !validIDs.isEmpty else { return [] }
        let missing = await thumbnailStore.missingAssetIDs(among: validIDs).sorted()
        guard !missing.isEmpty else { return [] }
        guard let container = containerIfEntitled() else { return [] }

        let db = container.privateCloudDatabase
        do {
            try await ensureThumbnailsZoneExists(in: db)
        } catch {
            if Self.isZoneOrTokenResetError(error) {
                clearUploadedThumbnailIDs()
                hasVerifiedThumbnailsZoneThisLaunch = false
                return []
            }
            if Self.isUnknownItemError(error) {
                return []
            }
            throw error
        }

        var fetched = Set<String>()
        var didChangeUploadedSet = false
        defer {
            if didChangeUploadedSet {
                saveUploadedThumbnailIDs()
            }
        }

        let capped = Array(missing.prefix(16))
        var offset = 0
        while offset < capped.count {
            let end = min(offset + Self.maxThumbnailFetchBatchCount, capped.count)
            let chunk = Array(capped[offset..<end])
            offset = end
            let recordIDs = chunk.compactMap { Self.thumbnailRecordID(forAssetID: $0) }
            guard !recordIDs.isEmpty else { continue }

            do {
                let results = try await db.records(
                    for: recordIDs,
                    desiredKeys: ["asset", "sha256", "byteCount"]
                )
                for (recordID, outcome) in results {
                    switch outcome {
                    case .success(let record):
                        guard let meta = Self.thumbnailAssetMetadata(from: record) else { continue }
                        if (try? await thumbnailStore.storeVerifiedRemoteFile(
                            at: meta.fileURL,
                            expectedAssetID: meta.assetID,
                            keepingReferencedIDs: keepingReferencedIDs
                        )) != nil {
                            fetched.insert(meta.assetID)
                            if uploadedThumbnailAssetIDs.insert(meta.assetID).inserted {
                                didChangeUploadedSet = true
                            }
                        }
                    case .failure(let error):
                        if Self.isUnknownItemError(error),
                           let validID = ScriptPackaging.validatedThumbnailAssetID(recordID.recordName),
                           uploadedThumbnailAssetIDs.remove(validID) != nil {
                            didChangeUploadedSet = true
                        } else if Self.isZoneOrTokenResetError(error) {
                            clearUploadedThumbnailIDs()
                            didChangeUploadedSet = false
                            hasVerifiedThumbnailsZoneThisLaunch = false
                        }
                    }
                }
            } catch {
                if Self.isUnknownItemError(error) || Self.isZoneOrTokenResetError(error) {
                    if Self.isZoneOrTokenResetError(error) {
                        clearUploadedThumbnailIDs()
                        didChangeUploadedSet = false
                        hasVerifiedThumbnailsZoneThisLaunch = false
                    }
                    break
                }
                throw error
            }
        }
        return fetched
    }

    func deleteOrphanedThumbnails(assetIDs: Set<String>) async throws -> Set<String> {
        let validIDs = Set(assetIDs.compactMap { ScriptPackaging.validatedThumbnailAssetID($0) })
        guard !validIDs.isEmpty else { return [] }
        guard let container = containerIfEntitled() else { return [] }

        let db = container.privateCloudDatabase
        do {
            try await ensureThumbnailsZoneExists(in: db)
        } catch {
            if Self.isUnknownItemError(error) || Self.isZoneOrTokenResetError(error) {
                forgetUploadedThumbnailIDs(validIDs)
                return validIDs
            }
            throw error
        }

        let sortedIDs = validIDs.sorted()
        var deleted = Set<String>()
        var offset = 0
        while offset < sortedIDs.count {
            let end = min(offset + Self.maxBatchRecordCount, sortedIDs.count)
            let chunk = Array(sortedIDs[offset..<end])
            offset = end
            let recordIDs = chunk.compactMap { Self.thumbnailRecordID(forAssetID: $0) }
            guard !recordIDs.isEmpty else { continue }

            do {
                let result = try await db.modifyRecords(
                    saving: [],
                    deleting: recordIDs,
                    atomically: false
                )
                for (recordID, outcome) in result.deleteResults {
                    guard let validID = ScriptPackaging.validatedThumbnailAssetID(recordID.recordName) else { continue }
                    switch outcome {
                    case .success:
                        deleted.insert(validID)
                    case .failure(let error):
                        if Self.isUnknownItemError(error) {
                            deleted.insert(validID)
                        }
                    }
                }
            } catch {
                if Self.isUnknownItemError(error) || Self.isZoneOrTokenResetError(error) {
                    deleted.formUnion(chunk)
                    if Self.isZoneOrTokenResetError(error) {
                        hasVerifiedThumbnailsZoneThisLaunch = false
                    }
                    continue
                }
                throw error
            }
        }
        forgetUploadedThumbnailIDs(deleted)
        return deleted
    }

    static func loadUploadedThumbnailIDs(from defaults: UserDefaults) -> Set<String> {
        guard let raw = defaults.stringArray(forKey: uploadedThumbnailsDefaultsKey) else { return [] }
        return Set(raw.compactMap { ScriptPackaging.validatedThumbnailAssetID($0) })
    }

    private func saveUploadedThumbnailIDs() {
        defaults.set(Array(uploadedThumbnailAssetIDs).sorted(), forKey: Self.uploadedThumbnailsDefaultsKey)
    }

    private func clearUploadedThumbnailIDs() {
        uploadedThumbnailAssetIDs.removeAll()
        defaults.removeObject(forKey: Self.uploadedThumbnailsDefaultsKey)
    }

    internal func forgetUploadedThumbnailIDs(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let before = uploadedThumbnailAssetIDs.count
        uploadedThumbnailAssetIDs.subtract(ids)
        if uploadedThumbnailAssetIDs.count != before {
            saveUploadedThumbnailIDs()
        }
    }

    private func loadSavedChangeToken() -> CKServerChangeToken? {
        guard let data = defaults.data(forKey: Self.zoneChangeTokenDefaultsKey) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }

    private func saveChangeToken(_ token: CKServerChangeToken) {
        if let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) {
            defaults.set(data, forKey: Self.zoneChangeTokenDefaultsKey)
        }
    }

    private func clearSavedChangeToken() {
        defaults.removeObject(forKey: Self.zoneChangeTokenDefaultsKey)
    }

    private static func isZoneOrTokenResetError(_ error: Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        let resetCodes: Set<CKError.Code> = [.changeTokenExpired, .zoneNotFound, .userDeletedZone]
        if resetCodes.contains(ckError.code) {
            return true
        }
        if ckError.code == .partialFailure, let partials = ckError.partialErrorsByItemID {
            return partials.values.contains { itemError in
                guard let nested = itemError as? CKError else { return false }
                return resetCodes.contains(nested.code)
            }
        }
        return false
    }

    internal static func chunkScriptsForCloudKit(_ scripts: [DanteScript]) -> [[DanteScript]] {
        var chunks: [[DanteScript]] = []
        var current: [DanteScript] = []
        var currentBytes = 0

        for script in scripts {
            let estimatedBytes = script.estimatedPayloadUTF8Bytes + 256
            if !current.isEmpty,
               (current.count >= maxBatchRecordCount || currentBytes + estimatedBytes > maxBatchByteSize) {
                chunks.append(current)
                current = []
                currentBytes = 0
            }
            current.append(script)
            currentBytes += estimatedBytes
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    private static func sha256Hex(_ input: String) -> String {
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
        #else
        return String(input.hashValue)
        #endif
    }
}
#endif

// MARK: - Synced Baseline Fingerprint

nonisolated struct SyncedScriptFingerprint: Codable, Equatable, Sendable {
    let syncTimestampMillis: Int64
    let isDeleted: Bool
    let contentDigest: String

    init(script: DanteScript) {
        self.syncTimestampMillis = Int64((script.syncTimestamp.timeIntervalSince1970 * 1000.0).rounded())
        self.isDeleted = script.isDeleted
        let canonical = script.canonicalTieBreakerKey
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: Data(canonical.utf8))
        self.contentDigest = digest.map { String(format: "%02x", $0) }.joined()
        #else
        self.contentDigest = canonical
        #endif
    }
}

// MARK: - Sync Coordinator

@MainActor
final class ScriptSyncCoordinator {
    private static let baselineDefaultsKey = "dante.cloudkit.syncedBaseline.v1"
    private static let pendingCloudThumbnailDeletesDefaultsKey = "dante.cloudkit.pendingThumbnailDeletes.v1"
    private static let pendingThumbnailUploadsDefaultsKey = "dante.cloudkit.pendingThumbnailUploads.v1"

    private let transport: any ScriptSyncTransport
    private let baselineDefaults: UserDefaults?
    private let thumbnailStore: ScriptThumbnailStore?
    private(set) var status: ScriptSyncStatus = .idle(lastSynced: nil)
    private(set) var lastSyncedAt: Date?
    private(set) var lastHardDeletedIDs: Set<UUID> = []
    var onStatusChange: ((ScriptSyncStatus) -> Void)?
    var onThumbnailsHydrated: ((Set<String>) -> Void)?
    var isLiveSessionActiveProvider: (() -> Bool)?
    var prioritizedScriptIDProvider: (() -> UUID?)?
    var referencedThumbnailIDsProvider: (() -> Set<String>)?

    private var lastCloudBaselineByID: [UUID: SyncedScriptFingerprint]?
    private var pendingCloudThumbnailDeletes: Set<String>
    private var pendingThumbnailUploadIDs: Set<String>
    private var inFlightHydrationTasks: [String: Task<Bool, Never>] = [:]
    private var activeTask: Task<[DanteScript], Never>?
    private var activeAuxiliarySyncTask: Task<Void, Never>?
    private var queuedSnapshotProvider: (@MainActor () -> [DanteScript])?
    private var queuedEnabled: Bool = true
    private var queuedPullOnly: Bool = true

    init(
        transport: any ScriptSyncTransport,
        baselineDefaults: UserDefaults? = nil,
        thumbnailStore: ScriptThumbnailStore? = nil
    ) {
        self.transport = transport
        self.baselineDefaults = baselineDefaults
        self.thumbnailStore = thumbnailStore
        self.lastCloudBaselineByID = Self.loadBaseline(from: baselineDefaults)
        self.pendingCloudThumbnailDeletes = Self.loadPendingCloudThumbnailDeletes(from: baselineDefaults)
        self.pendingThumbnailUploadIDs = Self.loadPendingThumbnailUploads(from: baselineDefaults)
    }

    static func makeDefault(thumbnailStore: ScriptThumbnailStore? = nil) -> ScriptSyncCoordinator {
        #if canImport(CloudKit)
        return ScriptSyncCoordinator(
            transport: CloudKitScriptSyncTransport(),
            baselineDefaults: .standard,
            thumbnailStore: thumbnailStore
        )
        #else
        return ScriptSyncCoordinator(
            transport: InMemoryScriptSyncTransport(available: false),
            thumbnailStore: thumbnailStore
        )
        #endif
    }

    nonisolated static func defaultUnavailableMessage() -> String {
        #if os(macOS)
        #if canImport(CloudKit)
        if !CloudKitScriptSyncTransport.hasCloudKitEntitlement() {
            return "Direct download uses Local Wi-Fi Sync. Enable it in Settings → General."
        }
        #endif
        #endif
        return "Sign in to iCloud to sync scripts across Mac, iPhone, and iPad."
    }

    func setEnabled(_ enabled: Bool) {
        if !enabled {
            updateStatus(.disabled)
        } else if case .disabled = status {
            updateStatus(.idle(lastSynced: lastSyncedAt))
        }
    }

    func registerSubscriptionIfNeeded(enabled: Bool) async {
        guard enabled else { return }
        guard await transport.availability() == .available else { return }
        await applyPendingTransportResetIfNeeded()
        try? await transport.ensureSubscription()
    }

    /// Queues content-addressed thumbnail hashes for reference-verified deletion from `DanteThumbnailsZone`
    /// during the next foreground sync after the scrubbed script/tombstone push succeeds (`SEC-3`).
    func enqueueCloudThumbnailDeletes(_ assetIDs: Set<String>) {
        let validIDs = Set(assetIDs.compactMap { ScriptPackaging.validatedThumbnailAssetID($0) })
        guard !validIDs.isEmpty else { return }
        let before = pendingCloudThumbnailDeletes
        pendingCloudThumbnailDeletes.formUnion(validIDs)
        if pendingCloudThumbnailDeletes != before {
            savePendingCloudThumbnailDeletes()
        }
    }

    var pendingCloudThumbnailDeleteIDsSnapshot: Set<String> {
        pendingCloudThumbnailDeletes
    }

    var pendingThumbnailUploadIDsSnapshot: Set<String> {
        pendingThumbnailUploadIDs
    }

    /// On-demand single-asset CloudKit hydration triggered by view appearance when a synced script's
    /// thumbnail binary is not yet cached locally (`COR-3`, `PERF-2`). Coalesced per `assetID`.
    @discardableResult
    func hydrateThumbnailIfNeeded(
        assetID: String,
        enabled: Bool,
        keepingReferencedIDs: Set<String>? = nil
    ) async -> Bool {
        guard enabled,
              let thumbnailStore,
              let validID = ScriptPackaging.validatedThumbnailAssetID(assetID) else {
            return false
        }
        if await thumbnailStore.hasAsset(validID) {
            return true
        }
        if isLiveSessionActiveProvider?() == true {
            return false
        }
        if let existing = inFlightHydrationTasks[validID] {
            return await existing.value
        }
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            guard await self.transport.availability() == .available else {
                return false
            }
            await self.applyPendingTransportResetIfNeeded()
            let keptIDs = keepingReferencedIDs ?? self.referencedThumbnailIDsProvider?()
            let fetched = (try? await self.transport.fetchThumbnails(
                assetIDs: [validID],
                thumbnailStore: thumbnailStore,
                keepingReferencedIDs: keptIDs
            )) ?? []
            if fetched.contains(validID) {
                self.onThumbnailsHydrated?(fetched)
                return true
            }
            return false
        }
        inFlightHydrationTasks[validID] = task
        let outcome = await task.value
        inFlightHydrationTasks.removeValue(forKey: validID)
        return outcome
    }

    private func resetCoordinatorSyncMetadata() {
        lastCloudBaselineByID = nil
        lastHardDeletedIDs.removeAll()
        pendingCloudThumbnailDeletes.removeAll()
        pendingThumbnailUploadIDs.removeAll()
        clearBaseline()
        clearPendingCloudThumbnailDeletes()
        clearPendingThumbnailUploads()
    }

    private func applyPendingTransportResetIfNeeded() async {
        if await transport.consumePendingCoordinatorStateReset() {
            resetCoordinatorSyncMetadata()
        }
    }

    func handleAccountChanged() async {
        // Drain any in-flight sync pass from the previous account before wiping local sync state.
        if let inFlight = activeTask {
            queuedSnapshotProvider = nil
            _ = await inFlight.value
        }
        if let auxInFlight = activeAuxiliarySyncTask {
            await auxInFlight.value
        }
        resetCoordinatorSyncMetadata()
        await transport.resetAccountState()
    }

    /// Pure pull invoked by APNs silent push notifications — fetches remote deltas,
    /// merges with the live local snapshot, and pushes ZERO records back to eliminate
    /// cross-device push echo loops. Awaits any in-flight sync cycle to completion.
    func pullRemoteChanges(
        snapshotProvider: @escaping @MainActor () -> [DanteScript],
        enabled: Bool
    ) async -> (scripts: [DanteScript], result: BackgroundPullResult) {
        guard enabled else {
            updateStatus(.disabled)
            return (snapshotProvider(), .noData)
        }
        let before = snapshotProvider()
        let merged = await enqueueAndAwait(
            snapshotProvider: snapshotProvider,
            enabled: enabled,
            pullOnly: true
        )
        if case .offline = status {
            return (merged, .failed)
        }
        let changed = merged != before
        return (merged, changed ? .newData : .noData)
    }

    /// Reads the latest remote snippets hydrated by the preceding zone pull (e.g. APNs silent push)
    /// without issuing an outbound push echo.
    func fetchCachedRemoteSnippets() async -> [StudioSnippet] {
        (try? await transport.fetchAllSnippets()) ?? []
    }

    /// Pulls remote scripts, merges with `localScripts` using deterministic LWW,
    /// pushes only changed local scripts back to CloudKit, and returns the merged snapshot.
    func synchronize(localScripts: [DanteScript], enabled: Bool) async -> [DanteScript] {
        await synchronize(snapshotProvider: { localScripts }, enabled: enabled)
    }

    /// Coalesced single-flight bidirectional sync reading live local scripts via `snapshotProvider`.
    func synchronize(
        snapshotProvider: @escaping @MainActor () -> [DanteScript],
        enabled: Bool
    ) async -> [DanteScript] {
        await enqueueAndAwait(
            snapshotProvider: snapshotProvider,
            enabled: enabled,
            pullOnly: false
        )
    }

    /// Pulls remote scripts, folders, and snippets, merges with deterministic LWW, pushes dirty
    /// local changes (excluding untouched starter seeds), and transitions to `.offline` if folder
    /// or snippet sync fails (excluding `.unknownItem` on legacy schemas).
    func synchronize(
        localScripts: [DanteScript],
        localFolders: [DanteFolder],
        localSnippets: [StudioSnippet] = [],
        enabled: Bool
    ) async -> ScriptLibrarySyncSnapshot {
        await synchronize(
            scriptsProvider: { localScripts },
            foldersProvider: { localFolders },
            snippetsProvider: { localSnippets },
            enabled: enabled
        )
    }

    /// Live-provider bidirectional sync so edits typed during async network awaits are preserved.
    func synchronize(
        scriptsProvider: @escaping @MainActor () -> [DanteScript],
        foldersProvider: @escaping @MainActor () -> [DanteFolder],
        snippetsProvider: @escaping @MainActor () -> [StudioSnippet],
        enabled: Bool
    ) async -> ScriptLibrarySyncSnapshot {
        let mergedScripts = await synchronize(snapshotProvider: scriptsProvider, enabled: enabled)
        guard enabled, case .idle = status else {
            return ScriptLibrarySyncSnapshot(
                scripts: mergedScripts,
                folders: foldersProvider(),
                snippets: snippetsProvider()
            )
        }

        // Wait for any prior folder/snippet push phase to finish so concurrent callers never
        // overlap `transport.push(folders:)` / `transport.push(snippets:)` writes.
        while let inFlight = activeAuxiliarySyncTask {
            await inFlight.value
        }

        let auxTask = Task { @MainActor () -> (folders: [DanteFolder], snippets: [StudioSnippet], encounteredSyncError: Bool) in
            var mergedFolders = foldersProvider()
            var mergedSnippets = snippetsProvider()
            var encounteredSyncError = false

            // 1. Folders sync (isolated so snippet sync still runs and folder errors never drop scripts)
            do {
                let remoteFolders = try await transport.fetchAllFolders()
                mergedFolders = DanteFolder.merge(local: foldersProvider(), remote: remoteFolders)
                let remoteByID = Dictionary(uniqueKeysWithValues: remoteFolders.map { ($0.id, $0) })
                let dirtyFolders = mergedFolders.filter { folder in
                    guard let remote = remoteByID[folder.id] else { return true }
                    return !folder.isSyncEquivalent(to: remote)
                }
                if !dirtyFolders.isEmpty {
                    do {
                        try await transport.push(folders: dirtyFolders)
                    } catch {
                        #if canImport(CloudKit)
                        if !CloudKitScriptSyncTransport.isUnknownItemError(error) {
                            encounteredSyncError = true
                        }
                        #else
                        encounteredSyncError = true
                        #endif
                    }
                }
            } catch {
                encounteredSyncError = true
            }

            // 2. Studio Snippets sync (isolated; excludes untouched seedEpoch starters from outbound pushes)
            do {
                let remoteSnippets = try await transport.fetchAllSnippets()
                mergedSnippets = StudioSnippet.merge(local: snippetsProvider(), remote: remoteSnippets)
                let remoteByID = Dictionary(remoteSnippets.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
                let dirtySnippets = mergedSnippets.filter { snippet in
                    if snippet.isUntouchedStarterSeed {
                        return false
                    }
                    guard let remote = remoteByID[snippet.id] else { return true }
                    return !snippet.isSyncEquivalent(to: remote)
                }
                if !dirtySnippets.isEmpty {
                    do {
                        try await transport.push(snippets: dirtySnippets)
                        // Re-merge cached remote snippets so any `.serverRecordChanged` server winners
                        // resolved during `push(snippets:)` surface immediately to callers.
                        if let postPushRemote = try? await transport.fetchAllSnippets() {
                            mergedSnippets = StudioSnippet.merge(local: mergedSnippets, remote: postPushRemote)
                        }
                    } catch {
                        #if canImport(CloudKit)
                        if !CloudKitScriptSyncTransport.isUnknownItemError(error) {
                            encounteredSyncError = true
                        }
                        #else
                        encounteredSyncError = true
                        #endif
                    }
                }
            } catch {
                encounteredSyncError = true
            }

            return (mergedFolders, mergedSnippets, encounteredSyncError)
        }
        let waitTask = Task { @MainActor in _ = await auxTask.value }
        activeAuxiliarySyncTask = waitTask
        let auxResult = await auxTask.value
        activeAuxiliarySyncTask = nil

        if auxResult.encounteredSyncError {
            updateStatus(.offline)
        }
        return ScriptLibrarySyncSnapshot(
            scripts: mergedScripts,
            folders: auxResult.folders,
            snippets: auxResult.snippets
        )
    }

    private func enqueueAndAwait(
        snapshotProvider: @escaping @MainActor () -> [DanteScript],
        enabled: Bool,
        pullOnly: Bool
    ) async -> [DanteScript] {
        if let existingTask = activeTask {
            queuedSnapshotProvider = snapshotProvider
            queuedEnabled = enabled
            queuedPullOnly = queuedPullOnly && pullOnly
            return await existingTask.value
        }

        let task = Task { @MainActor [weak self] () -> [DanteScript] in
            guard let self else { return snapshotProvider() }
            self.lastHardDeletedIDs.removeAll()
            var currentProvider = snapshotProvider
            var currentEnabled = enabled
            var currentPullOnly = pullOnly
            var carryover: [DanteScript]? = nil
            var latestResult = currentProvider()

            while true {
                latestResult = await self.performSyncPass(
                    snapshotProvider: currentProvider,
                    carryoverScripts: carryover,
                    enabled: currentEnabled,
                    pullOnly: currentPullOnly
                )
                carryover = latestResult
                guard let nextProvider = self.queuedSnapshotProvider else { break }
                currentProvider = nextProvider
                currentEnabled = self.queuedEnabled
                currentPullOnly = self.queuedPullOnly
                self.queuedSnapshotProvider = nil
                self.queuedPullOnly = true
            }
            self.activeTask = nil
            return latestResult
        }
        activeTask = task
        return await task.value
    }

    private func performSyncPass(
        snapshotProvider: @MainActor () -> [DanteScript],
        carryoverScripts: [DanteScript]?,
        enabled: Bool,
        pullOnly: Bool
    ) async -> [DanteScript] {
        let baseLocal: [DanteScript]
        if let carryoverScripts {
            baseLocal = DanteScript.merge(local: snapshotProvider(), remote: carryoverScripts)
        } else {
            baseLocal = snapshotProvider()
        }

        guard enabled else {
            updateStatus(.disabled)
            return baseLocal
        }

        switch await transport.availability() {
        case .available:
            break
        case .temporarilyUnavailable:
            updateStatus(.offline)
            return baseLocal
        case .unavailable(let reason):
            updateStatus(.unavailable(reason))
            return baseLocal
        }

        // Propagate any cold-launch account switch detected inside `transport.availability()`
        // BEFORE consulting `lastCloudBaselineByID`, `pendingCloudThumbnailDeletes`, or `pendingThumbnailUploadIDs`.
        await applyPendingTransportResetIfNeeded()

        updateStatus(.syncing)
        var fetchedMerged: [DanteScript]? = nil
        do {
            if !pullOnly {
                try? await transport.ensureSubscription()
            }

            let changesResult: ScriptZoneChangesResult
            if !pullOnly && lastCloudBaselineByID == nil {
                let allRemote = try await transport.fetchAllScripts()
                changesResult = ScriptZoneChangesResult(
                    changedScripts: allRemote,
                    deletedScriptIDs: [],
                    isFullSnapshot: true
                )
            } else {
                changesResult = try await transport.fetchChanges()
            }

            // Propagate any zone deletion / user reset detected during `fetchChanges()`.
            await applyPendingTransportResetIfNeeded()

            // Re-read LIVE local scripts after the network await AND merge any prior
            // coalesced pass result so neither typing nor Pass-1 deltas are ever lost.
            let liveSnapshot = snapshotProvider()
            let effectiveLocal: [DanteScript]
            if let carryoverScripts {
                effectiveLocal = DanteScript.merge(local: liveSnapshot, remote: carryoverScripts)
            } else {
                effectiveLocal = liveSnapshot
            }
            var merged = DanteScript.merge(local: effectiveLocal, remote: changesResult.changedScripts)

            // Apply CloudKit hard-deletions only for locally present scripts with no unpushed local edit.
            if !changesResult.deletedScriptIDs.isEmpty {
                let deletedSet = Set(changesResult.deletedScriptIDs)
                var appliedHardDeletes: Set<UUID> = []
                merged.removeAll { script in
                    guard deletedSet.contains(script.id) else { return false }
                    guard let knownCloud = lastCloudBaselineByID?[script.id] else { return false }
                    if SyncedScriptFingerprint(script: script) == knownCloud {
                        appliedHardDeletes.insert(script.id)
                        return true
                    }
                    return false
                }
                lastHardDeletedIDs.formUnion(appliedHardDeletes)
            }
            fetchedMerged = merged

            // Update baseline cleanly: NEVER promote a nil baseline from a cold partial delta.
            if changesResult.isFullSnapshot {
                var nextBaseline: [UUID: SyncedScriptFingerprint] = [:]
                for script in changesResult.changedScripts {
                    nextBaseline[script.id] = SyncedScriptFingerprint(script: script)
                }
                lastCloudBaselineByID = nextBaseline
                saveBaseline(nextBaseline)
            } else if var baseline = lastCloudBaselineByID {
                for script in changesResult.changedScripts {
                    baseline[script.id] = SyncedScriptFingerprint(script: script)
                }
                for deletedID in changesResult.deletedScriptIDs {
                    baseline.removeValue(forKey: deletedID)
                }
                lastCloudBaselineByID = baseline
                saveBaseline(baseline)
            }

            if !pullOnly {
                let baseline = lastCloudBaselineByID ?? [:]
                let toPush = Self.scriptsNeedingPush(merged: merged, cloudBaseline: baseline)

                // Upload dirty thumbnails to `DanteThumbnailsZone` BEFORE pushing referencing script records (`COR-3`).
                var failedThumbnailUploads = Set<String>()
                if let thumbnailStore {
                    let retainedByMerged = Self.referencedThumbnailIDs(in: merged, includeRecentlyDeleted: true)
                    let shouldForceVerify = changesResult.isFullSnapshot
                        || !changesResult.deletedScriptIDs.isEmpty
                        || changesResult.changedScripts.contains(where: { $0.isPermanentlyDeleted })
                    var uploadCandidates = Self.referencedThumbnailIDs(in: toPush, includeRecentlyDeleted: true)
                    uploadCandidates.formUnion(pendingThumbnailUploadIDs.intersection(retainedByMerged))
                    if shouldForceVerify {
                        // Self-healing re-upload if an offline peer still holds a locally cached shared thumbnail (`FAIL-1`).
                        uploadCandidates.formUnion(retainedByMerged)
                    }
                    let beforePendingUploads = pendingThumbnailUploadIDs
                    if !uploadCandidates.isEmpty {
                        var locallyPresent = Set<String>()
                        for assetID in uploadCandidates {
                            if await thumbnailStore.hasAsset(assetID) {
                                locallyPresent.insert(assetID)
                            }
                        }
                        if !locallyPresent.isEmpty {
                            let thumbOutcome: ThumbnailPushOutcome
                            do {
                                thumbOutcome = try await transport.pushThumbnailsWithOutcome(
                                    assetIDs: locallyPresent,
                                    thumbnailStore: thumbnailStore,
                                    forceVerify: shouldForceVerify
                                )
                            } catch {
                                // Transient transport failure -> withhold referencing scripts so they retry (`COR-3`).
                                thumbOutcome = ThumbnailPushOutcome()
                            }
                            let retriableFailures = locallyPresent
                                .subtracting(thumbOutcome.uploadedIDs)
                                .subtracting(thumbOutcome.nonFatalSkippedIDs)
                            let permanentLocalSkips = thumbOutcome.nonFatalSkippedIDs
                                .subtracting(thumbOutcome.schemaUnavailableIDs)
                            failedThumbnailUploads = retriableFailures
                            pendingThumbnailUploadIDs.subtract(thumbOutcome.uploadedIDs)
                            pendingThumbnailUploadIDs.subtract(permanentLocalSkips)
                            pendingThumbnailUploadIDs.formUnion(retriableFailures)
                            pendingThumbnailUploadIDs.formUnion(thumbOutcome.schemaUnavailableIDs)
                            if !thumbOutcome.uploadedIDs.isEmpty {
                                let beforeDeletes = pendingCloudThumbnailDeletes
                                pendingCloudThumbnailDeletes.subtract(thumbOutcome.uploadedIDs)
                                if pendingCloudThumbnailDeletes != beforeDeletes {
                                    savePendingCloudThumbnailDeletes()
                                }
                            }
                        }
                    }
                    pendingThumbnailUploadIDs.formIntersection(retainedByMerged)
                    if pendingThumbnailUploadIDs != beforePendingUploads {
                        savePendingThumbnailUploads()
                    }
                }

                // Never push scripts whose locally-present thumbnail hit a retriable upload failure (`COR-3`);
                // withhold them from push & baseline so they retry cleanly once the thumbnail reaches CloudKit.
                // Non-fatal skips (e.g., pre-Production `.unknownItem` schema rollout or corrupt local file)
                // NEVER withhold scripts or wedge folder/snippet sync.
                let eligibleToPush = failedThumbnailUploads.isEmpty
                    ? toPush
                    : toPush.filter { script in
                        guard let assetID = script.normalizedPackaging?.thumbnailAssetID else { return true }
                        return !failedThumbnailUploads.contains(assetID)
                    }
                let withheldScriptForThumbnailFailure = eligibleToPush.count < toPush.count

                if !eligibleToPush.isEmpty {
                    let pushOutcome = try await transport.pushWithResult(scripts: eligibleToPush)
                    await applyPendingTransportResetIfNeeded()

                    // Merge any server-winning .serverRecordChanged scripts back into our merged state
                    // so local state and baseline stay aligned with CloudKit.
                    let serverWinnersByID = Dictionary(
                        uniqueKeysWithValues: pushOutcome.resolvedServerWinners.map { ($0.id, $0) }
                    )
                    if !serverWinnersByID.isEmpty {
                        merged = DanteScript.merge(local: merged, remote: pushOutcome.resolvedServerWinners)
                        fetchedMerged = merged
                    }

                    if var updatedBaseline = lastCloudBaselineByID {
                        for script in eligibleToPush where pushOutcome.savedIDs.contains(script.id) {
                            let canonical = serverWinnersByID[script.id] ?? script
                            updatedBaseline[script.id] = SyncedScriptFingerprint(script: canonical)
                        }
                        lastCloudBaselineByID = updatedBaseline
                        saveBaseline(updatedBaseline)
                    }
                    if !pushOutcome.allSucceeded {
                        updateStatus(.offline)
                        return merged
                    }
                }

                if withheldScriptForThumbnailFailure {
                    updateStatus(.offline)
                    return merged
                }

                // Prune expired (>30d) tombstones from CloudKit during foreground sync.
                let now = Date()
                let cutoff = now.addingTimeInterval(-30.0 * 86_400)
                let expiredScripts = changesResult.changedScripts.filter { script in
                    guard let deletedAt = script.deletedAt else { return false }
                    return deletedAt < cutoff
                }
                let expiredCloudIDs = expiredScripts.map(\.id)
                let expiredCloudIDSet = Set(expiredCloudIDs)
                if !expiredCloudIDs.isEmpty {
                    let expiredThumbnails = Self.referencedThumbnailIDs(in: expiredScripts, includeRecentlyDeleted: true)
                    if !expiredThumbnails.isEmpty {
                        enqueueCloudThumbnailDeletes(expiredThumbnails)
                    }
                    try? await transport.deleteExpiredRecords(ids: expiredCloudIDs)
                }

                // Reference-verified CloudKit orphan thumbnail deletion (`SEC-3`, `FAIL-1`):
                // only runs once a full cloud baseline exists AND scrubbed scripts have already pushed.
                // Exclude newly expired tombstones so their unreferenced thumbnails are eligible for cleanup.
                let livePostPush = snapshotProvider()
                let nonExpiredMerged = expiredCloudIDSet.isEmpty
                    ? merged
                    : merged.filter { !expiredCloudIDSet.contains($0.id) }
                let nonExpiredLive = expiredCloudIDSet.isEmpty
                    ? livePostPush
                    : livePostPush.filter { !expiredCloudIDSet.contains($0.id) }
                let allRetained = Self.referencedThumbnailIDs(in: nonExpiredMerged, includeRecentlyDeleted: true)
                    .union(Self.referencedThumbnailIDs(in: nonExpiredLive, includeRecentlyDeleted: true))

                if lastCloudBaselineByID != nil, !pendingCloudThumbnailDeletes.isEmpty {
                    let beforeDeletes = pendingCloudThumbnailDeletes
                    pendingCloudThumbnailDeletes.subtract(allRetained)
                    if !pendingCloudThumbnailDeletes.isEmpty {
                        let deletedIDs = (try? await transport.deleteOrphanedThumbnails(
                            assetIDs: pendingCloudThumbnailDeletes
                        )) ?? []
                        pendingCloudThumbnailDeletes.subtract(deletedIDs)
                    }
                    if pendingCloudThumbnailDeletes != beforeDeletes {
                        savePendingCloudThumbnailDeletes()
                    }
                }

                // Lazy foreground thumbnail hydration (active script prioritized first; skipped during live prompter — `PERF-2`, `PERF-4`).
                if let thumbnailStore, isLiveSessionActiveProvider?() != true {
                    let activeScripts = merged.filter { !$0.isDeleted && !$0.isPermanentlyDeleted }
                    let activeReferenced = Self.referencedThumbnailIDs(in: activeScripts, includeRecentlyDeleted: false)
                    if !activeReferenced.isEmpty {
                        let missing = await thumbnailStore.missingAssetIDs(among: activeReferenced)
                        if !missing.isEmpty {
                            let keptForQuota = Self.referencedThumbnailIDs(in: merged, includeRecentlyDeleted: true)
                                .union(Self.referencedThumbnailIDs(in: snapshotProvider(), includeRecentlyDeleted: true))
                            var hydratedTotal = Set<String>()
                            var remainingBudget = 16
                            var remainingMissing = missing

                            if let activeID = prioritizedScriptIDProvider?(),
                               let activeAsset = activeScripts.first(where: { $0.id == activeID })?.normalizedPackaging?.thumbnailAssetID,
                               remainingMissing.contains(activeAsset) {
                                let activeFetched = (try? await transport.fetchThumbnails(
                                    assetIDs: [activeAsset],
                                    thumbnailStore: thumbnailStore,
                                    keepingReferencedIDs: keptForQuota
                                )) ?? []
                                hydratedTotal.formUnion(activeFetched)
                                remainingMissing.remove(activeAsset)
                                remainingBudget = max(0, remainingBudget - 1)
                            }

                            if remainingBudget > 0 && !remainingMissing.isEmpty {
                                var prioritized: [String] = []
                                var seen = Set<String>()
                                for script in activeScripts.sorted(by: { $0.updatedAt > $1.updatedAt }) {
                                    guard let assetID = script.normalizedPackaging?.thumbnailAssetID,
                                          remainingMissing.contains(assetID),
                                          seen.insert(assetID).inserted else {
                                        continue
                                    }
                                    prioritized.append(assetID)
                                    if prioritized.count >= remainingBudget {
                                        break
                                    }
                                }
                                if !prioritized.isEmpty {
                                    let batchFetched = (try? await transport.fetchThumbnails(
                                        assetIDs: Set(prioritized),
                                        thumbnailStore: thumbnailStore,
                                        keepingReferencedIDs: keptForQuota
                                    )) ?? []
                                    hydratedTotal.formUnion(batchFetched)
                                }
                            }

                            if !hydratedTotal.isEmpty {
                                onThumbnailsHydrated?(hydratedTotal)
                            }
                        }
                    }
                }
            }

            let syncedAt = Date()
            lastSyncedAt = syncedAt
            updateStatus(.idle(lastSynced: syncedAt))
            return merged
        } catch {
            await applyPendingTransportResetIfNeeded()
            updateStatus(.offline)
            // Preserve already-fetched remote deltas even if a subsequent push failed,
            // since CloudKit's zone change token already advanced past those deltas.
            if let fetchedMerged {
                return DanteScript.merge(local: snapshotProvider(), remote: fetchedMerged)
            }
            return baseLocal
        }
    }

    static func referencedThumbnailIDs(
        in scripts: [DanteScript],
        includeRecentlyDeleted: Bool
    ) -> Set<String> {
        var result = Set<String>()
        for script in scripts {
            if script.isPermanentlyDeleted { continue }
            if !includeRecentlyDeleted && script.isDeleted { continue }
            if let assetID = script.normalizedPackaging?.thumbnailAssetID {
                result.insert(assetID)
            }
        }
        return result
    }

    static func scriptsNeedingPush(
        merged: [DanteScript],
        cloudBaseline: [UUID: SyncedScriptFingerprint]
    ) -> [DanteScript] {
        merged.filter { script in
            // Never push an untouched default welcome seed back to CloudKit.
            if script.id == DanteScript.welcomeScriptID,
               script.syncTimestamp == DanteScript.welcomeSeedEpoch,
               !script.isDeleted {
                return false
            }
            let localFingerprint = SyncedScriptFingerprint(script: script)
            return cloudBaseline[script.id] != localFingerprint
        }
    }

    private static func loadBaseline(from defaults: UserDefaults?) -> [UUID: SyncedScriptFingerprint]? {
        guard let defaults,
              let data = defaults.data(forKey: baselineDefaultsKey),
              let raw = try? JSONDecoder().decode([String: SyncedScriptFingerprint].self, from: data) else {
            return nil
        }
        var result: [UUID: SyncedScriptFingerprint] = [:]
        for (key, value) in raw {
            if let id = UUID(uuidString: key) {
                result[id] = value
            }
        }
        return result
    }

    private func saveBaseline(_ baseline: [UUID: SyncedScriptFingerprint]) {
        guard let baselineDefaults else { return }
        var raw: [String: SyncedScriptFingerprint] = [:]
        for (id, fp) in baseline {
            raw[id.uuidString] = fp
        }
        if let data = try? JSONEncoder().encode(raw) {
            baselineDefaults.set(data, forKey: Self.baselineDefaultsKey)
        }
    }

    private func clearBaseline() {
        baselineDefaults?.removeObject(forKey: Self.baselineDefaultsKey)
    }

    private static func loadPendingCloudThumbnailDeletes(from defaults: UserDefaults?) -> Set<String> {
        guard let raw = defaults?.stringArray(forKey: pendingCloudThumbnailDeletesDefaultsKey) else {
            return []
        }
        return Set(raw.compactMap { ScriptPackaging.validatedThumbnailAssetID($0) })
    }

    private func savePendingCloudThumbnailDeletes() {
        guard let baselineDefaults else { return }
        if pendingCloudThumbnailDeletes.isEmpty {
            baselineDefaults.removeObject(forKey: Self.pendingCloudThumbnailDeletesDefaultsKey)
        } else {
            baselineDefaults.set(
                Array(pendingCloudThumbnailDeletes).sorted(),
                forKey: Self.pendingCloudThumbnailDeletesDefaultsKey
            )
        }
    }

    private func clearPendingCloudThumbnailDeletes() {
        baselineDefaults?.removeObject(forKey: Self.pendingCloudThumbnailDeletesDefaultsKey)
    }

    private static func loadPendingThumbnailUploads(from defaults: UserDefaults?) -> Set<String> {
        guard let raw = defaults?.stringArray(forKey: pendingThumbnailUploadsDefaultsKey) else {
            return []
        }
        return Set(raw.compactMap { ScriptPackaging.validatedThumbnailAssetID($0) })
    }

    private func savePendingThumbnailUploads() {
        guard let baselineDefaults else { return }
        if pendingThumbnailUploadIDs.isEmpty {
            baselineDefaults.removeObject(forKey: Self.pendingThumbnailUploadsDefaultsKey)
        } else {
            baselineDefaults.set(
                Array(pendingThumbnailUploadIDs).sorted(),
                forKey: Self.pendingThumbnailUploadsDefaultsKey
            )
        }
    }

    private func clearPendingThumbnailUploads() {
        baselineDefaults?.removeObject(forKey: Self.pendingThumbnailUploadsDefaultsKey)
    }

    private func updateStatus(_ next: ScriptSyncStatus) {
        status = next
        onStatusChange?(next)
    }
}
