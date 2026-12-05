//
//  ScriptLibraryStore.swift
//  Dante for Creators
//

import Foundation
import Observation

@Observable
@MainActor
final class ScriptLibraryStore {
    static let shared = ScriptLibraryStore()

    private let persistence: ScriptLibraryPersistence
    private let syncCoordinator: ScriptSyncCoordinator
    private let pronunciationStore: PronunciationDictionaryStore
    private let notifyService: Bool
    let localFileSync: LocalFileSyncCoordinator
    let thumbnailStore: ScriptThumbnailStore
    private var allScripts: [DanteScript] = []
    private var allFolders: [DanteFolder] = []
    private var allSnippets: [StudioSnippet] = []
    private var snippetsDeferredDueToUnreadableStorage = false
    private(set) var scripts: [DanteScript] = []
    private(set) var recentlyDeletedScripts: [RecentlyDeletedScriptItem] = []
    private(set) var availableTags: [String] = []
    private(set) var folderCounts: [ScriptFolderFilter: Int] = [:]
    private(set) var folders: [DanteFolder] = []
    @ObservationIgnored private var variantGroupIndex: [UUID: [DanteScript]] = [:]
    @ObservationIgnored private var deletedLinkedFileHints: [UUID: String] = [:]
    @ObservationIgnored private let rehearsalDirectoryURL: URL?
    private(set) var snippets: [StudioSnippet] = []
    private(set) var syncStatus: ScriptSyncStatus = .idle(lastSynced: nil)
    private(set) var lastLANSyncAt: Date?
    private(set) var remoteReloadRevision: Int = 0
    private(set) var thumbnailHydrationRevision: Int = 0
    var selectedScriptID: UUID
    var searchQuery: String = ""
    var selectedFolderFilter: ScriptFolderFilter = .all
    var selectedTagFilter: String? = nil

    var pronunciationDictionary: PronunciationDictionary {
        pronunciationStore.dictionary
    }

    /// Notifies `ContentView` if the active script's pages or pageTitles changed via remote CloudKit sync.
    @ObservationIgnored var onActiveScriptUpdatedRemotely: ((DanteScript) -> Void)?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored private var needsFollowUpSync = false
    @ObservationIgnored private var lanBroadcastTask: Task<Void, Never>?
    @ObservationIgnored private var diskSaveTask: Task<Void, Never>?
    @ObservationIgnored private var launchThumbnailGCTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailPruneTask: Task<Void, Never>?
    @ObservationIgnored private var pendingImmediateThumbnailPurges: Set<String> = []
    @ObservationIgnored private var thumbnailAttachGenerationByScriptID: [UUID: Int] = [:]
    @ObservationIgnored private let baselineWPMProvider: () -> Int?
    @ObservationIgnored private let paceCalibrationSyncCoordinator: PaceCalibrationSyncCoordinator
    @ObservationIgnored private let paceCalibrationPreferenceProvider: () -> SyncedPaceCalibration?
    @ObservationIgnored private let applySyncedPaceCalibrationHandler: (SyncedPaceCalibration, CreatorPresetID?) -> (changed: Bool, previousBaselineWPM: Int?)
    @ObservationIgnored private let iCloudSyncEnabledProvider: () -> Bool
    @ObservationIgnored private var lastCloudSyncAttemptAt: Date?

    init(
        persistence: ScriptLibraryPersistence = ScriptLibraryPersistence(),
        syncCoordinator: ScriptSyncCoordinator? = nil,
        notifyService: Bool = true,
        baselineWPMProvider: @escaping () -> Int? = { NotchSettings.shared.calibratedBaselineWPM },
        paceCalibrationSyncCoordinator: PaceCalibrationSyncCoordinator? = nil,
        paceCalibrationPreferenceProvider: (() -> SyncedPaceCalibration?)? = nil,
        applySyncedPaceCalibrationHandler: ((SyncedPaceCalibration, CreatorPresetID?) -> (changed: Bool, previousBaselineWPM: Int?))? = nil,
        iCloudSyncEnabledProvider: (() -> Bool)? = nil,
        pronunciationPersistence: PronunciationDictionaryPersistence? = nil,
        pronunciationSyncCoordinator: PronunciationSyncCoordinator? = nil,
        localFileSync: LocalFileSyncCoordinator? = nil,
        rehearsalDirectoryURL: URL? = nil,
        thumbnailStore: ScriptThumbnailStore? = nil
    ) {
        self.persistence = persistence
        self.notifyService = notifyService
        self.rehearsalDirectoryURL = rehearsalDirectoryURL
        self.baselineWPMProvider = baselineWPMProvider
        self.paceCalibrationSyncCoordinator = paceCalibrationSyncCoordinator
            ?? PaceCalibrationSyncCoordinator.makeDefault()
        self.paceCalibrationPreferenceProvider = paceCalibrationPreferenceProvider ?? {
            notifyService ? NotchSettings.shared.paceCalibrationPreference : nil
        }
        self.applySyncedPaceCalibrationHandler = applySyncedPaceCalibrationHandler ?? { synced, presetID in
            guard notifyService else { return (false, nil) }
            return NotchSettings.shared.applySyncedPaceCalibration(synced, activePresetID: presetID)
        }
        self.iCloudSyncEnabledProvider = iCloudSyncEnabledProvider ?? {
            NotchSettings.shared.iCloudSyncEnabled
        }
        let resolvedThumbnailStore = thumbnailStore ?? ScriptThumbnailStore(
            directoryURL: ScriptThumbnailStore.defaultDirectoryURL(alongsideLibraryFileURL: persistence.fileURL)
        )
        self.thumbnailStore = resolvedThumbnailStore
        let coordinator = syncCoordinator ?? ScriptSyncCoordinator.makeDefault(thumbnailStore: resolvedThumbnailStore)
        self.syncCoordinator = coordinator
        self.localFileSync = localFileSync ?? LocalFileSyncCoordinator(
            persistence: LinkedFilePersistence(alongsideLibraryFileURL: persistence.fileURL)
        )

        let defaultLibraryURL = ScriptLibraryPersistence().fileURL
        let resolvedPronunciationPersistence: PronunciationDictionaryPersistence
        if let pronunciationPersistence {
            resolvedPronunciationPersistence = pronunciationPersistence
        } else if persistence.fileURL != defaultLibraryURL || !notifyService {
            let siblingURL = persistence.fileURL
                .deletingLastPathComponent()
                .appendingPathComponent("pronunciations.json")
            resolvedPronunciationPersistence = PronunciationDictionaryPersistence(fileURL: siblingURL)
        } else {
            resolvedPronunciationPersistence = PronunciationDictionaryPersistence()
        }

        let resolvedPronunciationSync: PronunciationSyncCoordinator
        if let pronunciationSyncCoordinator {
            resolvedPronunciationSync = pronunciationSyncCoordinator
        } else if syncCoordinator != nil || CloudKitScriptSyncTransport.isPreviewOrTestEnvironment() {
            resolvedPronunciationSync = PronunciationSyncCoordinator(
                transport: InMemoryPronunciationSyncTransport(available: false)
            )
        } else {
            resolvedPronunciationSync = PronunciationSyncCoordinator.makeDefault()
        }

        self.pronunciationStore = PronunciationDictionaryStore(
            persistence: resolvedPronunciationPersistence,
            syncCoordinator: resolvedPronunciationSync
        )

        let loadedFolders = persistence.loadFolders()
        self.allFolders = loadedFolders
        self.folders = loadedFolders.filter { !$0.isDeleted }

        let snippetLoadResult = persistence.loadSnippetsResult()
        self.snippetsDeferredDueToUnreadableStorage = (snippetLoadResult == .unreadable)
        let initialSnippets = StudioSnippetLibrary.initialSnippets(from: snippetLoadResult)
        self.allSnippets = initialSnippets.all
        self.snippets = StudioSnippetLibrary.visible(initialSnippets.all)
        if initialSnippets.shouldPersist {
            persistence.saveSnippets(initialSnippets.all)
        }

        var loaded = persistence.load()
        let prePruneThumbnails = ScriptSyncCoordinator.referencedThumbnailIDs(
            in: loaded,
            includeRecentlyDeleted: true
        )
        let expiredOnLaunch = ScriptTrashOperations.pruneExpiredTombstones(in: &loaded)
        let activeLoaded = loaded.filter { !$0.isDeleted }
        if activeLoaded.isEmpty {
            let welcome = DanteScript.welcomeScript(forMac: true)
            loaded.removeAll { $0.id == welcome.id }
            loaded.append(welcome)
            loaded = ScriptLibraryPersistence.sorted(loaded)
            persistence.save(loaded)
        } else if !expiredOnLaunch.isEmpty {
            persistence.save(loaded)
        }
        let postPruneThumbnails = ScriptSyncCoordinator.referencedThumbnailIDs(
            in: loaded,
            includeRecentlyDeleted: true
        )
        let expiredThumbnailOrphans = prePruneThumbnails.subtracting(postPruneThumbnails)
        if !expiredThumbnailOrphans.isEmpty {
            coordinator.enqueueCloudThumbnailDeletes(expiredThumbnailOrphans)
        }
        let visible = loaded.filter { !$0.isDeleted }
        self.allScripts = loaded
        self.selectedScriptID = visible[0].id
        self.deletedLinkedFileHints = Self.loadDeletedLinkedFileHints(alongside: persistence.fileURL)
        if !expiredOnLaunch.isEmpty {
            for id in expiredOnLaunch {
                self.deletedLinkedFileHints.removeValue(forKey: id)
            }
            Self.saveDeletedLinkedFileHints(self.deletedLinkedFileHints, alongside: persistence.fileURL)
        }
        refreshDerivedVisibleScripts()
        syncActiveScriptToService(visible[0])

        if notifyService || rehearsalDirectoryURL != nil {
            RehearsalSessionStore.purgeInBackground(
                scriptIDs: expiredOnLaunch,
                directoryURL: rehearsalDirectoryURL
            )
        }

        coordinator.onStatusChange = { [weak self] status in
            self?.syncStatus = status
        }
        coordinator.onThumbnailsHydrated = { [weak self] _ in
            self?.thumbnailHydrationRevision &+= 1
        }
        coordinator.prioritizedScriptIDProvider = { [weak self] in
            self?.selectedScriptID
        }
        coordinator.isLiveSessionActiveProvider = { [weak self] in
            guard let self, self.notifyService else { return false }
            return TextreamService.shared.isPrompterActive || TextreamService.shared.directorIsReading
        }
        coordinator.referencedThumbnailIDsProvider = { [weak self] in
            guard let self else { return [] }
            return ScriptSyncCoordinator.referencedThumbnailIDs(
                in: self.allScripts,
                includeRecentlyDeleted: true
            )
        }
        self.localFileSync.host = self
        // Unconditionally register the initially selected script so linking it immediately attaches a watcher (RC-2 / SCC-1).
        self.localFileSync.setActiveScript(visible[0].id)

        // One-shot deferred post-launch orphan thumbnail GC (zero repeating timers — `PERF-6`).
        if !expiredThumbnailOrphans.isEmpty || notifyService {
            self.launchThumbnailGCTask = Task { @MainActor [weak self] in
                if expiredThumbnailOrphans.isEmpty {
                    try? await Task.sleep(for: .seconds(5))
                }
                guard !Task.isCancelled, let self else { return }
                let keeping = ScriptSyncCoordinator.referencedThumbnailIDs(
                    in: self.allScripts,
                    includeRecentlyDeleted: true
                )
                _ = await self.thumbnailStore.pruneUnreferencedAssets(
                    keeping: keeping,
                    immediatePurgeIDs: expiredThumbnailOrphans,
                    sweepStaleTempFiles: true
                )
            }
        }
    }

