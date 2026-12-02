//
//  PaceCalibrationSync.swift
//  Dante for Creators
//
//  Cross-device CloudKit private-zone synchronization for the creator's personal
//  calibrated baseline WPM (`#38` follow-up). Reuses the existing CloudKit container
//  entitlement (`CloudKitScriptSyncTransport.containerIdentifier`) with zero new
//  entitlements, keeping Direct DMG builds isolated from CloudKit.
//

import CoreFoundation
import Foundation
#if canImport(CloudKit)
import CloudKit
#endif

/// Syncable personal speaking pace baseline using deterministic Last-Write-Wins (LWW)
/// merge semantics across macOS, iOS, and iPadOS.
///
/// Storing `baselineWPM: nil` alongside a monotonic `updatedAt` allows explicit
/// "Reset to 150 WPM Default" actions to propagate across devices without resurrecting
/// a stale calibrated baseline.
nonisolated struct SyncedPaceCalibration: Codable, Equatable, Sendable {
    static let syncDateToleranceSeconds: TimeInterval = 0.002

    let baselineWPM: Int?
    let updatedAt: Date

    nonisolated init(baselineWPM: Int?, updatedAt: Date = Date()) {
        self.baselineWPM = baselineWPM.map(ScriptMetrics.clampedWPM)
        self.updatedAt = updatedAt
    }

    nonisolated static func nextMonotonicTimestamp(after previous: Date?, now: Date = Date()) -> Date {
        guard let previous else { return now }
        let minimumNext = previous.addingTimeInterval(0.005)
        return now > minimumNext ? now : minimumNext
    }

    /// Deterministic, commutative LWW merge between local and remote calibration state.
    nonisolated static func merge(
        local: SyncedPaceCalibration?,
        remote: SyncedPaceCalibration?
    ) -> SyncedPaceCalibration? {
        switch (local, remote) {
        case (nil, nil):
            return nil
        case (let l?, nil):
            return l
        case (nil, let r?):
            return r
        case (let l?, let r?):
            let delta = r.updatedAt.timeIntervalSince(l.updatedAt)
            if delta > syncDateToleranceSeconds {
                return r
            }
            if delta < -syncDateToleranceSeconds {
                return l
            }
            // Equal timestamp within tolerance: deterministic commutative tie-breaker.
            // Prefer calibrated value over nil, then higher WPM so both devices converge identically.
            switch (l.baselineWPM, r.baselineWPM) {
            case (nil, nil):
                return l.updatedAt >= r.updatedAt ? l : r
            case (_?, nil):
                return l
            case (nil, _?):
                return r
            case (let lw?, let rw?):
                if rw > lw { return r }
                if lw > rw { return l }
                return l.updatedAt >= r.updatedAt ? l : r
            }
        }
    }
}

extension PaceCalibrationPolicy {
    /// Stable fallback timestamp used when upgrading a device that persisted a calibrated
    /// baseline before `updatedAt` tracking was added, so any fresh calibration wins via LWW.
    static let legacyBaselineTimestamp = Date(timeIntervalSince1970: 1)

    /// Loads the creator's persisted calibration preference (`baselineWPM` + `updatedAt`)
    /// from `UserDefaults`, rejecting corrupt/non-finite timestamps cleanly.
    static func loadPreference(
        from defaults: UserDefaults,
        valueKey: String,
        updatedAtKey: String
    ) -> SyncedPaceCalibration? {
        let baseline = decodeStoredBaselineWPM(from: defaults, key: valueKey)
        let storedEpoch = decodeStoredTimestamp(from: defaults, key: updatedAtKey)

        if let storedEpoch {
            return SyncedPaceCalibration(baselineWPM: baseline, updatedAt: storedEpoch)
        }
        if let baseline {
            return SyncedPaceCalibration(baselineWPM: baseline, updatedAt: legacyBaselineTimestamp)
        }
        return nil
    }

    /// Persists both the calibrated baseline WPM (or clears on `nil`) and its monotonic
    /// LWW timestamp so saves and explicit resets propagate cleanly across devices.
    static func storePreference(
        _ preference: SyncedPaceCalibration?,
        in defaults: UserDefaults,
        valueKey: String,
        updatedAtKey: String
    ) {
        guard let preference else {
            defaults.removeObject(forKey: valueKey)
            defaults.removeObject(forKey: updatedAtKey)
            return
        }
        storeBaselineWPM(preference.baselineWPM, in: defaults, key: valueKey)
        let epoch = preference.updatedAt.timeIntervalSince1970
        if epoch.isFinite && epoch > 0 {
            defaults.set(epoch, forKey: updatedAtKey)
        } else {
            defaults.removeObject(forKey: updatedAtKey)
        }
    }

    private static func decodeStoredTimestamp(from defaults: UserDefaults, key: String) -> Date? {
        guard let rawObject = defaults.object(forKey: key) as? NSNumber else { return nil }
        if CFGetTypeID(rawObject) == CFBooleanGetTypeID() {
            return nil
        }
        let epoch = rawObject.doubleValue
        guard epoch.isFinite, epoch > 0 else { return nil }
        return Date(timeIntervalSince1970: epoch)
    }
}

