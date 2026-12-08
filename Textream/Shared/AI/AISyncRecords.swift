//
//  AISyncRecords.swift
//  Dante for Creators
//
//  Phase 6 CloudKit private-database record schemas and deterministic last-write-wins
//  merge engines for `BrandKitProfile` (`DanteBrandKitRecord`) and metadata-only
//  `PublishingApprovalSyncPayload` (`DantePublishingApprovalRecord`).
//
//  INV-17 Security Invariant: API keys, proxy bearer tokens, and Keychain credentials
//  are NEVER serialized or synced via CloudKit.
//  Strictly `nonisolated` + `Sendable`, Swift 5.9 / Swift 5 / Swift 6 compatible.
//

import Foundation
#if canImport(CloudKit)
@preconcurrency import CloudKit
#endif

nonisolated enum AISyncSchema {
    static let scriptsZoneName = "DanteScriptsZone"
    static let thumbnailsZoneName = "DanteThumbnailsZone"
    static let brandKitRecordType = "DanteBrandKitRecord"
    static let approvalRecordType = "DantePublishingApprovalRecord"
    static let maxPayloadBytes = 256 * 1024 // 256 KiB cap per CloudKit JSON field

    static let payloadFieldKey = "payloadJSON"
    static let updatedAtFieldKey = "updatedAt"
    static let schemaVersionFieldKey = "schemaVersion"
    static let currentRecordSchemaVersion = 1
}

/// Metadata-only publishing approval sync envelope (never contains secrets, raw media, or API credentials).
nonisolated struct PublishingApprovalSyncPayload: Identifiable, Codable, Equatable, Hashable, Sendable {
    var scriptID: UUID
    var approvalState: PublishingApprovalState
    var brandKitID: UUID?
    var selectedThumbnailCandidateID: UUID?
    var updatedAt: Date

    nonisolated var id: UUID { scriptID }

    private nonisolated enum CodingKeys: String, CodingKey {
        case scriptID, approvalState, brandKitID, selectedThumbnailCandidateID, updatedAt
    }

    nonisolated init(
        scriptID: UUID,
        approvalState: PublishingApprovalState,
        brandKitID: UUID? = nil,
        selectedThumbnailCandidateID: UUID? = nil,
        updatedAt: Date = Date()
    ) {
        self.scriptID = scriptID
        self.approvalState = approvalState
        self.brandKitID = brandKitID
        self.selectedThumbnailCandidateID = selectedThumbnailCandidateID
        self.updatedAt = updatedAt
    }

    nonisolated init(from bundle: ScriptPublishingBundle) {
        self.scriptID = bundle.scriptID
        self.approvalState = bundle.approvalState
        self.brandKitID = bundle.brandKitID
        self.selectedThumbnailCandidateID = bundle.selectedThumbnailCandidateID
        self.updatedAt = bundle.updatedAt
    }

    /// Applies a merged sync payload onto a local `ScriptPublishingBundle` without erasing local artifacts.
    nonisolated func apply(to bundle: inout ScriptPublishingBundle) {
        guard bundle.scriptID == scriptID else { return }
        if updatedAt >= bundle.updatedAt {
            bundle.approvalState = approvalState
            if let brandKitID {
                bundle.brandKitID = brandKitID
            }
            if let selectedThumbnailCandidateID,
               bundle.thumbnailCandidates.contains(where: { $0.id == selectedThumbnailCandidateID }) {
                bundle.selectedThumbnailCandidateID = selectedThumbnailCandidateID
            }
            bundle.updatedAt = updatedAt
        }
    }

    /// Deterministic last-write-wins merge across local and remote approval payloads.
    nonisolated static func merge(
        local: [PublishingApprovalSyncPayload],
        remote: [PublishingApprovalSyncPayload]
    ) -> [PublishingApprovalSyncPayload] {
        var byID: [UUID: PublishingApprovalSyncPayload] = [:]
        for item in local {
            byID[item.scriptID] = item
        }
        for incoming in remote {
            if let existing = byID[incoming.scriptID] {
                if incoming.updatedAt > existing.updatedAt {
                    byID[incoming.scriptID] = incoming
                } else if incoming.updatedAt == existing.updatedAt {
                    // Deterministic tie-breaker: prefer locked or higher approved count.
                    let incomingLocked = incoming.approvalState.lockedSnapshotHash != nil
                    let existingLocked = existing.approvalState.lockedSnapshotHash != nil
                    if (incomingLocked && !existingLocked)
                        || (incomingLocked == existingLocked && incoming.approvalState.approvedCount > existing.approvalState.approvedCount) {
                        byID[incoming.scriptID] = incoming
                    }
                }
            } else {
                byID[incoming.scriptID] = incoming
            }
        }
        return byID.values.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.scriptID.uuidString < $1.scriptID.uuidString
        }
    }
}

