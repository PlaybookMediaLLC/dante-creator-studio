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
    /// Upper sanity ceiling (2100-01-01T00:00:00Z) preventing corrupt far-future or
    /// `Double.greatestFiniteMagnitude` epochs from breaking monotonic ULP arithmetic or ISO-8601.
    static let maxValidTimestampEpoch: TimeInterval = 4_102_444_800
    /// Defensive payload size cap for CloudKit JSON decoding (~60 bytes expected).
    static let maxRemotePayloadBytes: Int = 4_096

    let baselineWPM: Int?
    let updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case baselineWPM
        case updatedAt
    }

    nonisolated init(baselineWPM: Int?, updatedAt: Date = Date()) {
        self.baselineWPM = baselineWPM.map(ScriptMetrics.clampedWPM)
        self.updatedAt = updatedAt
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawBaseline = try container.decodeIfPresent(Int.self, forKey: .baselineWPM)
        let decodedDate = try container.decode(Date.self, forKey: .updatedAt)
        let epoch = decodedDate.timeIntervalSince1970
        guard epoch.isFinite, epoch > 0, epoch <= Self.maxValidTimestampEpoch else {
            throw DecodingError.dataCorruptedError(
                forKey: .updatedAt,
                in: container,
                debugDescription: "Pace calibration timestamp out of valid bounds: \(epoch)"
            )
        }
        self.baselineWPM = rawBaseline.map(ScriptMetrics.clampedWPM)
        self.updatedAt = decodedDate
    }

    nonisolated static func isValidTimestamp(_ date: Date) -> Bool {
        let epoch = date.timeIntervalSince1970
        return epoch.isFinite && epoch > 0 && epoch <= maxValidTimestampEpoch
    }

    nonisolated func isSyncEquivalent(to other: SyncedPaceCalibration) -> Bool {
        baselineWPM == other.baselineWPM
            && abs(updatedAt.timeIntervalSince(other.updatedAt)) <= Self.syncDateToleranceSeconds
    }

    nonisolated static func isSyncEquivalent(
        _ lhs: SyncedPaceCalibration?,
        _ rhs: SyncedPaceCalibration?
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (let l?, let r?):
            return l.isSyncEquivalent(to: r)
        default:
            return false
        }
    }

    nonisolated static func encodePayload(_ preference: SyncedPaceCalibration) throws -> Data {
        try ScriptLibraryJSONCodec.makeEncoder().encode(preference)
    }

    /// Decodes a CloudKit JSON payload with fractional-second ISO-8601 preservation,
    /// enforcing byte limits, timestamp bounds, and WPM clamping. Returns `nil` on
    /// corrupt or oversized payloads so valid local state can self-heal remote storage.
    nonisolated static func decodePayload(_ data: Data) -> SyncedPaceCalibration? {
        guard !data.isEmpty, data.count <= maxRemotePayloadBytes else { return nil }
        return try? ScriptLibraryJSONCodec.makeDecoder().decode(SyncedPaceCalibration.self, from: data)
    }

    nonisolated static func nextMonotonicTimestamp(after previous: Date?, now: Date = Date()) -> Date {
        guard let previous, isValidTimestamp(previous) else { return now }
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
    nonisolated static let legacyBaselineTimestamp = Date(timeIntervalSince1970: 1)

    /// Loads the creator's persisted calibration preference (`baselineWPM` + `updatedAt`)
    /// from `UserDefaults`, rejecting corrupt/non-finite/out-of-range timestamps cleanly.
    nonisolated static func loadPreference(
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
    nonisolated static func storePreference(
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
        if SyncedPaceCalibration.isValidTimestamp(preference.updatedAt) {
            defaults.set(preference.updatedAt.timeIntervalSince1970, forKey: updatedAtKey)
        } else {
            defaults.removeObject(forKey: updatedAtKey)
        }
    }

    nonisolated private static func decodeStoredTimestamp(from defaults: UserDefaults, key: String) -> Date? {
        guard let rawObject = defaults.object(forKey: key) as? NSNumber else { return nil }
        if CFGetTypeID(rawObject) == CFBooleanGetTypeID() {
            return nil
        }
        let epoch = rawObject.doubleValue
        guard epoch.isFinite, epoch > 0, epoch <= SyncedPaceCalibration.maxValidTimestampEpoch else {
            return nil
        }
        return Date(timeIntervalSince1970: epoch)
    }
}

@MainActor
protocol PaceCalibrationSyncTransport: Sendable {
    func isAvailable() async -> Bool
    func fetch() async throws -> SyncedPaceCalibration?
    func push(_ preference: SyncedPaceCalibration) async throws
    func handleAccountChanged() async
}

/// Deterministic in-memory transport for macOS and iOS unit tests.
@MainActor
final class InMemoryPaceCalibrationSyncTransport: PaceCalibrationSyncTransport {
    private var storedPayload: Data?
    private var available: Bool
    var shouldThrowOnFetch: Bool = false
    var shouldThrowOnPush: Bool = false
    private(set) var pushCount: Int = 0
    private(set) var accountChangeResetCount: Int = 0

    struct SimulatedTransportError: Error {}

    init(initial: SyncedPaceCalibration? = nil, available: Bool = true) {
        self.available = available
        self.storedPayload = initial.flatMap { try? SyncedPaceCalibration.encodePayload($0) }
    }

    func setAvailable(_ value: Bool) {
        available = value
    }

    func seed(_ preference: SyncedPaceCalibration?) {
        storedPayload = preference.flatMap { try? SyncedPaceCalibration.encodePayload($0) }
    }

    func seedRawPayload(_ data: Data?) {
        storedPayload = data
    }

    func currentStored() -> SyncedPaceCalibration? {
        storedPayload.flatMap(SyncedPaceCalibration.decodePayload)
    }

    func isAvailable() async -> Bool {
        available
    }

    func fetch() async throws -> SyncedPaceCalibration? {
        if shouldThrowOnFetch {
            throw SimulatedTransportError()
        }
        return currentStored()
    }

    func push(_ preference: SyncedPaceCalibration) async throws {
        if shouldThrowOnPush {
            throw SimulatedTransportError()
        }
        let merged = SyncedPaceCalibration.merge(local: currentStored(), remote: preference) ?? preference
        storedPayload = try SyncedPaceCalibration.encodePayload(merged)
        pushCount += 1
    }

    func handleAccountChanged() async {
        accountChangeResetCount += 1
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
    private var hasVerifiedZoneThisLaunch = false
    private var lastServerRecord: CKRecord?

    func handleAccountChanged() async {
        cachedContainer = nil
        hasVerifiedZoneThisLaunch = false
        lastServerRecord = nil
    }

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
        let recordID = CKRecord.ID(recordName: Self.recordName, zoneID: Self.zoneID)
        do {
            let record = try await db.record(for: recordID)
            hasVerifiedZoneThisLaunch = true
            lastServerRecord = record
            guard let payload = record["payloadJSON"] as? Data else { return nil }
            return SyncedPaceCalibration.decodePayload(payload)
        } catch let ckError as CKError where ckError.code == .unknownItem {
            lastServerRecord = nil
            return nil
        } catch let ckError as CKError where ckError.code == .zoneNotFound || ckError.code == .userDeletedZone {
            hasVerifiedZoneThisLaunch = false
            lastServerRecord = nil
            return nil
        }
    }

    func push(_ preference: SyncedPaceCalibration) async throws {
        guard CloudKitScriptSyncTransport.hasCloudKitEntitlement() else { return }
        let db = resolvedContainer().privateCloudDatabase
        try await ensureZoneExistsIfNeeded(in: db)

        do {
            try await saveRecord(preference, baseRecord: lastServerRecord, in: db)
        } catch let ckError as CKError where ckError.code == .zoneNotFound || ckError.code == .userDeletedZone {
            hasVerifiedZoneThisLaunch = false
            lastServerRecord = nil
            try await ensureZoneExistsIfNeeded(in: db)
            try await saveRecord(preference, baseRecord: nil, in: db)
        } catch let ckError as CKError where ckError.code == .serverRecordChanged {
            guard let serverRecord = ckError.serverRecord else { throw ckError }
            let remotePayload = (serverRecord["payloadJSON"] as? Data)
                .flatMap(SyncedPaceCalibration.decodePayload)
            let resolved = SyncedPaceCalibration.merge(local: preference, remote: remotePayload) ?? preference
            lastServerRecord = serverRecord
            if !SyncedPaceCalibration.isSyncEquivalent(resolved, remotePayload) {
                try await saveRecord(resolved, baseRecord: serverRecord, in: db)
            }
        }
    }

    private func saveRecord(
        _ preference: SyncedPaceCalibration,
        baseRecord: CKRecord?,
        in db: CKDatabase
    ) async throws {
        let recordID = CKRecord.ID(recordName: Self.recordName, zoneID: Self.zoneID)
        let record = baseRecord ?? CKRecord(recordType: Self.recordType, recordID: recordID)
        record["payloadJSON"] = try SyncedPaceCalibration.encodePayload(preference) as CKRecordValue
        record["updatedAt"] = preference.updatedAt as CKRecordValue
        let result = try await db.modifyRecords(
            saving: [record],
            deleting: [],
            savePolicy: .ifServerRecordUnchanged
        )
        if let outcome = result.saveResults[recordID] {
            lastServerRecord = try outcome.get()
        }
    }

    private func ensureZoneExistsIfNeeded(in db: CKDatabase) async throws {
        guard !hasVerifiedZoneThisLaunch else { return }
        let zone = CKRecordZone(zoneID: Self.zoneID)
        let result = try await db.modifyRecordZones(saving: [zone], deleting: [])
        if let outcome = result.saveResults[Self.zoneID] {
            _ = try outcome.get()
        }
        hasVerifiedZoneThisLaunch = true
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

    func handleAccountChanged() async {
        await transport.handleAccountChanged()
    }

    /// Pull-only remote merge used by silent CloudKit push notification handlers so
    /// receiving a notification never echoes redundant writes back to CloudKit.
    func pullRemote(
        local: SyncedPaceCalibration?,
        enabled: Bool
    ) async -> SyncedPaceCalibration? {
        guard enabled, await transport.isAvailable() else {
            return local
        }
        do {
            let remote = try await transport.fetch()
            return SyncedPaceCalibration.merge(local: local, remote: remote)
        } catch {
            return local
        }
    }

    /// Pulls remote personal pace calibration, merges via deterministic LWW, and pushes back
    /// only when the merged result materially differs from remote beyond sync tolerance.
    /// Never overwrites local state when offline/disabled or when CloudKit fails.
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
            if !SyncedPaceCalibration.isSyncEquivalent(merged, remote) {
                try await transport.push(merged)
            }
            return merged
        } catch {
            return local
        }
    }
}