    private static func deletedLinkedFileHintsURL(alongside libraryFileURL: URL) -> URL {
        libraryFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("deleted-linked-file-hints.json")
    }

    private static func loadDeletedLinkedFileHints(alongside libraryFileURL: URL) -> [UUID: String] {
        let url = deletedLinkedFileHintsURL(alongside: libraryFileURL)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attrs[.size] as? NSNumber,
              fileSize.intValue > 0,
              fileSize.intValue <= 262_144,
              let data = try? Data(contentsOf: url),
              let raw = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        var result: [UUID: String] = [:]
        for (key, value) in raw {
            let safe = sanitizedDeletedFileHint(value)
            if let uuid = UUID(uuidString: key), !safe.isEmpty {
                result[uuid] = safe
            }
        }
        return result
    }

    private static func sanitizedDeletedFileHint(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let cleaned = base.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v >= 0x20
                && !(v >= 0x7F && v <= 0x9F)
                && v != 0x061C
                && !(v >= 0x200B && v <= 0x200F)
                && !(v >= 0x202A && v <= 0x202E)
                && !(v >= 0x2066 && v <= 0x2069)
                && v != 0xFEFF
        }
        return String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func saveDeletedLinkedFileHints(_ hints: [UUID: String], alongside libraryFileURL: URL) {
        var url = deletedLinkedFileHintsURL(alongside: libraryFileURL)
        if hints.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        var raw: [String: String] = [:]
        for (id, value) in hints {
            let safe = sanitizedDeletedFileHint(value)
            if !safe.isEmpty {
                raw[id.uuidString] = safe
            }
        }
        if let data = try? JSONEncoder().encode(raw) {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
    }

    func savePronunciationDictionary(_ updated: PronunciationDictionary) {
        pronunciationStore.save(updated)
        scheduleSync()
    }

    func upsertPronunciationEntry(
        _ entry: PronunciationEntry,
        replacingID: UUID? = nil,
        mergeAliasesOnly: Bool = false
    ) {
        pronunciationStore.upsert(entry, replacingID: replacingID, mergeAliasesOnly: mergeAliasesOnly)
        scheduleSync()
    }

    func deletePronunciationEntry(id: UUID) {
        pronunciationStore.deleteEntry(id: id)
        scheduleSync()
    }

    var validFolderIDs: Set<UUID> {
        Set(folders.map(\.id))
    }

    private func syncActiveScriptToService(_ script: DanteScript) {
        guard notifyService else { return }
        TextreamService.shared.applyActiveLibraryScript(script)
    }

    private func refreshDerivedVisibleScripts() {
        let visible = allScripts.filter { !$0.isDeleted }
        scripts = visible
        variantGroupIndex = ScriptLanguageVariants.buildVariantIndex(from: visible)
        recentlyDeletedScripts = ScriptTrashOperations.recentlyDeletedItems(
            from: allScripts,
            linkedFileHints: deletedLinkedFileHints
        )

        let validIDs = validFolderIDs
        var counts: [ScriptFolderFilter: Int] = [.all: visible.count, .unfiled: 0]
        var seenTags = Set<String>()
        var tagsResult: [String] = []
        for script in visible {
            if let fid = script.folderID, validIDs.contains(fid) {
                counts[.folder(fid), default: 0] += 1
            } else {
                counts[.unfiled, default: 0] += 1
            }
            for tag in script.tags {
                let key = tag.lowercased()
                if seenTags.insert(key).inserted {
                    tagsResult.append(tag)
                }
            }
        }
        folderCounts = counts
        availableTags = tagsResult.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// O(1) lookup of ordered active linked language variants for `script` (`#43`).
    func linkedVariants(for script: DanteScript?) -> [DanteScript] {
        ScriptLanguageVariants.linkedVariants(
            for: script,
            in: scripts,
            prebuiltIndex: variantGroupIndex
        )
    }

    /// Single-pass O(N) grouped project-card sections over `matchedScripts` using the cached variant index.
    func groupedSections(
        matchedScripts: [DanteScript],
        fallbackLocale: String = NotchSettings.shared.speechLocale
    ) -> ScriptLibraryGroupedSections {
        ScriptLanguageVariants.groupedSections(
            matchedScripts: matchedScripts,
            allActiveScripts: scripts,
            selectedScriptID: selectedScriptID,
            fallbackLocale: fallbackLocale,
            prebuiltIndex: variantGroupIndex
        )
    }

    var filteredScripts: [DanteScript] {
        ScriptLibraryPersistence.filtered(
            scripts,
            query: searchQuery,
            folderFilter: selectedFolderFilter,
            validFolderIDs: validFolderIDs,
            tag: selectedTagFilter
        )
    }

    var activeScript: DanteScript? {
        scripts.first { $0.id == selectedScriptID }
    }

    func folder(for script: DanteScript) -> DanteFolder? {
        guard let fid = script.folderID else { return nil }
        return folders.first { $0.id == fid }
    }

    func scriptCount(for filter: ScriptFolderFilter) -> Int {
        folderCounts[filter] ?? 0
    }

    var allScriptsSnapshot: [DanteScript] {
        allScripts
    }

    var allSnippetsSnapshot: [StudioSnippet] {
        allSnippets
    }

    var outboundSnippetsForSync: [StudioSnippet] {
        StudioSnippetLibrary.syncableOutboundSnapshot(from: allSnippets)
    }

    func filteredSnippets(query: String) -> [StudioSnippet] {
        StudioSnippet.filtered(snippets, query: query)
    }

    func scriptSummaries() -> [StudioRemoteScriptSummary] {
        scripts.map(StudioRemoteScriptSummary.init(script:))
    }

    // MARK: - CloudKit & Real-Time Push Sync

    func startCloudSyncOnLaunch() async {
        guard NotchSettings.shared.iCloudSyncEnabled else { return }
        await syncCoordinator.registerSubscriptionIfNeeded(enabled: true)
        await syncWithCloud()
    }

    func syncIfStale(minInterval: TimeInterval = 30) async {
        guard NotchSettings.shared.iCloudSyncEnabled else { return }
        if let last = lastCloudSyncAttemptAt, Date().timeIntervalSince(last) < minInterval {
            return
        }
        await syncWithCloud()
    }

    func syncWithCloud() async {
        if isSyncing {
            needsFollowUpSync = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }

        repeat {
            needsFollowUpSync = false
            lastCloudSyncAttemptAt = Date()
            let syncEnabled = iCloudSyncEnabledProvider()
            let localPace = paceCalibrationPreferenceProvider()
            if let syncedPace = await paceCalibrationSyncCoordinator.synchronize(
                local: localPace,
                enabled: syncEnabled
            ) {
                let outcome = applySyncedPaceCalibrationHandler(syncedPace, activeScript?.presetID)
                if outcome.changed {
                    _ = applyCalibratedBaselineWPM(
                        syncedPace.baselineWPM,
                        previousBaselineWPM: outcome.previousBaselineWPM,
                        includeActiveScript: false,
                        triggerCloudSync: false
                    )
                }
            }
            let merged = await syncCoordinator.synchronize(
                scriptsProvider: { [weak self] in self?.allScripts ?? [] },
                foldersProvider: { [weak self] in self?.allFolders ?? [] },
                snippetsProvider: { [weak self] in self?.allSnippets ?? [] },
                enabled: syncEnabled
            )
            let scriptsChanged = applyMergedScripts(
                merged.scripts,
                hardDeletedIDs: syncCoordinator.lastHardDeletedIDs,
                enforceLANBounds: false,
                triggerCloudSync: false,
                notifyLANPeers: true
            )
            let localFolderEdited = applyMergedFolders(merged.folders)
            let pronBeforeSync = pronunciationStore.dictionary
            let localPronunciationEdited = await pronunciationStore.syncWithCloud(
                enabled: syncEnabled
            )
            if notifyService && pronunciationStore.dictionary != pronBeforeSync {
                TextreamService.shared.refreshPronunciationHintsForActiveSession()
            }
            let snippetOutcome = applyMergedSnippets(
                merged.snippets,
                enforceLANBounds: false,
                triggerCloudSync: false,
                notifyLANPeers: true
            )
            if (localFolderEdited || localPronunciationEdited || snippetOutcome.localWon || (scriptsChanged && merged.scripts != allScripts))
                && syncEnabled {
                needsFollowUpSync = true
            }
        } while needsFollowUpSync
    }

    @discardableResult
    func handleRemoteCloudKitNotification() async -> BackgroundPullResult {
        guard iCloudSyncEnabledProvider() else { return .noData }
        lastCloudSyncAttemptAt = Date()
        var paceDidChange = false
        let localPace = paceCalibrationPreferenceProvider()
        if let syncedPace = await paceCalibrationSyncCoordinator.pullRemote(
            local: localPace,
            enabled: true
        ) {
            let outcome = applySyncedPaceCalibrationHandler(syncedPace, activeScript?.presetID)
            if outcome.changed {
                paceDidChange = true
                _ = applyCalibratedBaselineWPM(
                    syncedPace.baselineWPM,
                    previousBaselineWPM: outcome.previousBaselineWPM,
                    includeActiveScript: false,
                    triggerCloudSync: false
                )
            }
        }
        let outcome = await syncCoordinator.pullRemoteChanges(
            snapshotProvider: { [weak self] in self?.allScripts ?? [] },
            enabled: true
        )
        _ = applyMergedScripts(
            outcome.scripts,
            hardDeletedIDs: syncCoordinator.lastHardDeletedIDs,
            enforceLANBounds: false,
            triggerCloudSync: false,
            notifyLANPeers: true
        )
        let pronBeforePull = pronunciationStore.dictionary
        let pronResult = await pronunciationStore.pullRemoteChanges(enabled: true)
        if notifyService && pronunciationStore.dictionary != pronBeforePull {
            TextreamService.shared.refreshPronunciationHintsForActiveSession()
        }
        let remoteSnippets = await syncCoordinator.fetchCachedRemoteSnippets()
        let snippetsChanged: Bool
        if !remoteSnippets.isEmpty {
            snippetsChanged = applyMergedSnippets(
                remoteSnippets,
                enforceLANBounds: false,
                triggerCloudSync: false,
                notifyLANPeers: true
            ).didChange
        } else {
            snippetsChanged = false
        }
        if outcome.result == .newData || pronResult == .newData || snippetsChanged || paceDidChange {
            return .newData
        }
        if outcome.result == .failed || pronResult == .failed {
            return .failed
        }
        return .noData
    }

    func handleCloudAccountChanged() async {
        await paceCalibrationSyncCoordinator.handleAccountChanged()
        await syncCoordinator.handleAccountChanged()
        await pronunciationStore.handleCloudAccountChanged()
        await startCloudSyncOnLaunch()
    }

    // MARK: - Local Wi-Fi Bonjour Sync Bridge

    /// Merges incoming scripts from a PIN-authenticated iOS/iPadOS peer over LAN Bonjour
    /// using deterministic LWW + soft-delete tombstones, enforcing post-merge bounds.
    func mergeFromLAN(remoteScripts: [DanteScript]) -> (scripts: [DanteScript], didChange: Bool) {
        let didChange = applyMergedScripts(
            remoteScripts,
            hardDeletedIDs: [],
            enforceLANBounds: true,
            triggerCloudSync: true,
            notifyLANPeers: false
        )
        lastLANSyncAt = Date()
        return (allScripts, didChange)
    }

    /// Merges incoming scripts and optional snippets from a PIN-authenticated iOS/iPadOS peer
    /// over LAN Bonjour. When `remoteSnippets == nil` (older iOS client), local snippets remain intact
    /// and the reply omits snippets (`nil`) for strict wire compatibility.
    func mergeLibraryFromLAN(
        remoteScripts: [DanteScript],
        remoteSnippets: [StudioSnippet]?
    ) -> (scripts: [DanteScript], snippets: [StudioSnippet]?, didChange: Bool) {
        let scriptsChanged = applyMergedScripts(
            remoteScripts,
            hardDeletedIDs: [],
            enforceLANBounds: true,
            triggerCloudSync: true,
            notifyLANPeers: false
        )
        var snippetsChanged = false
        let replySnippets: [StudioSnippet]?
        if let remoteSnippets {
            let outcome = applyMergedSnippets(
                remoteSnippets,
                enforceLANBounds: true,
                triggerCloudSync: true,
                notifyLANPeers: false
            )
            snippetsChanged = outcome.didChange
            let byteBudget = StudioRemotePayloadValidator.remainingSnippetByteBudget(forScripts: allScripts)
            replySnippets = StudioSnippetLibrary.lanOutboundSnapshot(
                from: allSnippets,
                maxCount: StudioBonjour.maxSyncSnippetCount,
                maxBytes: byteBudget
            )
        } else {
            replySnippets = nil
        }
        lastLANSyncAt = Date()
        return (allScripts, replySnippets, scriptsChanged || snippetsChanged)
    }

    // MARK: - Studio Snippets CRUD

    private func saveSnippetsSafely() {
        if snippetsDeferredDueToUnreadableStorage {
            switch persistence.loadSnippetsResult() {
            case .unreadable:
                return
            case .loaded(let diskSnippets):
                let merged = StudioSnippet.merge(local: allSnippets, remote: diskSnippets)
                allSnippets = merged
                snippets = StudioSnippetLibrary.visible(merged)
                snippetsDeferredDueToUnreadableStorage = false
            case .missing, .corrupt:
                snippetsDeferredDueToUnreadableStorage = false
            }
        }
        persistence.saveSnippets(allSnippets)
    }

    @discardableResult
    func createSnippet(
        trigger: String,
        title: String,
        body: String,
        isLocked: Bool
    ) -> Result<StudioSnippet, StudioSnippetLibraryError> {
        switch StudioSnippetLibrary.create(
            in: allSnippets,
            trigger: trigger,
            title: title,
            body: body,
            isLocked: isLocked
        ) {
        case .failure(let error):
            return .failure(error)
        case .success(let outcome):
            allSnippets = outcome.all
            snippets = StudioSnippetLibrary.visible(allSnippets)
            saveSnippetsSafely()
            scheduleSync()
            scheduleLANBroadcast()
            return .success(outcome.snippet)
        }
    }

    @discardableResult
    func updateSnippet(
        id: UUID,
        trigger: String,
        title: String,
        body: String,
        isLocked: Bool
    ) -> Result<Void, StudioSnippetLibraryError> {
        switch StudioSnippetLibrary.update(
            in: allSnippets,
            id: id,
            trigger: trigger,
            title: title,
            body: body,
            isLocked: isLocked
        ) {
        case .failure(let error):
            return .failure(error)
        case .success(let updatedAll):
            allSnippets = updatedAll
            snippets = StudioSnippetLibrary.visible(allSnippets)
            saveSnippetsSafely()
            scheduleSync()
            scheduleLANBroadcast()
            return .success(())
        }
    }

    func deleteSnippet(id: UUID) {
        let updatedAll = StudioSnippetLibrary.softDelete(in: allSnippets, id: id)
        guard updatedAll != allSnippets else { return }
        allSnippets = updatedAll
        snippets = StudioSnippetLibrary.visible(allSnippets)
        saveSnippetsSafely()
        scheduleSync()
        scheduleLANBroadcast()
    }

    @discardableResult
    private func applyMergedSnippets(
        _ incomingSnippets: [StudioSnippet],
        enforceLANBounds: Bool,
        triggerCloudSync: Bool,
        notifyLANPeers: Bool
    ) -> StudioSnippetMergeOutcome {
        let outcome = StudioSnippetLibrary.reconcileMerged(
            local: allSnippets,
            incoming: incomingSnippets,
            maxCount: enforceLANBounds ? StudioBonjour.maxSyncSnippetCount : nil
        )
        if outcome.didChange {
            allSnippets = outcome.allSnippets
            snippets = outcome.visibleSnippets
            saveSnippetsSafely()
            if triggerCloudSync {
                scheduleSync()
            }
            if notifyLANPeers {
                scheduleLANBroadcast()
            }
        }
        return outcome
    }

    private func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self else { return }
            await self.syncWithCloud()
        }
    }