extension BrandKitProfile {
    /// Deterministic last-write-wins merge across local and remote Channel Brand Kits (capped at 16).
    nonisolated static func merge(
        local: [BrandKitProfile],
        remote: [BrandKitProfile]
    ) -> [BrandKitProfile] {
        var byID: [UUID: BrandKitProfile] = [:]
        for kit in local {
            byID[kit.id] = kit
        }
        for incoming in remote {
            if let existing = byID[incoming.id] {
                if incoming.updatedAt > existing.updatedAt {
                    byID[incoming.id] = incoming
                } else if incoming.updatedAt == existing.updatedAt && incoming.name > existing.name {
                    byID[incoming.id] = incoming
                }
            } else {
                byID[incoming.id] = incoming
            }
        }
        let sorted = byID.values.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        return Array(sorted.prefix(16))
    }
}

#if canImport(CloudKit)
nonisolated enum AISyncCloudKitCodec {
    nonisolated static func brandKitRecordID(for id: UUID, in zoneID: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: "brandkit-\(id.uuidString.lowercased())", zoneID: zoneID)
    }

    nonisolated static func approvalRecordID(for scriptID: UUID, in zoneID: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: "approval-\(scriptID.uuidString.lowercased())", zoneID: zoneID)
    }

    nonisolated static func ckRecord(
        for brandKit: BrandKitProfile,
        in zoneID: CKRecordZone.ID
    ) throws -> CKRecord {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(brandKit)
        guard data.count <= AISyncSchema.maxPayloadBytes,
              let json = String(data: data, encoding: .utf8) else {
            throw GeminiAPIError.invalidConfiguration("Brand kit CloudKit record exceeds 256 KB limit.")
        }
        let record = CKRecord(
            recordType: AISyncSchema.brandKitRecordType,
            recordID: brandKitRecordID(for: brandKit.id, in: zoneID)
        )
        record[AISyncSchema.schemaVersionFieldKey] = AISyncSchema.currentRecordSchemaVersion as CKRecordValue
        record[AISyncSchema.updatedAtFieldKey] = brandKit.updatedAt as CKRecordValue
        record[AISyncSchema.payloadFieldKey] = json as CKRecordValue
        return record
    }

    nonisolated static func brandKit(from record: CKRecord) -> BrandKitProfile? {
        guard record.recordType == AISyncSchema.brandKitRecordType,
              let json = record[AISyncSchema.payloadFieldKey] as? String,
              let data = json.data(using: .utf8),
              data.count <= AISyncSchema.maxPayloadBytes else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(BrandKitProfile.self, from: data) else {
            return nil
        }
        // Re-run canonical sanitizer on remote CloudKit payloads (defense in depth).
        return BrandKitProfile(
            id: decoded.id,
            name: decoded.name,
            primaryHex: decoded.primaryHex,
            secondaryHex: decoded.secondaryHex,
            accentHex: decoded.accentHex,
            backgroundHex: decoded.backgroundHex,
            headlineFontName: decoded.headlineFontName,
            bodyFontName: decoded.bodyFontName,
            toneOfVoice: decoded.toneOfVoice,
            forbiddenTerms: decoded.forbiddenTerms,
            requiredDisclaimers: decoded.requiredDisclaimers,
            logoAssetID: decoded.logoAssetID,
            updatedAt: decoded.updatedAt
        )
    }

    nonisolated static func ckRecord(
        for approval: PublishingApprovalSyncPayload,
        in zoneID: CKRecordZone.ID
    ) throws -> CKRecord {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(approval)
        guard data.count <= AISyncSchema.maxPayloadBytes,
              let json = String(data: data, encoding: .utf8) else {
            throw GeminiAPIError.invalidConfiguration("Publishing approval CloudKit record exceeds 256 KB limit.")
        }
        let record = CKRecord(
            recordType: AISyncSchema.approvalRecordType,
            recordID: approvalRecordID(for: approval.scriptID, in: zoneID)
        )
        record[AISyncSchema.schemaVersionFieldKey] = AISyncSchema.currentRecordSchemaVersion as CKRecordValue
        record[AISyncSchema.updatedAtFieldKey] = approval.updatedAt as CKRecordValue
        record[AISyncSchema.payloadFieldKey] = json as CKRecordValue
        return record
    }

    nonisolated static func approvalPayload(from record: CKRecord) -> PublishingApprovalSyncPayload? {
        guard record.recordType == AISyncSchema.approvalRecordType,
              let json = record[AISyncSchema.payloadFieldKey] as? String,
              let data = json.data(using: .utf8),
              data.count <= AISyncSchema.maxPayloadBytes else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var decoded = try? decoder.decode(PublishingApprovalSyncPayload.self, from: data) else {
            return nil
        }
        // Defense-in-depth sanitization of remote CloudKit approval fields.
        decoded.approvalState.reviewerNotes = String(decoded.approvalState.reviewerNotes.prefix(4_000))
        if let rawHash = decoded.approvalState.lockedSnapshotHash {
            let trimmed = rawHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isHex = !trimmed.isEmpty && (trimmed.count == 64 || trimmed.count == 16) && trimmed.unicodeScalars.allSatisfy {
                ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
            }
            if isHex {
                decoded.approvalState.lockedSnapshotHash = trimmed
            } else {
                decoded.approvalState.lockedSnapshotHash = nil
                decoded.approvalState.lockedAt = nil
            }
        }
        return decoded
    }
}

