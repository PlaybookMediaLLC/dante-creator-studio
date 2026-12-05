//
//  ScriptTrashOperations.swift
//  Dante for Creators
//
//  Shared pure domain model for Recently Deleted, restore, scrubbed permanent purge,
//  and 30-day tombstone expiration (`#146` D1).
//  Strictly Foundation-only, Swift 5.9 / macOS 14+ & Swift 6 `nonisolated` compatible.
//

import Foundation

nonisolated struct RecentlyDeletedScriptItem: Identifiable, Equatable, Sendable {
    let script: DanteScript
    let deletedAt: Date
    let daysRemaining: Int
    let previouslyLinkedFileName: String?

    var id: UUID { script.id }
}

nonisolated struct ScriptRestoreOutcome: Equatable, Sendable {
    let restoredScript: DanteScript?
    let didUnlinkCollidingVariant: Bool
    let didResetDeletedFolder: Bool
    let previouslyLinkedFileName: String?

    static let notFound = ScriptRestoreOutcome(
        restoredScript: nil,
        didUnlinkCollidingVariant: false,
        didResetDeletedFolder: false,
        previouslyLinkedFileName: nil
    )
}

nonisolated enum ScriptTrashOperations {
    static let retentionDays = 30

    /// Returns all scripts currently in Recently Deleted (soft-deleted and not permanently purged),
    /// sorted newest-deleted first, with remaining days until 30-day automatic purge.
    static func recentlyDeletedItems(
        from allScripts: [DanteScript],
        linkedFileHints: [UUID: String] = [:],
        now: Date = Date(),
        retentionDays: Int = ScriptTrashOperations.retentionDays
    ) -> [RecentlyDeletedScriptItem] {
        let clampedRetention = max(1, retentionDays)
        return allScripts
            .filter(\.isInRecentlyDeleted)
            .sorted { lhs, rhs in
                let lDate = lhs.deletedAt ?? lhs.updatedAt
                let rDate = rhs.deletedAt ?? rhs.updatedAt
                if lDate != rDate { return lDate > rDate }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            .compactMap { script -> RecentlyDeletedScriptItem? in
                guard let deletedAt = script.deletedAt else { return nil }
                let elapsedSeconds = max(0, now.timeIntervalSince(deletedAt))
                let elapsedDays = Int(floor(elapsedSeconds / 86_400))
                let remaining = max(1, clampedRetention - elapsedDays)
                return RecentlyDeletedScriptItem(
                    script: script,
                    deletedAt: deletedAt,
                    daysRemaining: remaining,
                    previouslyLinkedFileName: linkedFileHints[script.id]
                )
            }
    }

    /// Soft-deletes `id` into Recently Deleted using a monotonic LWW timestamp.
    /// Guards against deleting the final remaining active script (`MultiLanguageVariantsTests` invariant).
    @discardableResult
    static func softDelete(
        id: UUID,
        in allScripts: inout [DanteScript],
        now: Date = Date()
    ) -> DanteScript? {
        let activeCount = allScripts.reduce(0) { $0 + ($1.isDeleted ? 0 : 1) }
        guard activeCount > 1 else { return nil }
        guard let idx = allScripts.firstIndex(where: { $0.id == id && !$0.isDeleted }) else {
            return nil
        }
        let snapshot = allScripts[idx]
        let timestamp = DanteScript.nextMonotonicTimestamp(after: snapshot.syncTimestamp, now: now)
        allScripts[idx].deletedAt = timestamp
        allScripts[idx].updatedAt = timestamp
        return snapshot
    }

    /// Restores a script from Recently Deleted with a strictly newer monotonic LWW timestamp.
    /// Clears `folderID` if its parent project was deleted, and unlinks `linkedVariantGroupID`
    /// only when an active sibling in the same group already claims that canonical locale.
    @discardableResult
    static func restore(
        id: UUID,
        in allScripts: inout [DanteScript],
        validFolderIDs: Set<UUID>,
        fallbackLocale: String = "en-US",
        linkedFileHint: String? = nil,
        now: Date = Date()
    ) -> ScriptRestoreOutcome {
        guard let idx = allScripts.firstIndex(where: { $0.id == id && $0.isInRecentlyDeleted }) else {
            return .notFound
        }
        var script = allScripts[idx]
        let timestamp = DanteScript.nextMonotonicTimestamp(after: script.syncTimestamp, now: now)
        script.deletedAt = nil
        script.purgedAt = nil
        script.updatedAt = timestamp

        var didResetDeletedFolder = false
        if let folderID = script.folderID, !validFolderIDs.contains(folderID) {
            script.folderID = nil
            didResetDeletedFolder = true
        }

        var didUnlinkCollidingVariant = false
        if let groupID = script.linkedVariantGroupID {
            let restoredKey = ScriptLanguageVariants.canonicalDeduplicationKey(
                for: script.localeIdentifier ?? fallbackLocale
            )
            let hasActiveLocaleCollision = allScripts.contains { candidate in
                candidate.id != script.id
                    && !candidate.isDeleted
                    && candidate.linkedVariantGroupID == groupID
                    && ScriptLanguageVariants.canonicalDeduplicationKey(
                        for: candidate.localeIdentifier ?? fallbackLocale
                    ) == restoredKey
            }
            if hasActiveLocaleCollision {
                script.linkedVariantGroupID = nil
                didUnlinkCollidingVariant = true
            }
        }

        allScripts[idx] = script
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        return ScriptRestoreOutcome(
            restoredScript: script,
            didUnlinkCollidingVariant: didUnlinkCollidingVariant,
            didResetDeletedFolder: didResetDeletedFolder,
            previouslyLinkedFileName: linkedFileHint
        )
    }

    /// Permanently deletes scripts by converting them into content-scrubbed, monotonic-timestamped
    /// tombstones (`purgedAt != nil`) retained through the 30-day sync window so CloudKit and LAN
    /// peers (including v1.14.0) wipe deleted content via LWW and never resurrect it.
    @discardableResult
    static func permanentlyDelete(
        ids: Set<UUID>,
        in allScripts: inout [DanteScript],
        now: Date = Date()
    ) -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        var purgedIDs = Set<UUID>()
        for idx in allScripts.indices {
            let existing = allScripts[idx]
            guard ids.contains(existing.id), !existing.isPermanentlyDeleted else { continue }
            // Never permanently purge an active script unless it is already in Recently Deleted,
            // OR caller explicitly targets an inactive/trashed script.
            guard existing.isDeleted else { continue }
            let timestamp = DanteScript.nextMonotonicTimestamp(after: existing.syncTimestamp, now: now)
            allScripts[idx] = DanteScript(
                id: existing.id,
                title: "",
                pages: [""],
                presetID: nil,
                targetWPM: ScriptMetrics.defaultWPM,
                isPinned: false,
                createdAt: existing.createdAt,
                updatedAt: timestamp,
                deletedAt: timestamp,
                folderID: nil,
                tags: [],
                pageTitles: [],
                localeIdentifier: nil,
                speakerVoiceAssignments: nil,
                linkedVariantGroupID: nil,
                hookVariants: [],
                activeHookVariantIndex: 0,
                purgedAt: timestamp,
                packaging: nil
            )
            purgedIDs.insert(existing.id)
        }
        if !purgedIDs.isEmpty {
            allScripts = ScriptLibraryPersistence.sorted(allScripts)
        }
        return purgedIDs
    }

    /// Identifies tombstones present in `previous` that expired and were dropped in `current`
    /// so offline/DMG clients still purge local rehearsal history and display hints.
    static func expiredTombstoneIDs(
        previous: [DanteScript],
        current: [DanteScript]
    ) -> Set<UUID> {
        let retainedIDs = Set(current.map(\.id))
        return Set(previous.compactMap { script -> UUID? in
            guard script.isDeleted, !retainedIDs.contains(script.id) else { return nil }
            return script.id
        })
    }

    /// Prunes tombstones older than `retentionDays` locally on launch (for offline/DMG users)
    /// and returns the set of expired script IDs.
    @discardableResult
    static func pruneExpiredTombstones(
        in allScripts: inout [DanteScript],
        now: Date = Date(),
        retentionDays: Int = ScriptTrashOperations.retentionDays
    ) -> Set<UUID> {
        let cutoff = now.addingTimeInterval(-Double(max(1, retentionDays)) * 86_400)
        var expired = Set<UUID>()
        allScripts.removeAll { script in
            guard let deletedAt = script.deletedAt, deletedAt < cutoff else { return false }
            expired.insert(script.id)
            return true
        }
        return expired
    }
}