    @discardableResult
    private func applyMergedFolders(_ incomingFolders: [DanteFolder]) -> Bool {
        let remergedFolders = DanteFolder.merge(local: allFolders, remote: incomingFolders)
        let incomingByID = Dictionary(incomingFolders.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let localWonFolder = remergedFolders.contains { item in
            guard let inc = incomingByID[item.id] else { return true }
            return !inc.isSyncEquivalent(to: item)
        }
        let nextAllFolders = ScriptLibraryPersistence.sortedFolders(remergedFolders)
        let visibleFolders = nextAllFolders.filter { !$0.isDeleted }
        if nextAllFolders != allFolders {
            allFolders = nextAllFolders
            folders = visibleFolders
            if case .folder(let activeFolderID) = selectedFolderFilter,
               !visibleFolders.contains(where: { $0.id == activeFolderID }) {
                selectedFolderFilter = .all
            }
            persistence.saveFolders(allFolders)
        }
        return localWonFolder
    }

    // MARK: - Folder CRUD (Non-Destructive Delete)

    @discardableResult
    func createFolder(
        name: String,
        colorToken: FolderColorToken = .blue,
        iconName: String = DanteFolder.defaultIconName
    ) -> DanteFolder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextOrder = (folders.map(\.sortOrder).max() ?? -1) + 1
        let folder = DanteFolder(
            name: trimmed.isEmpty ? "New Project" : trimmed,
            colorToken: colorToken,
            iconName: iconName,
            sortOrder: nextOrder
        )
        allFolders.append(folder)
        allFolders = ScriptLibraryPersistence.sortedFolders(allFolders)
        folders = allFolders.filter { !$0.isDeleted }
        refreshDerivedVisibleScripts()
        persistence.saveFolders(allFolders)
        scheduleSync()
        return folder
    }

