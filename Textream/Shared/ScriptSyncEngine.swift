//
//  ScriptSyncEngine.swift
//  Dante for Creators
//
//  Cross-device iCloud (CloudKit private database) script & folder synchronization
//  engine using custom-zone `recordZoneChanges` (strongly consistent, zero QUERYABLE
//  indexes), cached CKRecords for field clearing under `.changedKeys`, byte-aware
//  non-atomic batches with CKAsset overflow, deterministic LWW merging, and a
//  mockable transport for unit tests.
//

import Foundation
#if canImport(CloudKit)
import CloudKit
#endif
#if os(macOS)
import Security
#endif

enum ScriptSyncStatus: Equatable, Sendable {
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

struct ScriptLibrarySyncSnapshot: Equatable, Sendable {
    let scripts: [DanteScript]
    let folders: [DanteFolder]

    nonisolated init(scripts: [DanteScript], folders: [DanteFolder]) {
        self.scripts = scripts
        self.folders = folders
    }
}

@MainActor
protocol ScriptSyncTransport: Sendable {
    func isAvailable() async -> Bool
    func fetchAllScripts() async throws -> [DanteScript]
    func push(scripts: [DanteScript]) async throws
    func fetchAllFolders() async throws -> [DanteFolder]
    func push(folders: [DanteFolder]) async throws
    func fetchSnapshot() async throws -> ScriptLibrarySyncSnapshot
}

extension ScriptSyncTransport {
    func fetchAllFolders() async throws -> [DanteFolder] { [] }
    func push(folders: [DanteFolder]) async throws {}
    func fetchSnapshot() async throws -> ScriptLibrarySyncSnapshot {
        let scripts = try await fetchAllScripts()
        let folders = try await fetchAllFolders()
        return ScriptLibrarySyncSnapshot(scripts: scripts, folders: folders)
    }
}

/// Deterministic in-memory transport used by automated unit tests to simulate
/// two-device bidirectional CloudKit sync without requiring an Apple ID.
@MainActor
final class InMemoryScriptSyncTransport: ScriptSyncTransport {
    private var scriptStorage: [UUID: DanteScript] = [:]
    private var folderStorage: [UUID: DanteFolder] = [:]
    private var available: Bool

    private(set) var scriptPushCallCount: Int = 0
    private(set) var folderPushCallCount: Int = 0
    private(set) var lastPushedScripts: [DanteScript] = []
    private(set) var lastPushedFolders: [DanteFolder] = []

    init(
        initialScripts: [DanteScript] = [],
        initialFolders: [DanteFolder] = [],
        available: Bool = true
    ) {
        self.available = available
        for script in initialScripts {
            scriptStorage[script.id] = script
        }
        for folder in initialFolders {
            folderStorage[folder.id] = folder
        }
    }

    func setAvailable(_ value: Bool) {
        available = value
    }

    func isAvailable() async -> Bool {
        available
    }