/// Entitlement-safe private-database CloudKit sync service for Channel Brand Kits (`DanteBrandKitRecord`)
/// and metadata-only Publishing Approvals (`DantePublishingApprovalRecord`).
/// Respects `INV-17`: never reads, writes, or transmits API keys or Keychain secrets.
actor AISyncCloudKitService {
    private let zoneID = CKRecordZone.ID(
        zoneName: AISyncSchema.scriptsZoneName,
        ownerName: CKCurrentUserDefaultName
    )
    private var didEnsureZone = false

    private func privateDatabaseIfEntitled() async -> CKDatabase? {
        guard CloudKitScriptSyncTransport.hasCloudKitEntitlement() else { return nil }
        let container = CKContainer(identifier: CloudKitScriptSyncTransport.containerIdentifier)
        guard (try? await container.accountStatus()) == .available else { return nil }
        let db = container.privateCloudDatabase
        await ensureZoneExistsIfNeeded(in: db)
        return db
    }

    private func ensureZoneExistsIfNeeded(in db: CKDatabase) async {
        guard !didEnsureZone else { return }
        let zone = CKRecordZone(zoneID: zoneID)
        if (try? await db.modifyRecordZones(saving: [zone], deleting: [])) != nil {
            didEnsureZone = true
        }
    }

    /// Pushes local Brand Kits to the private `DanteScriptsZone` when iCloud is entitled and signed in.
    @discardableResult
    func pushBrandKits(_ kits: [BrandKitProfile]) async -> Int {
        guard !kits.isEmpty, let db = await privateDatabaseIfEntitled() else { return 0 }
        let records = kits.compactMap { try? AISyncCloudKitCodec.ckRecord(for: $0, in: zoneID) }
        guard !records.isEmpty else { return 0 }
        do {
            let result = try await db.modifyRecords(saving: records, deleting: [], savePolicy: .changedKeys)
            return result.saveResults.values.reduce(0) { acc, res in
                if case .success = res { return acc + 1 }
                return acc
            }
        } catch {
            return 0
        }
    }

    /// Fetches remote Brand Kits and merges them deterministically with `localKits`.
    func pullAndMergeBrandKits(localKits: [BrandKitProfile]) async -> [BrandKitProfile] {
        guard let db = await privateDatabaseIfEntitled() else { return localKits }
        let query = CKQuery(recordType: AISyncSchema.brandKitRecordType, predicate: NSPredicate(value: true))
        do {
            let (matchResults, _) = try await db.records(matching: query, inZoneWith: zoneID, resultsLimit: 32)
            let remote: [BrandKitProfile] = matchResults.compactMap { _, result in
                guard case .success(let record) = result else { return nil }
                return AISyncCloudKitCodec.brandKit(from: record)
            }
            return BrandKitProfile.merge(local: localKits, remote: remote)
        } catch {
            return localKits
        }
    }

    /// Pushes a metadata-only publishing approval payload (zero secrets/API keys) to `DanteScriptsZone`.
    @discardableResult
    func pushApproval(_ payload: PublishingApprovalSyncPayload) async -> Bool {
        guard let db = await privateDatabaseIfEntitled(),
              let record = try? AISyncCloudKitCodec.ckRecord(for: payload, in: zoneID) else {
            return false
        }
        do {
            _ = try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .changedKeys)
            return true
        } catch {
            return false
        }
    }

    /// Fetches a single script's remote publishing approval metadata and merges deterministically with local state.
    func pullAndMergeApproval(local: PublishingApprovalSyncPayload) async -> PublishingApprovalSyncPayload {
        guard let db = await privateDatabaseIfEntitled() else { return local }
        let recordID = AISyncCloudKitCodec.approvalRecordID(for: local.scriptID, in: zoneID)
        do {
            let record = try await db.record(for: recordID)
            guard let remote = AISyncCloudKitCodec.approvalPayload(from: record) else { return local }
            return PublishingApprovalSyncPayload.merge(local: [local], remote: [remote]).first ?? local
        } catch {
            return local
        }
    }
}
#endif