    func renameFolder(id: UUID, to newName: String) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        allFolders[idx].name = trimmed
        allFolders[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allFolders[idx].syncTimestamp)
        allFolders = ScriptLibraryPersistence.sortedFolders(allFolders)
        folders = allFolders.filter { !$0.isDeleted }
        refreshDerivedVisibleScripts()
        persistence.saveFolders(allFolders)
        scheduleSync()
    }

    func updateFolder(
        id: UUID,
        name: String? = nil,
        colorToken: FolderColorToken? = nil,
        iconName: String? = nil
    ) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { allFolders[idx].name = trimmed }
        }
        if let colorToken {
            allFolders[idx].colorToken = colorToken
        }
        if let iconName, !iconName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            allFolders[idx].iconName = iconName
        }
        allFolders[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allFolders[idx].syncTimestamp)
        allFolders = ScriptLibraryPersistence.sortedFolders(allFolders)
        folders = allFolders.filter { !$0.isDeleted }
        refreshDerivedVisibleScripts()
        persistence.saveFolders(allFolders)
        scheduleSync()
    }

    /// Soft-deletes ONLY the `DanteFolder` tombstone. Member scripts are intentionally NOT mutated
    /// or bumped in `updatedAt` so offline script edits on other devices are never clobbered via LWW;
    /// scripts referencing a deleted folder resolve cleanly as Unfiled everywhere.
    func deleteFolder(id: UUID) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let now = DanteScript.nextMonotonicTimestamp(after: allFolders[idx].syncTimestamp)
        allFolders[idx].deletedAt = now
        allFolders[idx].updatedAt = now
        folders = allFolders.filter { !$0.isDeleted }
        if selectedFolderFilter == .folder(id) {
            selectedFolderFilter = .all
        }
        refreshDerivedVisibleScripts()
        persistence.saveFolders(allFolders)
        scheduleSync()
    }

    private func scheduleLANBroadcast() {
        guard notifyService, TextreamService.shared.directorServer.isRunning else { return }
        lanBroadcastTask?.cancel()
        lanBroadcastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, self != nil else { return }
            TextreamService.shared.directorServer.notifyScriptLibraryChanged(
                lanSyncEnabled: NotchSettings.shared.lanScriptSyncEnabled
            )
        }
    }

    @discardableResult
    private func applyMergedScripts(
        _ incoming: [DanteScript],
        hardDeletedIDs: Set<UUID>,
        enforceLANBounds: Bool,
        triggerCloudSync: Bool,
        notifyLANPeers: Bool
    ) -> Bool {
        // Re-merge against live local scripts so edits typed during async I/O are never lost.
        let previousSelectedID = selectedScriptID
        let previousAll = allScripts
        let previousActive = activeScript
        let previousPurgedIDs = Set(previousAll.filter(\.isPermanentlyDeleted).map(\.id))
        let incomingByID = Dictionary(
            incoming.map { ($0.id, $0) },
            uniquingKeysWith: { existing, candidate in
                candidate.syncTimestamp >= existing.syncTimestamp ? candidate : existing
            }
        )
        let filteredLocal = hardDeletedIDs.isEmpty
            ? allScripts
            : allScripts.filter { script in
                !(hardDeletedIDs.contains(script.id) && incomingByID[script.id] == nil)
            }
        var nextAll = DanteScript.merge(local: filteredLocal, remote: incoming)

        if enforceLANBounds && nextAll.count > StudioBonjour.maxSyncScriptCount {
            let active = nextAll.filter { !$0.isDeleted }
            let tombstones = nextAll.filter(\.isDeleted).sorted { $0.syncTimestamp > $1.syncTimestamp }
            let cappedActive = Array(active.prefix(StudioBonjour.maxSyncScriptCount))
            let remainingBudget = max(0, StudioBonjour.maxSyncScriptCount - cappedActive.count)
            nextAll = ScriptLibraryPersistence.sorted(cappedActive + Array(tombstones.prefix(remainingBudget)))
        }

        var visible = nextAll.filter { !$0.isDeleted }
        if visible.isEmpty {
            let welcome = DanteScript.welcomeScript(forMac: true)
            nextAll.removeAll { $0.id == welcome.id }
            nextAll.append(welcome)
            nextAll = ScriptLibraryPersistence.sorted(nextAll)
            visible = nextAll.filter { !$0.isDeleted }
        }
        guard nextAll != previousAll else { return false }

        let expiredIDs = ScriptTrashOperations.expiredTombstoneIDs(previous: previousAll, current: nextAll)
        let newlyPurgedIDs = Set(nextAll.compactMap { script -> UUID? in
            guard script.isPermanentlyDeleted, !previousPurgedIDs.contains(script.id) else { return nil }
            return script.id
        })
        let rehearsalPurgeIDs = hardDeletedIDs.union(expiredIDs).union(newlyPurgedIDs)
        if !rehearsalPurgeIDs.isEmpty {
            var hintsChanged = false
            for id in rehearsalPurgeIDs {
                if deletedLinkedFileHints.removeValue(forKey: id) != nil {
                    hintsChanged = true
                }
            }
            if hintsChanged {
                Self.saveDeletedLinkedFileHints(deletedLinkedFileHints, alongside: persistence.fileURL)
            }
            if notifyService || rehearsalDirectoryURL != nil {
                RehearsalSessionStore.purgeInBackground(
                    scriptIDs: rehearsalPurgeIDs,
                    directoryURL: rehearsalDirectoryURL
                )
            }
        }

        let previousThumbnails = ScriptSyncCoordinator.referencedThumbnailIDs(
            in: previousAll,
            includeRecentlyDeleted: true
        )
        let nextThumbnails = ScriptSyncCoordinator.referencedThumbnailIDs(
            in: nextAll,
            includeRecentlyDeleted: true
        )
        let droppedThumbnails = previousThumbnails.subtracting(nextThumbnails)
        let purgedScriptThumbnails = Set(previousAll.compactMap { script -> String? in
            guard rehearsalPurgeIDs.contains(script.id) else { return nil }
            return script.normalizedPackaging?.thumbnailAssetID
        }).subtracting(nextThumbnails)

        allScripts = nextAll
        refreshDerivedVisibleScripts()

        if !droppedThumbnails.isEmpty {
            pruneUnreferencedThumbnails(
                immediatePurgeIDs: purgedScriptThumbnails,
                enqueueCloudDelete: triggerCloudSync && !purgedScriptThumbnails.isEmpty
            )
        }

        if let active = scripts.first(where: { $0.id == selectedScriptID }) {
            if notifyService,
               TextreamService.shared.currentFileURL == nil,
               !TextreamService.shared.directorIsReading,
               TextreamService.shared.activeScriptID == active.id {
                if !TextreamService.shared.isPrompterActive {
                    syncActiveScriptToService(active)
                } else if previousActive?.localeIdentifier != active.localeIdentifier {
                    // Safe to update stored metadata while prompter is running:
                    // NotchOverlayController snapshots activeSessionSpeechLocaleIdentifier at show().
                    TextreamService.shared.activeScriptLocaleIdentifier = active.localeIdentifier
                }
            }
            // Note: intentionally exclude `packaging` from `remoteReloadRevision` / `onActiveScriptUpdatedRemotely`
            // so remote title/thumbnail sync never wipes the active NSTextView undo stack (`COR-5`).
            if previousActive?.pages != active.pages
                || previousActive?.pageTitles != active.pageTitles
                || previousActive?.title != active.title
                || previousActive?.targetWPM != active.targetWPM
                || previousActive?.hookVariants != active.hookVariants
                || previousActive?.clampedActiveHookVariantIndex != active.clampedActiveHookVariantIndex {
                remoteReloadRevision &+= 1
                onActiveScriptUpdatedRemotely?(active)
            }
        } else if let fallback = ScriptLanguageVariants.nextSelectionAfterDeleting(
            deletedScript: previousActive,
            remainingVisible: scripts
        ) {
            selectedScriptID = fallback.id
            if notifyService,
               TextreamService.shared.currentFileURL == nil,
               !TextreamService.shared.directorIsReading,
               !TextreamService.shared.isPrompterActive,
               TextreamService.shared.activeScriptID == previousSelectedID {
                syncActiveScriptToService(fallback)
            }
            remoteReloadRevision &+= 1
            onActiveScriptUpdatedRemotely?(fallback)
        }

        flushPendingLibrarySave()
        let previousPagesByID = Dictionary(
            previousAll.map { ($0.id, $0.pages) },
            uniquingKeysWith: { _, latest in latest }
        )
        let liveIDs = Set(visible.map(\.id))
        let changedIDs = Set(visible.compactMap { script -> UUID? in
            previousPagesByID[script.id] != script.pages ? script.id : nil
        })
        localFileSync.handleLibraryScriptsMerged(liveScriptIDs: liveIDs, changedScriptIDs: changedIDs)
        if selectedScriptID != previousSelectedID {
            localFileSync.setActiveScript(selectedScriptID)
        }
        if triggerCloudSync {
            scheduleSync()
        }
        if notifyLANPeers {
            scheduleLANBroadcast()
        }
        return true
    }

    // MARK: - Script CRUD / Local Mutations

    @discardableResult
    func createScript(
        title: String = "Untitled Script",
        pages: [String] = [""],
        presetID: CreatorPresetID? = nil,
        targetWPM: Int? = nil,
        folderID: UUID? = nil,
        tags: [String] = [],
        pageTitles: [String] = [],
        inheritActiveFolderFilterWhenNil: Bool = true
    ) -> DanteScript {
        let resolvedWPM = ScriptMetrics.clampedWPM(
            targetWPM ?? CreatorPreset.effectiveTargetWPM(for: presetID, baseline: baselineWPMProvider())
        )
        let resolvedFolderID: UUID?
        if let folderID {
            resolvedFolderID = validFolderIDs.contains(folderID) ? folderID : nil
        } else if inheritActiveFolderFilterWhenNil,
                  case .folder(let activeFolderID) = selectedFolderFilter,
                  validFolderIDs.contains(activeFolderID) {
            resolvedFolderID = activeFolderID
        } else {
            resolvedFolderID = nil
        }
        let script = DanteScript(
            title: title,
            pages: pages,
            presetID: presetID,
            targetWPM: resolvedWPM,
            folderID: resolvedFolderID,
            tags: tags,
            pageTitles: pageTitles
        )
        allScripts.insert(script, at: 0)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        selectedScriptID = script.id
        syncActiveScriptToService(script)
        flushPendingLibrarySave()
        localFileSync.setActiveScript(script.id)
        scheduleSync()
        scheduleLANBroadcast()
        return script
    }

    /// Applies a newly calibrated (or reset) personal baseline WPM across the active script
    /// and uncustomized default-target library scripts in a single O(N) pass, delegating to
    /// `PaceCalibrationPolicy` so tombstones, Welcome seeds, and custom targets stay intact.
    @discardableResult
    func applyCalibratedBaselineWPM(
        _ newBaselineWPM: Int?,
        previousBaselineWPM: Int?,
        includeActiveScript: Bool = true,
        triggerCloudSync: Bool = true
    ) -> Set<UUID> {
        let update = PaceCalibrationPolicy.applyingBaselineChange(
            to: allScripts,
            activeScriptID: includeActiveScript ? selectedScriptID : nil,
            previousBaselineWPM: previousBaselineWPM,
            newBaselineWPM: newBaselineWPM
        )

        var didScheduleSync = false
        if update.hasChanges {
            allScripts = ScriptLibraryPersistence.sorted(update.scripts)
            refreshDerivedVisibleScripts()
            persistence.save(allScripts)
            if triggerCloudSync && update.shouldTriggerSync {
                scheduleSync()
                didScheduleSync = true
            }
            scheduleLANBroadcast()
        }

        if triggerCloudSync && !didScheduleSync && notifyService && iCloudSyncEnabledProvider() {
            scheduleSync()
        }

        if notifyService {
            if let active = activeScript, TextreamService.shared.activeScriptID == selectedScriptID {
                TextreamService.shared.activeTargetWPM = active.targetWPM
            } else if TextreamService.shared.currentFileURL != nil {
                TextreamService.shared.activeTargetWPM = PaceCalibrationPolicy.effectiveBaselineWPM(
                    calibrated: newBaselineWPM
                )
            }
        }

        return update.changedIDs
    }

    func selectScript(_ script: DanteScript) {
        flushPendingDiskSave()
        selectedScriptID = script.id
        syncActiveScriptToService(script)
        localFileSync.setActiveScript(script.id)
    }

    func flushPendingDiskSave() {
        guard diskSaveTask != nil else { return }
        diskSaveTask?.cancel()
        diskSaveTask = nil
        persistence.save(allScripts)
    }

    private func persistScripts(immediateDiskWrite: Bool) {
        if immediateDiskWrite {
            diskSaveTask?.cancel()
            diskSaveTask = nil
            persistence.save(allScripts)
        } else {
            diskSaveTask?.cancel()
            diskSaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self else { return }
                self.diskSaveTask = nil
                self.persistence.save(self.allScripts)
            }
        }
    }

    /// Updates hook variants and active hook selection on the active script, enforcing the 5-variant cap
    /// and combined CloudKit/LAN 512 KB byte budget while debouncing disk writes during typing.
    @discardableResult
    func updateActiveHookVariants(
        _ hookVariants: [String],
        activeIndex: Int,
        immediateDiskWrite: Bool = false
    ) -> Bool {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return false }
        let boundedHooks = Array(hookVariants.prefix(DanteScript.maxHookVariantsCount))
        let clampedIndex = DanteScript.clampedHookVariantIndex(activeIndex, count: boundedHooks.count)

        var candidate = allScripts[idx]
        candidate.hookVariants = boundedHooks
        candidate.activeHookVariantIndex = clampedIndex
        guard candidate.estimatedPayloadUTF8Bytes <= StudioBonjour.maxSingleScriptBytes else { return false }

        guard allScripts[idx].hookVariants != boundedHooks
            || allScripts[idx].clampedActiveHookVariantIndex != clampedIndex else {
            return true
        }
        if let fid = candidate.folderID, !validFolderIDs.contains(fid) {
            candidate.folderID = nil
        }
        candidate.updatedAt = DanteScript.nextMonotonicTimestamp(after: candidate.syncTimestamp)
        allScripts[idx] = candidate
        if immediateDiskWrite {
            allScripts = ScriptLibraryPersistence.sorted(allScripts)
            refreshDerivedVisibleScripts()
        } else if let visibleIdx = scripts.firstIndex(where: { $0.id == candidate.id }) {
            // Update in place during debounced typing to avoid O(N log N) library resort on every keystroke.
            scripts[visibleIdx] = candidate
            if let groupID = ScriptLanguageVariants.validatedGroupID(candidate.linkedVariantGroupID),
               var bucket = variantGroupIndex[groupID],
               let bucketIdx = bucket.firstIndex(where: { $0.id == candidate.id }) {
                bucket[bucketIdx] = candidate
                variantGroupIndex[groupID] = bucket
            }
        } else {
            allScripts = ScriptLibraryPersistence.sorted(allScripts)
            refreshDerivedVisibleScripts()
        }
        persistScripts(immediateDiskWrite: immediateDiskWrite)
        scheduleSync()
        scheduleLANBroadcast()
        return true
    }

    /// Targeted single-hook update for mid-take inline edits so remote edits to other hooks/pages are never clobbered.
    @discardableResult
    func updateHookVariant(
        scriptID: UUID,
        at variantIndex: Int,
        replacing expectedText: String,
        with newText: String
    ) -> Bool {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }),
              allScripts[idx].hookVariants.indices.contains(variantIndex),
              allScripts[idx].hookVariants[variantIndex] == expectedText else {
            return false
        }
        guard expectedText != newText else { return true }
        var candidate = allScripts[idx]
        candidate.hookVariants[variantIndex] = newText
        guard candidate.estimatedPayloadUTF8Bytes <= StudioBonjour.maxSingleScriptBytes else { return false }

        candidate.updatedAt = DanteScript.nextMonotonicTimestamp(after: candidate.syncTimestamp)
        allScripts[idx] = candidate
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        persistScripts(immediateDiskWrite: true)
        scheduleSync()
        scheduleLANBroadcast()
        return true
    }

    func updateActivePages(_ pages: [String], pageTitles: [String]? = nil) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        let normalized = pages.isEmpty ? [""] : pages
        let nextTitles = pageTitles ?? allScripts[idx].pageTitles
        guard allScripts[idx].pages != normalized || allScripts[idx].pageTitles != nextTitles else { return }
        let scriptID = allScripts[idx].id
        var folderChanged = false
        allScripts[idx].pages = normalized
        allScripts[idx].pageTitles = nextTitles
        // Lazily clear orphan folderID on a legitimate edit
        if let fid = allScripts[idx].folderID, !validFolderIDs.contains(fid) {
            allScripts[idx].folderID = nil
            folderChanged = true
        }
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        let updated = allScripts[idx]

        // Fast path (`#146` PERF-2): if the script already leads its pinned/unpinned partition
        // in visible `scripts` and its folder didn't change, update `scripts` and `variantGroupIndex`
        // in place without re-sorting all scripts or rebuilding `folderCounts`/`availableTags` on every keystroke.
        let visibleIdx = scripts.firstIndex(where: { $0.id == scriptID })
        let needsResort: Bool = {
            guard let vIdx = visibleIdx else { return true }
            if vIdx == 0 { return false }
            let prev = scripts[vIdx - 1]
            return prev.isPinned == updated.isPinned
        }()
        if needsResort || folderChanged {
            allScripts = ScriptLibraryPersistence.sorted(allScripts)
            refreshDerivedVisibleScripts()
        } else if let visibleIdx {
            scripts[visibleIdx] = updated
            if let groupID = ScriptLanguageVariants.validatedGroupID(updated.linkedVariantGroupID),
               var bucket = variantGroupIndex[groupID],
               let bucketIdx = bucket.firstIndex(where: { $0.id == updated.id }) {
                bucket[bucketIdx] = updated
                variantGroupIndex[groupID] = bucket
            }
        } else {
            refreshDerivedVisibleScripts()
        }
        persistScripts(immediateDiskWrite: !notifyService)
        didMutateLocalPages(for: scriptID)
        scheduleSync()
        scheduleLANBroadcast()
    }

    // MARK: - Title & Thumbnail Packaging Scratchpad (`#44`)

    @discardableResult
    func updateActivePackaging(
        _ packaging: ScriptPackaging?,
        immediateDiskWrite: Bool = false
    ) -> Bool {
        updatePackaging(
            forScriptID: selectedScriptID,
            packaging: packaging,
            immediateDiskWrite: immediateDiskWrite
        )
    }

    @discardableResult
    func updatePackaging(
        forScriptID scriptID: UUID,
        packaging: ScriptPackaging?,
        immediateDiskWrite: Bool = false
    ) -> Bool {
        applyPackaging(
            forScriptID: scriptID,
            nextPackaging: packaging?.normalizedOrNil(),
            immediateDiskWrite: immediateDiskWrite
        )
    }

    @discardableResult
    func promoteWorkingTitleToScriptTitle(_ rawTitle: String) -> Bool {
        let clean = ScriptPackaging.sanitizeWorkingTitle(rawTitle)
        guard !clean.isEmpty else { return false }
        updateActiveMetadata(title: clean)
        return true
    }

    @discardableResult
    func attachThumbnail(
        fromFileURL url: URL,
        toScriptID targetScriptID: UUID? = nil,
        abortIfDeselected: Bool = true
    ) async throws -> ThumbnailIngestResult {
        let scriptID = targetScriptID ?? selectedScriptID
        guard allScripts.contains(where: { $0.id == scriptID && !$0.isDeleted }) else {
            throw CancellationError()
        }
        thumbnailAttachGenerationByScriptID[scriptID, default: 0] &+= 1
        let generation = thumbnailAttachGenerationByScriptID[scriptID, default: 0]
        // Exclude `scriptID` so replacing its sole-owned thumbnail still succeeds at the 500-asset quota ceiling.
        let keeping = ScriptSyncCoordinator.referencedThumbnailIDs(
            in: allScripts.filter { $0.id != scriptID },
            includeRecentlyDeleted: true
        )
        let result = try await thumbnailStore.ingestImage(
            fromFileURL: url,
            keepingReferencedIDs: keeping,
            pinAfterWrite: true
        )
        do {
            let attached = try finishThumbnailAttach(
                result,
                forScriptID: scriptID,
                expectedGeneration: generation,
                abortIfDeselected: abortIfDeselected
            )
            await thumbnailStore.unpinAsset(result.assetID)
            return attached
        } catch {
            await thumbnailStore.unpinAsset(result.assetID)
            pruneUnreferencedThumbnails(immediatePurgeIDs: [result.assetID], enqueueCloudDelete: false)
            throw error
        }
    }

    @discardableResult
    func attachThumbnail(
        data: Data,
        toScriptID targetScriptID: UUID? = nil,
        abortIfDeselected: Bool = true
    ) async throws -> ThumbnailIngestResult {
        let scriptID = targetScriptID ?? selectedScriptID
        guard allScripts.contains(where: { $0.id == scriptID && !$0.isDeleted }) else {
            throw CancellationError()
        }
        thumbnailAttachGenerationByScriptID[scriptID, default: 0] &+= 1
        let generation = thumbnailAttachGenerationByScriptID[scriptID, default: 0]
        let keeping = ScriptSyncCoordinator.referencedThumbnailIDs(
            in: allScripts.filter { $0.id != scriptID },
            includeRecentlyDeleted: true
        )
        let result = try await thumbnailStore.ingestImage(
            data: data,
            keepingReferencedIDs: keeping,
            pinAfterWrite: true
        )
        do {
            let attached = try finishThumbnailAttach(
                result,
                forScriptID: scriptID,
                expectedGeneration: generation,
                abortIfDeselected: abortIfDeselected
            )
            await thumbnailStore.unpinAsset(result.assetID)
            return attached
        } catch {
            await thumbnailStore.unpinAsset(result.assetID)
            pruneUnreferencedThumbnails(immediatePurgeIDs: [result.assetID], enqueueCloudDelete: false)
            throw error
        }
    }

    func removeThumbnail(fromScriptID targetScriptID: UUID? = nil) {
        let scriptID = targetScriptID ?? selectedScriptID
        // Supersede any in-flight thumbnail attach for this script (`FAIL-4`).
        thumbnailAttachGenerationByScriptID[scriptID, default: 0] &+= 1
        guard let existing = allScripts.first(where: { $0.id == scriptID && !$0.isDeleted }) else {
            return
        }
        let next = (existing.normalizedPackaging ?? ScriptPackaging())
            .withThumbnailAssetID(nil)
            .normalizedOrNil()
        _ = applyPackaging(forScriptID: scriptID, nextPackaging: next, immediateDiskWrite: true)
    }

    func hydrateThumbnailIfNeeded(assetID: String) {
        guard let validID = ScriptPackaging.validatedThumbnailAssetID(assetID) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let keeping = ScriptSyncCoordinator.referencedThumbnailIDs(
                in: self.allScripts,
                includeRecentlyDeleted: true
            )
            _ = await self.syncCoordinator.hydrateThumbnailIfNeeded(
                assetID: validID,
                enabled: self.iCloudSyncEnabledProvider(),
                keepingReferencedIDs: keeping
            )
        }
    }

    private func finishThumbnailAttach(
        _ result: ThumbnailIngestResult,
        forScriptID scriptID: UUID,
        expectedGeneration: Int,
        abortIfDeselected: Bool
    ) throws -> ThumbnailIngestResult {
        let isStillCurrent = thumbnailAttachGenerationByScriptID[scriptID] == expectedGeneration
        let isStillSelected = !abortIfDeselected || selectedScriptID == scriptID
        guard isStillCurrent,
              isStillSelected,
              let existing = allScripts.first(where: { $0.id == scriptID && !$0.isDeleted }) else {
            throw CancellationError()
        }
        let next = (existing.normalizedPackaging ?? ScriptPackaging())
            .withThumbnailAssetID(result.assetID)
            .normalizedOrNil()
        guard applyPackaging(forScriptID: scriptID, nextPackaging: next, immediateDiskWrite: true) else {
            throw ScriptThumbnailError.writeFailed
        }
        thumbnailHydrationRevision &+= 1
        return result
    }

    @discardableResult
    private func applyPackaging(
        forScriptID scriptID: UUID,
        nextPackaging: ScriptPackaging?,
        immediateDiskWrite: Bool
    ) -> Bool {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }) else {
            return false
        }
        let previousAssetID = allScripts[idx].normalizedPackaging?.thumbnailAssetID
        var candidate = allScripts[idx]
        candidate.packaging = nextPackaging
        guard candidate.estimatedPayloadUTF8Bytes <= StudioBonjour.maxSingleScriptBytes else {
            return false
        }
        guard allScripts[idx].normalizedPackaging != nextPackaging else {
            if immediateDiskWrite && diskSaveTask != nil {
                persistScripts(immediateDiskWrite: true)
            }
            return true
        }

        var folderChanged = false
        if let fid = candidate.folderID, !validFolderIDs.contains(fid) {
            candidate.folderID = nil
            folderChanged = true
        }
        candidate.updatedAt = DanteScript.nextMonotonicTimestamp(after: candidate.syncTimestamp)
        allScripts[idx] = candidate

        // Fast path (`COR-5`, `PERF-3`): update visible `scripts` and `variantGroupIndex` in place
        // when the script already leads its pinned/unpinned partition and folder didn't change.
        let visibleIdx = scripts.firstIndex(where: { $0.id == scriptID })
        let needsResort: Bool = {
            guard let vIdx = visibleIdx else { return true }
            if vIdx == 0 { return false }
            let prev = scripts[vIdx - 1]
            return prev.isPinned == candidate.isPinned
        }()
        if needsResort || folderChanged {
            allScripts = ScriptLibraryPersistence.sorted(allScripts)
            refreshDerivedVisibleScripts()
        } else if let visibleIdx {
            scripts[visibleIdx] = candidate
            if let groupID = ScriptLanguageVariants.validatedGroupID(candidate.linkedVariantGroupID),
               var bucket = variantGroupIndex[groupID],
               let bucketIdx = bucket.firstIndex(where: { $0.id == candidate.id }) {
                bucket[bucketIdx] = candidate
                variantGroupIndex[groupID] = bucket
            }
        } else {
            refreshDerivedVisibleScripts()
        }

        persistScripts(immediateDiskWrite: immediateDiskWrite || !notifyService)

        if let oldAssetID = previousAssetID, oldAssetID != nextPackaging?.thumbnailAssetID {
            let stillReferenced = ScriptSyncCoordinator.referencedThumbnailIDs(
                in: allScripts,
                includeRecentlyDeleted: true
            ).contains(oldAssetID)
            if !stillReferenced {
                pruneUnreferencedThumbnails(
                    immediatePurgeIDs: [oldAssetID],
                    enqueueCloudDelete: true
                )
            }
        }

        scheduleSync()
        scheduleLANBroadcast()
        return true
    }

    private func pruneUnreferencedThumbnails(
        immediatePurgeIDs: Set<String>,
        enqueueCloudDelete: Bool
    ) {
        let liveKeeping = ScriptSyncCoordinator.referencedThumbnailIDs(
            in: allScripts,
            includeRecentlyDeleted: true
        )
        let unreferencedImmediate = immediatePurgeIDs.subtracting(liveKeeping)
        if enqueueCloudDelete && !unreferencedImmediate.isEmpty {
            syncCoordinator.enqueueCloudThumbnailDeletes(unreferencedImmediate)
        }
        pendingImmediateThumbnailPurges.formUnion(unreferencedImmediate)
        guard thumbnailPruneTask == nil else { return }
        thumbnailPruneTask = Task { @MainActor [weak self] in
            defer { self?.thumbnailPruneTask = nil }
            while let self {
                let keepingNow = ScriptSyncCoordinator.referencedThumbnailIDs(
                    in: self.allScripts,
                    includeRecentlyDeleted: true
                )
                let batchPurges = self.pendingImmediateThumbnailPurges.subtracting(keepingNow)
                self.pendingImmediateThumbnailPurges.removeAll()
                _ = await self.thumbnailStore.pruneUnreferencedAssets(
                    keeping: keepingNow,
                    immediatePurgeIDs: batchPurges
                )
                if self.pendingImmediateThumbnailPurges.isEmpty {
                    break
                }
            }
        }
    }

    /// Final speech may arrive after navigation; never write it into a different or edited page.
    @discardableResult
    func updateDictatedPage(scriptID: UUID, page: Int, replacing expectedPages: [String], with text: String) -> Bool {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }),
              allScripts[idx].pages.indices.contains(page),
              allScripts[idx].pages == expectedPages else { return false }
        guard expectedPages[page] != text else { return true }
        allScripts[idx].pages[page] = text
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        didMutateLocalPages(for: scriptID)
        scheduleSync()
        scheduleLANBroadcast()
        return true
    }

    func updateActiveMetadata(
        title: String? = nil,
        targetWPM: Int? = nil,
        presetID: CreatorPresetID?? = nil,
        localeIdentifier: String?? = nil,
        folderID: UUID?? = nil,
        tags: [String]? = nil
    ) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        var didMutate = false
        if let title {
            if allScripts[idx].title != title {
                allScripts[idx].title = title
                didMutate = true
            }
            if notifyService && TextreamService.shared.activeScriptID == selectedScriptID {
                TextreamService.shared.activeScriptTitle = allScripts[idx].displayTitle
            }
        }
        if let targetWPM {
            let clamped = ScriptMetrics.clampedWPM(targetWPM)
            if allScripts[idx].targetWPM != clamped {
                allScripts[idx].targetWPM = clamped
                didMutate = true
            }
            if notifyService && TextreamService.shared.activeScriptID == selectedScriptID {
                TextreamService.shared.activeTargetWPM = clamped
            }
        }
        if let presetID {
            if allScripts[idx].presetID != presetID {
                allScripts[idx].presetID = presetID
                didMutate = true
            }
        }
        if let localeIdentifier {
            let normalizedLocale: String?
            var localeInputIsValid = true
            if let raw = localeIdentifier {
                if let clean = ScriptLanguageVariants.normalizeLocaleIdentifier(raw) {
                    normalizedLocale = clean
                } else {
                    // Reject invalid non-nil locale strings without wiping an existing valid locale.
                    normalizedLocale = nil
                    localeInputIsValid = false
                }
            } else {
                normalizedLocale = nil
            }
            if localeInputIsValid {
                let collidesWithSibling: Bool = {
                    guard let normalizedLocale,
                          let key = ScriptLanguageVariants.canonicalDeduplicationKey(for: normalizedLocale),
                          let groupID = ScriptLanguageVariants.validatedGroupID(allScripts[idx].linkedVariantGroupID) else {
                        return false
                    }
                    return allScripts.contains {
                        $0.id != selectedScriptID
                            && !$0.isDeleted
                            && ScriptLanguageVariants.validatedGroupID($0.linkedVariantGroupID) == groupID
                            && ScriptLanguageVariants.canonicalDeduplicationKey(for: $0.localeIdentifier) == key
                    }
                }()
                if !collidesWithSibling && allScripts[idx].localeIdentifier != normalizedLocale {
                    allScripts[idx].localeIdentifier = normalizedLocale
                    didMutate = true
                    if notifyService && TextreamService.shared.activeScriptID == selectedScriptID {
                        TextreamService.shared.activeScriptLocaleIdentifier = normalizedLocale
                    }
                }
            }
        }
        if let folderID {
            let resolvedFolder: UUID?
            if let target = folderID, validFolderIDs.contains(target) {
                resolvedFolder = target
            } else {
                resolvedFolder = nil
            }
            if allScripts[idx].folderID != resolvedFolder {
                allScripts[idx].folderID = resolvedFolder
                didMutate = true
            }
        }
        if let tags {
            let normalizedTags = DanteScript.normalizedTags(tags)
            if allScripts[idx].tags != normalizedTags {
                allScripts[idx].tags = normalizedTags
                didMutate = true
            }
        }
        guard didMutate else { return }
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        scheduleSync()
        scheduleLANBroadcast()
    }

    // MARK: - Linked Multi-Language Variants (#43)

    /// Creates (or selects an existing deduplicated) linked language variant on `sourceID`
    /// without altering the user's global `NotchSettings.shared.speechLocale`.
    @discardableResult
    func createLanguageVariant(
        from sourceID: UUID,
        localeIdentifier: String,
        fallbackSourceLocale: String = NotchSettings.shared.speechLocale
    ) -> ScriptVariantCreateOutcome {
        let outcome = ScriptLanguageVariants.createVariant(
            in: &allScripts,
            sourceID: sourceID,
            localeIdentifier: localeIdentifier,
            fallbackSourceLocale: fallbackSourceLocale,
            validFolderIDs: validFolderIDs
        )
        switch outcome {
        case .created(let variant, _):
            refreshDerivedVisibleScripts()
            selectedScriptID = variant.id
            syncActiveScriptToService(variant)
            flushPendingLibrarySave()
            localFileSync.setActiveScript(variant.id)
            scheduleSync()
            scheduleLANBroadcast()
        case .existing(let existing):
            selectScript(existing)
        case .groupLimitReached, .invalidLocale, .sourceNotFound:
            break
        }
        return outcome
    }

    /// Updates a script's per-script locale override with BCP-47 normalization and sibling uniqueness.
    @discardableResult
    func setLocaleIdentifier(_ localeIdentifier: String?, for id: UUID) -> ScriptLocaleUpdateOutcome {
        let outcome = ScriptLanguageVariants.setLocale(localeIdentifier, for: id, in: &allScripts)
        if case .updated(let updated) = outcome {
            refreshDerivedVisibleScripts()
            if notifyService && id == selectedScriptID && TextreamService.shared.activeScriptID == id {
                TextreamService.shared.activeScriptLocaleIdentifier = updated.localeIdentifier
            }
            flushPendingLibrarySave()
            scheduleSync()
            scheduleLANBroadcast()
        }
        return outcome
    }

    /// Detaches a script from its `linkedVariantGroupID` without mutating siblings.
    @discardableResult
    func unlinkLanguageVariant(id: UUID) -> Bool {
        guard ScriptLanguageVariants.unlinkVariant(id: id, in: &allScripts) else { return false }
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        scheduleSync()
        scheduleLANBroadcast()
        return true
    }

    func togglePinForGroup(representativeID: UUID, targetPinned: Bool) {
        guard ScriptLanguageVariants.setPinnedForGroup(
            representativeID: representativeID,
            isPinned: targetPinned,
            in: &allScripts
        ) else { return }
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        scheduleSync()
        scheduleLANBroadcast()
    }

    func moveGroupToFolder(representativeID: UUID, toFolderID folderID: UUID?) {
        guard ScriptLanguageVariants.moveGroupToFolder(
            representativeID: representativeID,
            folderID: folderID,
            validFolderIDs: validFolderIDs,
            in: &allScripts
        ) else { return }
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        scheduleSync()
        scheduleLANBroadcast()
    }

    func moveScript(id: UUID, toFolderID folderID: UUID?) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let validated = folderID.flatMap { validFolderIDs.contains($0) ? $0 : nil }
        guard allScripts[idx].folderID != validated else { return }
        allScripts[idx].folderID = validated
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        scheduleSync()
        scheduleLANBroadcast()
    }

    func updateTags(id: UUID, tags: [String]) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let normalized = DanteScript.normalizedTags(tags)
        guard allScripts[idx].tags != normalized else { return }
        allScripts[idx].tags = normalized
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        scheduleSync()
        scheduleLANBroadcast()
    }

    func renameScript(id: UUID, to newTitle: String) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id }) else { return }
        allScripts[idx].title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if notifyService, id == selectedScriptID, TextreamService.shared.activeScriptID == id {
            TextreamService.shared.activeScriptTitle = allScripts[idx].displayTitle
        }
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        scheduleSync()
        scheduleLANBroadcast()
    }

    func togglePin(id: UUID) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id }) else { return }
        allScripts[idx].isPinned.toggle()
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        scheduleSync()
        scheduleLANBroadcast()
    }

    @discardableResult
    func duplicateScript(id: UUID) -> DanteScript? {
        guard let existing = scripts.first(where: { $0.id == id }) else { return nil }
        let copy = ScriptLanguageVariants.makeDuplicate(of: existing, validFolderIDs: validFolderIDs)
        allScripts.insert(copy, at: 0)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        selectedScriptID = copy.id
        syncActiveScriptToService(copy)
        flushPendingLibrarySave()
        localFileSync.setActiveScript(copy.id)
        scheduleSync()
        scheduleLANBroadcast()
        return copy
    }

    func deleteScript(id: UUID) {
        thumbnailAttachGenerationByScriptID[id, default: 0] &+= 1
        guard let deletedSnapshot = ScriptTrashOperations.softDelete(id: id, in: &allScripts) else {
            return
        }
        if let displayFileName = localFileSync.linkedFileDisplayName(for: id) {
            deletedLinkedFileHints[id] = displayFileName
            Self.saveDeletedLinkedFileHints(deletedLinkedFileHints, alongside: persistence.fileURL)
        }
        refreshDerivedVisibleScripts()
        if selectedScriptID == id,
           let next = ScriptLanguageVariants.nextSelectionAfterDeleting(
            deletedScript: deletedSnapshot,
            remainingVisible: scripts
           ) {
            selectedScriptID = next.id
            syncActiveScriptToService(next)
        }
        flushPendingLibrarySave()
        localFileSync.cancelPendingWriteBack(for: id)
        if localFileSync.isLinked(id) {
            Task { @MainActor [weak self] in
                await self?.localFileSync.unlinkScript(id, flushPendingWrite: false)
                if let activeID = self?.selectedScriptID {
                    self?.localFileSync.setActiveScript(activeID)
                }
            }
        } else {
            localFileSync.setActiveScript(selectedScriptID)
        }
        scheduleSync()
        scheduleLANBroadcast()
    }

    @discardableResult
    func restoreScript(id: UUID) -> ScriptRestoreOutcome {
        let linkedHint = deletedLinkedFileHints[id]
        let outcome = ScriptTrashOperations.restore(
            id: id,
            in: &allScripts,
            validFolderIDs: validFolderIDs,
            fallbackLocale: NotchSettings.shared.speechLocale,
            linkedFileHint: linkedHint
        )
        guard let restored = outcome.restoredScript else { return outcome }
        if deletedLinkedFileHints.removeValue(forKey: id) != nil {
            Self.saveDeletedLinkedFileHints(deletedLinkedFileHints, alongside: persistence.fileURL)
        }
        refreshDerivedVisibleScripts()
        selectedScriptID = restored.id
        syncActiveScriptToService(restored)
        flushPendingLibrarySave()
        localFileSync.setActiveScript(restored.id)
        scheduleSync()
        scheduleLANBroadcast()
        return outcome
    }

    func permanentlyDeleteScript(id: UUID) {
        thumbnailAttachGenerationByScriptID[id, default: 0] &+= 1
        let purgedAssetID = allScripts
            .first(where: { $0.id == id && !$0.isPermanentlyDeleted })?
            .normalizedPackaging?.thumbnailAssetID
        let purged = ScriptTrashOperations.permanentlyDelete(ids: [id], in: &allScripts)
        guard !purged.isEmpty else { return }
        if deletedLinkedFileHints.removeValue(forKey: id) != nil {
            Self.saveDeletedLinkedFileHints(deletedLinkedFileHints, alongside: persistence.fileURL)
        }
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        if let purgedAssetID {
            pruneUnreferencedThumbnails(
                immediatePurgeIDs: [purgedAssetID],
                enqueueCloudDelete: true
            )
        }
        if notifyService || rehearsalDirectoryURL != nil {
            RehearsalSessionStore.purgeInBackground(
                scriptIDs: purged,
                directoryURL: rehearsalDirectoryURL
            )
        }
        scheduleSync()
        scheduleLANBroadcast()
    }

    func emptyRecentlyDeleted() {
        let ids = Set(recentlyDeletedScripts.map(\.id))
        guard !ids.isEmpty else { return }
        for id in ids {
            thumbnailAttachGenerationByScriptID[id, default: 0] &+= 1
        }
        let candidateAssets = Set(allScripts.compactMap { script -> String? in
            guard ids.contains(script.id), !script.isPermanentlyDeleted else { return nil }
            return script.normalizedPackaging?.thumbnailAssetID
        })
        let purged = ScriptTrashOperations.permanentlyDelete(ids: ids, in: &allScripts)
        guard !purged.isEmpty else { return }
        var hintsChanged = false
        for id in purged {
            if deletedLinkedFileHints.removeValue(forKey: id) != nil {
                hintsChanged = true
            }
        }
        if hintsChanged {
            Self.saveDeletedLinkedFileHints(deletedLinkedFileHints, alongside: persistence.fileURL)
        }
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        if !candidateAssets.isEmpty {
            pruneUnreferencedThumbnails(
                immediatePurgeIDs: candidateAssets,
                enqueueCloudDelete: true
            )
        }
        if notifyService || rehearsalDirectoryURL != nil {
            RehearsalSessionStore.purgeInBackground(
                scriptIDs: purged,
                directoryURL: rehearsalDirectoryURL
            )
        }
        scheduleSync()
        scheduleLANBroadcast()
    }

    // MARK: - Local File Sync Internal Bridge Helpers

    func flushPendingLibrarySave() {
        persistScripts(immediateDiskWrite: true)
    }

    private func didMutateLocalPages(for scriptID: UUID) {
        localFileSync.notifyLocalEdit(scriptID: scriptID)
    }

    /// Targeted external linked-file update: replaces ONLY `pages`, `pageTitles`, and monotonic
    /// `updatedAt`, preserving `presetID`, `targetWPM`, `title`, `folderID`, `tags`, `isPinned`,
    /// `localeIdentifier`, and `speakerVoiceAssignments` verbatim (AC-1).
    func applyExternalLinkedFileUpdateInternal(
        scriptID: UUID,
        pages: [String],
        pageTitles: [String]?
    ) {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }) else {
            return
        }
        let normalized = pages.isEmpty ? [""] : pages
        let nextTitles = pageTitles ?? allScripts[idx].pageTitles
        guard allScripts[idx].pages != normalized || allScripts[idx].pageTitles != nextTitles else {
            return
        }
        allScripts[idx].pages = normalized
        allScripts[idx].pageTitles = nextTitles
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        let updated = allScripts[idx]
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        flushPendingLibrarySave()
        if scriptID == selectedScriptID {
            if notifyService,
               TextreamService.shared.currentFileURL == nil,
               !TextreamService.shared.directorIsReading,
               !TextreamService.shared.isPrompterActive,
               TextreamService.shared.activeScriptID == updated.id {
                syncActiveScriptToService(updated)
            }
            remoteReloadRevision &+= 1
            onActiveScriptUpdatedRemotely?(updated)
        }
        scheduleSync()
        scheduleLANBroadcast()
    }
}

extension NotchSettings {
    func apply(
        preset: CreatorPreset,
        preserveClassicFallback: Bool = false,
        preserveScreenSharePreference: Bool = false
    ) {
        if preserveClassicFallback {
            listeningMode = .classic
        } else {
            listeningMode = preset.prefersWordTracking ? .wordTracking : .classic
        }
        scrollSpeed = preset.recommendedScrollWordsPerSecond(forBaseline: calibratedBaselineWPM)
        fontSizePreset = preset.prefersLargeFont ? .lg : .sm
        readingPosition = preset.prefersNearCamera ? .nearTop : .centered
        showParagraphDividers = preset.prefersParagraphDividers
        if !preserveScreenSharePreference {
            hideFromScreenShare = preset.prefersHideFromScreenShare
        }
        keepScreenAwake = preset.prefersKeepScreenAwake
        autoNextPage = preset.prefersAutoNextPage
        showElapsedTime = true
        cueBrightness = preset.prefersBrightCues ? .bright : .medium
        if preset.id == .keynoteLive {
            overlayMode = .pinned
        }
    }
}