    func fetchAllScripts() async throws -> [DanteScript] {
        guard available else {
            throw NSError(domain: "DanteSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        return Array(scriptStorage.values)
    }

    func fetchAllFolders() async throws -> [DanteFolder] {
        guard available else {
            throw NSError(domain: "DanteSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        return Array(folderStorage.values)
    }

    func push(scripts: [DanteScript]) async throws {
        guard available else {
            throw NSError(domain: "DanteSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        scriptPushCallCount += 1
        lastPushedScripts = scripts
        let merged = DanteScript.merge(local: Array(scriptStorage.values), remote: scripts)
        scriptStorage.removeAll(keepingCapacity: true)
        for script in merged {
            scriptStorage[script.id] = script
        }
    }

    func push(folders: [DanteFolder]) async throws {
        guard available else {
            throw NSError(domain: "DanteSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Sync offline"])
        }
        folderPushCallCount += 1
        lastPushedFolders = folders
        let merged = DanteFolder.merge(local: Array(folderStorage.values), remote: folders)
        folderStorage.removeAll(keepingCapacity: true)
        for folder in merged {
            folderStorage[folder.id] = folder
        }
    }
}

// MARK: - CloudKit Private Database Transport

#if canImport(CloudKit)
@MainActor
final class CloudKitScriptSyncTransport: ScriptSyncTransport {
    nonisolated static let containerIdentifier = "iCloud.com.playbookinteractivemediallc.app"
    private static var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "DanteScriptsZone", ownerName: CKCurrentUserDefaultName)
    }
    private static let scriptRecordType = "DanteScriptRecord"
    private static let folderRecordType = "DanteFolderRecord"
    private static let folderRecordPrefix = "folder-"
    private static let pagesAssetThresholdBytes = 256 * 1024
    private static let maxBatchRecordCount = 50
    private static let maxBatchApproxBytes = 500 * 1024

    private var cachedContainer: CKContainer?
    private var zoneEnsured = false
    private var cachedRecords: [CKRecord.ID: CKRecord] = [:]
    nonisolated(unsafe) private var accountChangeObserver: NSObjectProtocol?

    init() {
        accountChangeObserver = NotificationCenter.default.addObserver(
            forName: .CKAccountChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.resetZoneCache()
            }
        }
    }

    deinit {
        if let observer = accountChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func resetZoneCache() {
        zoneEnsured = false
        cachedRecords.removeAll(keepingCapacity: false)
    }

    nonisolated static func hasCloudKitEntitlement() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["DANTE_DISABLE_CLOUDKIT"] == "1" {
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
        return FileManager.default.ubiquityIdentityToken != nil
        #else
        return false
        #endif
    }

    private func containerIfEntitled() -> CKContainer? {
        guard Self.hasCloudKitEntitlement() else { return nil }
        if let cachedContainer { return cachedContainer }
        let container = CKContainer(identifier: Self.containerIdentifier)
        cachedContainer = container
        return container
    }

    func isAvailable() async -> Bool {
        guard let container = containerIfEntitled() else { return false }
        do {
            let status = try await container.accountStatus()
            if status != .available {
                resetZoneCache()
            }
            return status == .available
        } catch {
            return false
        }
    }

    /// Strongly-consistent custom-zone scan via `recordZoneChanges` — fetches BOTH
    /// `DanteScriptRecord` and `DanteFolderRecord` in a single pass with zero `QUERYABLE`
    /// indexes and zero `CKError.unknownItem` failures on fresh accounts.
    func fetchSnapshot() async throws -> ScriptLibrarySyncSnapshot {
        guard let container = containerIfEntitled() else {
            return ScriptLibrarySyncSnapshot(scripts: [], folders: [])
        }
        let db = container.privateCloudDatabase
        try await ensureZoneExists(in: db)

        var scriptsByID: [UUID: DanteScript] = [:]
        var foldersByID: [UUID: DanteFolder] = [:]
        var nextRecordsCache: [CKRecord.ID: CKRecord] = [:]
        var changeToken: CKServerChangeToken? = nil
        var moreComing = true

        while moreComing {
            do {
                let page = try await db.recordZoneChanges(
                    inZoneWith: Self.zoneID,
                    since: changeToken
                )
                for modification in page.modificationResultsByID.values {
                    if case .success(let mod) = modification {
                        let record = mod.record
                        nextRecordsCache[record.recordID] = record
                        switch record.recordType {
                        case Self.scriptRecordType:
                            if let parsed = Self.script(from: record) {
                                scriptsByID[parsed.id] = parsed
                            }
                        case Self.folderRecordType:
                            if let parsed = Self.folder(from: record) {
                                foldersByID[parsed.id] = parsed
                            }
                        default:
                            break
                        }
                    }
                }
                for deletion in page.deletions {
                    nextRecordsCache.removeValue(forKey: deletion.recordID)
                    if let scriptID = UUID(uuidString: deletion.recordID.recordName) {
                        scriptsByID.removeValue(forKey: scriptID)
                    } else if deletion.recordID.recordName.hasPrefix(Self.folderRecordPrefix),
                              let folderID = UUID(uuidString: String(deletion.recordID.recordName.dropFirst(Self.folderRecordPrefix.count))) {
                        foldersByID.removeValue(forKey: folderID)
                    }
                }
                changeToken = page.changeToken
                moreComing = page.moreComing
            } catch let ckError as CKError where ckError.code == .zoneNotFound || ckError.code == .userDeletedZone {
                resetZoneCache()
                try await ensureZoneExists(in: db)
                return ScriptLibrarySyncSnapshot(scripts: [], folders: [])
            } catch let ckError as CKError where ckError.code == .notAuthenticated {
                resetZoneCache()
                throw ckError
            }
        }

        cachedRecords = nextRecordsCache
        return ScriptLibrarySyncSnapshot(
            scripts: Array(scriptsByID.values),
            folders: Array(foldersByID.values)
        )
    }

    func fetchAllScripts() async throws -> [DanteScript] {
        try await fetchSnapshot().scripts
    }

    func fetchAllFolders() async throws -> [DanteFolder] {
        try await fetchSnapshot().folders
    }

    func push(scripts: [DanteScript]) async throws {
        guard let container = containerIfEntitled(), !scripts.isEmpty else { return }
        let db = container.privateCloudDatabase
        try await ensureZoneExists(in: db)

        var tempAssetURLs: [URL] = []
        defer {
            for url in tempAssetURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }

        var items: [(record: CKRecord, approxBytes: Int)] = []
        items.reserveCapacity(scripts.count)
        for script in scripts {
            let (record, approxBytes, tempURL) = buildScriptRecord(from: script)
            if let tempURL { tempAssetURLs.append(tempURL) }
            items.append((record, approxBytes))
        }

        try await saveBatchedRecords(items, in: db)
    }

    func push(folders: [DanteFolder]) async throws {
        guard let container = containerIfEntitled(), !folders.isEmpty else { return }
        let db = container.privateCloudDatabase
        try await ensureZoneExists(in: db)

        let items: [(record: CKRecord, approxBytes: Int)] = folders.map { folder in
            (buildFolderRecord(from: folder), 512)
        }
        try await saveBatchedRecords(items, in: db)
    }

    private func saveBatchedRecords(
        _ items: [(record: CKRecord, approxBytes: Int)],
        in db: CKDatabase
    ) async throws {
        // Group into byte-aware batches (<=50 records / ~500 KB)
        var batches: [[CKRecord]] = []
        var currentBatch: [CKRecord] = []
        var currentBytes = 0

        for item in items {
            if !currentBatch.isEmpty &&
                (currentBatch.count >= Self.maxBatchRecordCount
                 || currentBytes + item.approxBytes > Self.maxBatchApproxBytes) {
                batches.append(currentBatch)
                currentBatch = []
                currentBytes = 0
            }
            currentBatch.append(item.record)
            currentBytes += item.approxBytes
        }
        if !currentBatch.isEmpty {
            batches.append(currentBatch)
        }

        for batch in batches {
            try await saveSingleBatch(batch, in: db)
        }
    }

    private func saveSingleBatch(
        _ records: [CKRecord],
        in db: CKDatabase,
        allowConflictRetry: Bool = true
    ) async throws {
        guard !records.isEmpty else { return }
        let recordsByID = Dictionary(records.map { ($0.recordID, $0) }, uniquingKeysWith: { _, latest in latest })
        do {
            let result = try await db.modifyRecords(
                saving: records,
                deleting: [],
                savePolicy: .changedKeys,
                atomically: false
            )
            var conflictRetries: [CKRecord] = []
            var firstFailure: Error?
            for (recordID, saveResult) in result.saveResults {
                switch saveResult {
                case .success(let savedRecord):
                    cachedRecords[recordID] = savedRecord
                case .failure(let error):
                    if let ckError = error as? CKError,
                       ckError.code == .serverRecordChanged,
                       let serverRecord = ckError.userInfo[CKRecordChangedErrorServerRecordKey] as? CKRecord {
                        cachedRecords[recordID] = serverRecord
                        if allowConflictRetry,
                           let pending = recordsByID[recordID],
                           let rebased = serverRecord.copy() as? CKRecord {
                            for key in pending.changedKeys() {
                                rebased[key] = pending[key]
                            }
                            conflictRetries.append(rebased)
                            continue
                        }
                    }
                    if firstFailure == nil {
                        firstFailure = error
                    }
                }
            }
            if !conflictRetries.isEmpty {
                try await saveSingleBatch(conflictRetries, in: db, allowConflictRetry: false)
            }
            if let firstFailure {
                throw firstFailure
            }
        } catch let ckError as CKError where ckError.code == .limitExceeded && records.count > 1 {
            // Bisect batch on CKError.limitExceeded
            let mid = records.count / 2
            try await saveSingleBatch(Array(records[..<mid]), in: db, allowConflictRetry: allowConflictRetry)
            try await saveSingleBatch(Array(records[mid...]), in: db, allowConflictRetry: allowConflictRetry)
        } catch let ckError as CKError where ckError.code == .zoneNotFound || ckError.code == .userDeletedZone {
            resetZoneCache()
            throw ckError
        }
    }

    private func ensureZoneExists(in db: CKDatabase) async throws {
        if zoneEnsured { return }
        let zone = CKRecordZone(zoneID: Self.zoneID)
        _ = try await db.modifyRecordZones(saving: [zone], deleting: [])
        zoneEnsured = true
    }

    // MARK: - Record Serialization

    private func buildScriptRecord(from script: DanteScript) -> (record: CKRecord, approxBytes: Int, tempAssetURL: URL?) {
        let recordID = CKRecord.ID(recordName: script.id.uuidString, zoneID: Self.zoneID)
        let isCachedServerRecord: Bool
        let record: CKRecord
        if let existing = cachedRecords[recordID]?.copy() as? CKRecord {
            record = existing
            isCachedServerRecord = true
        } else {
            record = CKRecord(recordType: Self.scriptRecordType, recordID: recordID)
            isCachedServerRecord = false
        }

        record["title"] = script.title as CKRecordValue
        var approxBytes = script.title.utf8.count + 512
        var tempAssetURL: URL? = nil

        if let pagesData = try? JSONEncoder().encode(script.pages) {
            if pagesData.count > Self.pagesAssetThresholdBytes {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("dante-pages-\(script.id.uuidString)-\(UUID().uuidString).json")
                if (try? pagesData.write(to: tempURL, options: .atomic)) != nil {
                    record["pagesAsset"] = CKAsset(fileURL: tempURL)
                    record["pagesJSON"] = nil
                    tempAssetURL = tempURL
                    approxBytes += 4096
                } else if let pagesJSON = String(data: pagesData, encoding: .utf8) {
                    record["pagesJSON"] = pagesJSON as CKRecordValue
                    record["pagesAsset"] = nil
                    approxBytes += pagesData.count
                }
            } else if let pagesJSON = String(data: pagesData, encoding: .utf8) {
                record["pagesJSON"] = pagesJSON as CKRecordValue
                record["pagesAsset"] = nil
                approxBytes += pagesData.count
            }
        }

        record["presetID"] = (script.presetID?.rawValue ?? (isCachedServerRecord ? nil : "")) as CKRecordValue?
        record["targetWPM"] = NSNumber(value: script.targetWPM)
        record["isPinned"] = NSNumber(value: script.isPinned ? 1 : 0)
        record["createdAt"] = script.createdAt as CKRecordValue
        record["updatedAt"] = script.updatedAt as CKRecordValue
        record["deletedAt"] = script.deletedAt as CKRecordValue?

        // Clear folderID cleanly on cached server records AND send "" sentinel on fresh records
        if let folderID = script.folderID {
            record["folderID"] = folderID.uuidString as CKRecordValue
        } else {
            record["folderID"] = (isCachedServerRecord ? nil : "") as CKRecordValue?
        }

        if let tagsData = try? JSONEncoder().encode(script.tags),
           let tagsJSON = String(data: tagsData, encoding: .utf8) {
            record["tagsJSON"] = tagsJSON as CKRecordValue
            approxBytes += tagsData.count
        }
        if let titlesData = try? JSONEncoder().encode(script.pageTitles),
           let titlesJSON = String(data: titlesData, encoding: .utf8) {
            record["pageTitlesJSON"] = titlesJSON as CKRecordValue
            approxBytes += titlesData.count
        }

        return (record, approxBytes, tempAssetURL)
    }

    private func buildFolderRecord(from folder: DanteFolder) -> CKRecord {
        let recordID = CKRecord.ID(
            recordName: Self.folderRecordPrefix + folder.id.uuidString,
            zoneID: Self.zoneID
        )
        let record: CKRecord
        if let existing = cachedRecords[recordID]?.copy() as? CKRecord {
            record = existing
        } else {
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

    private static func script(from record: CKRecord) -> DanteScript? {
        guard let id = UUID(uuidString: record.recordID.recordName) else { return nil }
        let title = record["title"] as? String ?? ""

        let pages: [String]
        if let asset = record["pagesAsset"] as? CKAsset,
           let assetURL = asset.fileURL,
           let data = try? Data(contentsOf: assetURL),
           let decoded = try? JSONDecoder().decode([String].self, from: data),
           !decoded.isEmpty {
            pages = decoded
        } else if let pagesJSON = record["pagesJSON"] as? String,
                  let data = pagesJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String].self, from: data),
                  !decoded.isEmpty {
            pages = decoded
        } else {
            pages = [""]
        }

        let rawPreset = record["presetID"] as? String
        let presetID = (rawPreset?.isEmpty == false) ? rawPreset.flatMap(CreatorPresetID.init(rawValue:)) : nil
        let targetWPM = (record["targetWPM"] as? NSNumber)?.intValue ?? ScriptMetrics.defaultWPM
        let isPinned = ((record["isPinned"] as? NSNumber)?.intValue ?? 0) != 0
        let createdAt = record["createdAt"] as? Date ?? Date()
        let updatedAt = record["updatedAt"] as? Date ?? createdAt
        let deletedAt = record["deletedAt"] as? Date

        let rawFolderID = record["folderID"] as? String
        let folderID = (rawFolderID?.isEmpty == false) ? rawFolderID.flatMap(UUID.init(uuidString:)) : nil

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
            pageTitles: pageTitles
        )
    }

    private static func folder(from record: CKRecord) -> DanteFolder? {
        let name = record.recordID.recordName
        guard name.hasPrefix(folderRecordPrefix),
              let id = UUID(uuidString: String(name.dropFirst(folderRecordPrefix.count))) else {
            return nil
        }
        let folderName = record["name"] as? String ?? ""
        let colorRaw = record["colorToken"] as? String ?? FolderColorToken.blue.rawValue
        let colorToken = FolderColorToken(rawValue: colorRaw) ?? .blue
        let iconName = record["iconName"] as? String ?? DanteFolder.defaultIconName
        let sortOrder = (record["sortOrder"] as? NSNumber)?.intValue ?? 0
        let createdAt = record["createdAt"] as? Date ?? Date()
        let updatedAt = record["updatedAt"] as? Date ?? createdAt
        let deletedAt = record["deletedAt"] as? Date
        return DanteFolder(
            id: id,
            name: folderName,
            colorToken: colorToken,
            iconName: iconName,
            sortOrder: sortOrder,
            createdAt: createdAt,
            updatedAt: updatedAt,
            deletedAt: deletedAt
        )
    }
}
#endif

// MARK: - Sync Coordinator

@MainActor
final class ScriptSyncCoordinator {
    private let transport: any ScriptSyncTransport
    private(set) var status: ScriptSyncStatus = .idle(lastSynced: nil)
    var onStatusChange: ((ScriptSyncStatus) -> Void)?

    init(transport: any ScriptSyncTransport) {
        self.transport = transport
    }

    static func makeDefault() -> ScriptSyncCoordinator {
        #if canImport(CloudKit)
        return ScriptSyncCoordinator(transport: CloudKitScriptSyncTransport())
        #else
        return ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport(available: false))
        #endif
    }

    func setEnabled(_ enabled: Bool) {
        if !enabled {
            updateStatus(.disabled)
        } else if case .disabled = status {
            updateStatus(.idle(lastSynced: nil))
        }
    }

    /// Backward-compatible script-only sync overload.
    func synchronize(localScripts: [DanteScript], enabled: Bool) async -> [DanteScript] {
        let snapshot = await synchronize(
            localScripts: localScripts,
            localFolders: [],
            enabled: enabled
        )
        return snapshot.scripts
    }

    /// Pulls remote scripts & folders in one strongly-consistent zone scan, merges with
    /// deterministic LWW, delta-pushes only changed/new records, and returns the merged snapshot.
    func synchronize(
        localScripts: [DanteScript],
        localFolders: [DanteFolder],
        enabled: Bool
    ) async -> ScriptLibrarySyncSnapshot {
        guard enabled else {
            updateStatus(.disabled)
            return ScriptLibrarySyncSnapshot(scripts: localScripts, folders: localFolders)
        }
        guard await transport.isAvailable() else {
            updateStatus(.unavailable("Sign in to iCloud to sync scripts across Mac, iPhone, and iPad."))
            return ScriptLibrarySyncSnapshot(scripts: localScripts, folders: localFolders)
        }
        updateStatus(.syncing)
        do {
            let remoteSnapshot = try await transport.fetchSnapshot()
            let mergedScripts = DanteScript.merge(local: localScripts, remote: remoteSnapshot.scripts)
            let mergedFolders = DanteFolder.merge(local: localFolders, remote: remoteSnapshot.folders)

            let remoteScriptsByID = Dictionary(
                remoteSnapshot.scripts.map { ($0.id, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            let scriptsToPush = mergedScripts.filter { merged in
                guard let remote = remoteScriptsByID[merged.id] else { return true }
                return !remote.isSyncEquivalent(to: merged)
            }

            let remoteFoldersByID = Dictionary(
                remoteSnapshot.folders.map { ($0.id, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            let foldersToPush = mergedFolders.filter { merged in
                guard let remote = remoteFoldersByID[merged.id] else { return true }
                return !remote.isSyncEquivalent(to: merged)
            }

            if !scriptsToPush.isEmpty {
                try await transport.push(scripts: scriptsToPush)
            }
            if !foldersToPush.isEmpty {
                do {
                    try await transport.push(folders: foldersToPush)
                } catch {
                    #if canImport(CloudKit)
                    if let ckError = error as? CKError, ckError.code == .unknownItem {
                        // Folder record schema not yet deployed in this CloudKit environment; scripts synced cleanly.
                    } else {
                        throw error
                    }
                    #else
                    throw error
                    #endif
                }
            }

            updateStatus(.idle(lastSynced: Date()))
            return ScriptLibrarySyncSnapshot(scripts: mergedScripts, folders: mergedFolders)
        } catch {
            updateStatus(.offline)
            return ScriptLibrarySyncSnapshot(scripts: localScripts, folders: localFolders)
        }
    }

    private func updateStatus(_ next: ScriptSyncStatus) {
        status = next
        onStatusChange?(next)
    }
}
