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
    private let notifyService: Bool
    private var allScripts: [DanteScript] = []
    private var allFolders: [DanteFolder] = []
    private(set) var scripts: [DanteScript] = []
    private(set) var folders: [DanteFolder] = []
    private(set) var syncStatus: ScriptSyncStatus = .idle(lastSynced: nil)
    private(set) var lastLANSyncAt: Date?
    private(set) var remoteReloadRevision: Int = 0
    var selectedScriptID: UUID
    var searchQuery: String = ""
    var selectedFolderFilter: ScriptFolderFilter = .all
    var selectedTagFilter: String? = nil

    /// Notifies `ContentView` if the active script's pages or pageTitles changed via remote CloudKit sync.
    @ObservationIgnored var onActiveScriptUpdatedRemotely: ((DanteScript) -> Void)?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored private var needsFollowUpSync = false
    @ObservationIgnored private var lanBroadcastTask: Task<Void, Never>?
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
        iCloudSyncEnabledProvider: (() -> Bool)? = nil
    ) {
        self.persistence = persistence
        self.notifyService = notifyService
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
        let coordinator = syncCoordinator ?? ScriptSyncCoordinator.makeDefault()
        self.syncCoordinator = coordinator

        let loadedFolders = persistence.loadFolders()
        self.allFolders = loadedFolders
        self.folders = loadedFolders.filter { !$0.isDeleted }

        var loaded = persistence.load()
        let activeLoaded = loaded.filter { !$0.isDeleted }
        if activeLoaded.isEmpty {
            let welcome = DanteScript.welcomeScript(forMac: true)
            loaded.append(welcome)
            loaded = ScriptLibraryPersistence.sorted(loaded)
            persistence.save(loaded)
        }
        let visible = loaded.filter { !$0.isDeleted }
        self.allScripts = loaded
        self.scripts = visible
        self.selectedScriptID = visible[0].id
        syncActiveScriptToService(visible[0])

        coordinator.onStatusChange = { [weak self] status in
            self?.syncStatus = status
        }
    }

    var validFolderIDs: Set<UUID> {
        Set(folders.map(\.id))
    }

    var availableTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for script in scripts {
            for tag in script.tags {
                let key = tag.lowercased()
                if seen.insert(key).inserted {
                    result.append(tag)
                }
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func syncActiveScriptToService(_ script: DanteScript) {
        guard notifyService else { return }
        TextreamService.shared.activeScriptID = script.id
        TextreamService.shared.activeTargetWPM = script.targetWPM
        TextreamService.shared.activeScriptTitle = script.displayTitle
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
        let validIDs = validFolderIDs
        switch filter {
        case .all:
            return scripts.count
        case .unfiled:
            return scripts.filter { script in
                guard let fid = script.folderID else { return true }
                return !validIDs.contains(fid)
            }.count
        case .folder(let folderID):
            return scripts.filter { $0.folderID == folderID }.count
        }
    }

    var allScriptsSnapshot: [DanteScript] {
        allScripts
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
                localScripts: allScripts,
                localFolders: allFolders,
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
            if (localFolderEdited || (scriptsChanged && merged.scripts != allScripts))
                && syncEnabled {
                needsFollowUpSync = true
            }
        } while needsFollowUpSync
    }

    func handleRemoteCloudKitNotification() async {
        guard iCloudSyncEnabledProvider() else { return }
        lastCloudSyncAttemptAt = Date()
        let localPace = paceCalibrationPreferenceProvider()
        if let syncedPace = await paceCalibrationSyncCoordinator.pullRemote(
            local: localPace,
            enabled: true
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
    }

    func handleCloudAccountChanged() async {
        await paceCalibrationSyncCoordinator.handleAccountChanged()
        await syncCoordinator.handleAccountChanged()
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
        persistence.saveFolders(allFolders)
        scheduleSync()
        return folder
    }

    func renameFolder(id: UUID, to newName: String) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        allFolders[idx].name = trimmed
        allFolders[idx].updatedAt = Date()
        allFolders = ScriptLibraryPersistence.sortedFolders(allFolders)
        folders = allFolders.filter { !$0.isDeleted }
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
        allFolders[idx].updatedAt = Date()
        allFolders = ScriptLibraryPersistence.sortedFolders(allFolders)
        folders = allFolders.filter { !$0.isDeleted }
        persistence.saveFolders(allFolders)
        scheduleSync()
    }

    /// Soft-deletes ONLY the `DanteFolder` tombstone. Member scripts are intentionally NOT mutated
    /// or bumped in `updatedAt` so offline script edits on other devices are never clobbered via LWW;
    /// scripts referencing a deleted folder resolve cleanly as Unfiled everywhere.
    func deleteFolder(id: UUID) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let now = Date()
        allFolders[idx].deletedAt = now
        allFolders[idx].updatedAt = now
        folders = allFolders.filter { !$0.isDeleted }
        if selectedFolderFilter == .folder(id) {
            selectedFolderFilter = .all
        }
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
        let incomingByID = Dictionary(uniqueKeysWithValues: incoming.map { ($0.id, $0) })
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

        allScripts = nextAll
        scripts = visible

        if let active = visible.first(where: { $0.id == selectedScriptID }) {
            if notifyService,
               TextreamService.shared.currentFileURL == nil,
               !TextreamService.shared.directorIsReading,
               !TextreamService.shared.isPrompterActive,
               TextreamService.shared.activeScriptID == active.id {
                syncActiveScriptToService(active)
            }
            if previousActive?.pages != active.pages
                || previousActive?.pageTitles != active.pageTitles
                || previousActive?.title != active.title
                || previousActive?.targetWPM != active.targetWPM {
                remoteReloadRevision &+= 1
                onActiveScriptUpdatedRemotely?(active)
            }
        } else if let first = visible.first {
            selectedScriptID = first.id
            if notifyService,
               TextreamService.shared.currentFileURL == nil,
               !TextreamService.shared.directorIsReading,
               !TextreamService.shared.isPrompterActive,
               TextreamService.shared.activeScriptID == previousSelectedID {
                syncActiveScriptToService(first)
            }
            remoteReloadRevision &+= 1
            onActiveScriptUpdatedRemotely?(first)
        }

        persistence.save(allScripts)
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
        pageTitles: [String] = []
    ) -> DanteScript {
        let resolvedWPM = ScriptMetrics.clampedWPM(
            targetWPM ?? CreatorPreset.effectiveTargetWPM(for: presetID, baseline: baselineWPMProvider())
        )
        let resolvedFolderID: UUID?
        if let folderID {
            resolvedFolderID = validFolderIDs.contains(folderID) ? folderID : nil
        } else if case .folder(let activeFolderID) = selectedFolderFilter,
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
        scripts = allScripts.filter { !$0.isDeleted }
        selectedScriptID = script.id
        syncActiveScriptToService(script)
        persistence.save(allScripts)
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
            scripts = allScripts.filter { !$0.isDeleted }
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
        selectedScriptID = script.id
        syncActiveScriptToService(script)
    }

    func updateActivePages(_ pages: [String], pageTitles: [String]? = nil) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        let normalized = pages.isEmpty ? [""] : pages
        let nextTitles = pageTitles ?? allScripts[idx].pageTitles
        guard allScripts[idx].pages != normalized || allScripts[idx].pageTitles != nextTitles else { return }
        allScripts[idx].pages = normalized
        allScripts[idx].pageTitles = nextTitles
        // Lazily clear orphan folderID on a legitimate edit
        if let fid = allScripts[idx].folderID, !validFolderIDs.contains(fid) {
            allScripts[idx].folderID = nil
        }
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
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
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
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
        if let title {
            allScripts[idx].title = title
            if notifyService && TextreamService.shared.activeScriptID == selectedScriptID {
                TextreamService.shared.activeScriptTitle = allScripts[idx].displayTitle
            }
        }
        if let targetWPM {
            let clamped = ScriptMetrics.clampedWPM(targetWPM)
            allScripts[idx].targetWPM = clamped
            if notifyService && TextreamService.shared.activeScriptID == selectedScriptID {
                TextreamService.shared.activeTargetWPM = clamped
            }
        }
        if let presetID {
            allScripts[idx].presetID = presetID
        }
        if let localeIdentifier {
            allScripts[idx].localeIdentifier = localeIdentifier
        }
        if let folderID {
            if let target = folderID, validFolderIDs.contains(target) {
                allScripts[idx].folderID = target
            } else {
                allScripts[idx].folderID = nil
            }
        }
        if let tags {
            allScripts[idx].tags = DanteScript.normalizedTags(tags)
        }
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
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
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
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
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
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
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
    }

    func togglePin(id: UUID) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id }) else { return }
        allScripts[idx].isPinned.toggle()
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
    }

    @discardableResult
    func duplicateScript(id: UUID) -> DanteScript? {
        guard let existing = scripts.first(where: { $0.id == id }) else { return nil }
        let validFolder = existing.folderID.flatMap { validFolderIDs.contains($0) ? $0 : nil }
        let copy = DanteScript(
            title: "\(existing.displayTitle) Copy",
            pages: existing.pages,
            presetID: existing.presetID,
            targetWPM: existing.targetWPM,
            isPinned: false,
            folderID: validFolder,
            tags: existing.tags,
            pageTitles: existing.pageTitles,
            localeIdentifier: existing.localeIdentifier,
            speakerVoiceAssignments: existing.speakerVoiceAssignments
        )
        allScripts.insert(copy, at: 0)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        selectedScriptID = copy.id
        syncActiveScriptToService(copy)
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
        return copy
    }

    func deleteScript(id: UUID) {
        guard scripts.count > 1 else { return }
        guard let idx = allScripts.firstIndex(where: { $0.id == id }) else { return }
        let now = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts[idx].deletedAt = now
        allScripts[idx].updatedAt = now
        scripts = allScripts.filter { !$0.isDeleted }
        if selectedScriptID == id, let first = scripts.first {
            selectedScriptID = first.id
            syncActiveScriptToService(first)
        }
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
    }
}

extension NotchSettings {
    func apply(preset: CreatorPreset) {
        listeningMode = preset.prefersWordTracking ? .wordTracking : .classic
        scrollSpeed = preset.recommendedScrollWordsPerSecond(forBaseline: calibratedBaselineWPM)
        fontSizePreset = preset.prefersLargeFont ? .lg : .sm
        readingPosition = preset.prefersNearCamera ? .nearTop : .centered
        showParagraphDividers = preset.prefersParagraphDividers
        hideFromScreenShare = preset.prefersHideFromScreenShare
        keepScreenAwake = preset.prefersKeepScreenAwake
        autoNextPage = preset.prefersAutoNextPage
        showElapsedTime = true
        cueBrightness = preset.prefersBrightCues ? .bright : .medium
        if preset.id == .keynoteLive {
            overlayMode = .pinned
        }
    }
}