protocol PaceCalibrationSyncTransport: Sendable {
    func isAvailable() async -> Bool
    func fetch() async throws -> SyncedPaceCalibration?
    func push(_ preference: SyncedPaceCalibration) async throws
}

/// Deterministic in-memory transport for macOS and iOS unit tests.
actor InMemoryPaceCalibrationSyncTransport: PaceCalibrationSyncTransport {
    private var stored: SyncedPaceCalibration?
    private var available: Bool
    private(set) var pushCount: Int = 0

    init(initial: SyncedPaceCalibration? = nil, available: Bool = true) {
        self.stored = initial
        self.available = available
    }

    func setAvailable(_ value: Bool) {
        available = value
    }

    func seed(_ preference: SyncedPaceCalibration?) {
        stored = preference
    }

    func currentStored() -> SyncedPaceCalibration? {
        stored
    }

    func isAvailable() async -> Bool {
        available
    }

    func fetch() async throws -> SyncedPaceCalibration? {
        stored
    }

    func push(_ preference: SyncedPaceCalibration) async throws {
        stored = SyncedPaceCalibration.merge(local: stored, remote: preference)
        pushCount += 1
    }
}

#if canImport(CloudKit)
@MainActor
final class CloudKitPaceCalibrationSyncTransport: PaceCalibrationSyncTransport {
    nonisolated static let recordType = "DantePaceCalibrationRecord"
    nonisolated static let recordName = "personal-baseline"

    private static var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "DantePaceCalibrationZone", ownerName: CKCurrentUserDefaultName)
    }

    private var cachedContainer: CKContainer?

    func isAvailable() async -> Bool {
        guard CloudKitScriptSyncTransport.hasCloudKitEntitlement() else { return false }
        let container = resolvedContainer()
        do {
            let status = try await container.accountStatus()
            return status == .available
        } catch {
            return false
        }
    }

    func fetch() async throws -> SyncedPaceCalibration? {
        guard CloudKitScriptSyncTransport.hasCloudKitEntitlement() else { return nil }
        let db = resolvedContainer().privateCloudDatabase
        try await ensureZoneExists(in: db)

        let recordID = CKRecord.ID(recordName: Self.recordName, zoneID: Self.zoneID)
        do {
            let record = try await db.record(for: recordID)
            guard let payload = record["payloadJSON"] as? Data else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode(SyncedPaceCalibration.self, from: payload)
            return SyncedPaceCalibration(
                baselineWPM: decoded.baselineWPM,
                updatedAt: decoded.updatedAt
            )
        } catch let ckError as CKError where ckError.code == .unknownItem || ckError.code == .zoneNotFound {
            return nil
        }
    }

    func push(_ preference: SyncedPaceCalibration) async throws {
        guard CloudKitScriptSyncTransport.hasCloudKitEntitlement() else { return }
        let db = resolvedContainer().privateCloudDatabase
        try await ensureZoneExists(in: db)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let recordID = CKRecord.ID(recordName: Self.recordName, zoneID: Self.zoneID)
        let record = CKRecord(recordType: Self.recordType, recordID: recordID)
        record["payloadJSON"] = try encoder.encode(preference) as CKRecordValue
        record["updatedAt"] = preference.updatedAt as CKRecordValue
        _ = try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
    }

    private func ensureZoneExists(in db: CKDatabase) async throws {
        let zone = CKRecordZone(zoneID: Self.zoneID)
        _ = try await db.modifyRecordZones(saving: [zone], deleting: [])
    }

    private func resolvedContainer() -> CKContainer {
        if let cachedContainer { return cachedContainer }
        let container = CKContainer(identifier: CloudKitScriptSyncTransport.containerIdentifier)
        cachedContainer = container
        return container
    }
}
#endif

@MainActor
final class PaceCalibrationSyncCoordinator {
    private let transport: any PaceCalibrationSyncTransport

    init(transport: any PaceCalibrationSyncTransport) {
        self.transport = transport
    }

    static func makeDefault() -> PaceCalibrationSyncCoordinator {
        #if canImport(CloudKit)
        if CloudKitScriptSyncTransport.hasCloudKitEntitlement() {
            return PaceCalibrationSyncCoordinator(transport: CloudKitPaceCalibrationSyncTransport())
        }
        #endif
        return PaceCalibrationSyncCoordinator(transport: InMemoryPaceCalibrationSyncTransport(available: false))
    }

    /// Pulls remote personal pace calibration, merges via deterministic LWW, and pushes back
    /// when local holds a newer save or reset. Never overwrites local state when offline/disabled.
    func synchronize(
        local: SyncedPaceCalibration?,
        enabled: Bool
    ) async -> SyncedPaceCalibration? {
        guard enabled, await transport.isAvailable() else {
            return local
        }
        do {
            let remote = try await transport.fetch()
            guard let merged = SyncedPaceCalibration.merge(local: local, remote: remote) else {
                return nil
            }
            if merged != remote {
                try await transport.push(merged)
            }
            return merged
        } catch {
            return local
        }
    }
}
