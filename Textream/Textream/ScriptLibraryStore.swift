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
    private(set) var scripts: [DanteScript] = []
    private(set) var syncStatus: ScriptSyncStatus = .idle(lastSynced: nil)
    private(set) var lastLANSyncAt: Date?
    private(set) var remoteReloadRevision: Int = 0
    var selectedScriptID: UUID
    var searchQuery: String = ""
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var lanBroadcastTask: Task<Void, Never>?
    @ObservationIgnored private var lastCloudSyncAttemptAt: Date?

    init(
        persistence: ScriptLibraryPersistence = ScriptLibraryPersistence(),
        syncCoordinator: ScriptSyncCoordinator? = nil,
        notifyService: Bool = true
    ) {
        self.persistence = persistence
        self.notifyService = notifyService
        let coordinator = syncCoordinator ?? ScriptSyncCoordinator.makeDefault()
        self.syncCoordinator = coordinator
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

    private func syncActiveScriptToService(_ script: DanteScript) {
        guard notifyService else { return }
        TextreamService.shared.activeScriptID = script.id
        TextreamService.shared.activeTargetWPM = script.targetWPM
        TextreamService.shared.activeScriptTitle = script.displayTitle
    }

    var filteredScripts: [DanteScript] {
        ScriptLibraryPersistence.filtered(scripts, query: searchQuery)
    }

    var activeScript: DanteScript? {
        scripts.first { $0.id == selectedScriptID }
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
        lastCloudSyncAttemptAt = Date()
        let merged = await syncCoordinator.synchronize(
            snapshotProvider: { [weak self] in self?.allScripts ?? [] },
            enabled: NotchSettings.shared.iCloudSyncEnabled
        )
        let didChange = applyMergedScripts(
            merged,
            hardDeletedIDs: syncCoordinator.lastHardDeletedIDs,
            enforceLANBounds: false,
            triggerCloudSync: false,
            notifyLANPeers: true
        )
        if didChange && merged != allScripts {
            // Live edits arrived while CloudKit was in flight — follow up once.
            scheduleSync()
        }
    }

    func handleRemoteCloudKitNotification() async {
        guard NotchSettings.shared.iCloudSyncEnabled else { return }
        lastCloudSyncAttemptAt = Date()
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
               TextreamService.shared.activeScriptID == active.id {
                syncActiveScriptToService(active)
            }
            if previousActive?.pages != active.pages
                || previousActive?.title != active.title
                || previousActive?.targetWPM != active.targetWPM {
                remoteReloadRevision &+= 1
            }
        } else if let first = visible.first {
            selectedScriptID = first.id
            if notifyService,
               TextreamService.shared.currentFileURL == nil,
               !TextreamService.shared.directorIsReading,
               TextreamService.shared.activeScriptID == previousSelectedID {
                syncActiveScriptToService(first)
            }
            remoteReloadRevision &+= 1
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

    // MARK: - Local Mutations

    @discardableResult
    func createScript(
        title: String = "Untitled Script",
        pages: [String] = [""],
        presetID: CreatorPresetID? = nil
    ) -> DanteScript {
        let preset = presetID.map { CreatorPreset.preset(for: $0) }
        let script = DanteScript(
            title: title,
            pages: pages,
            presetID: presetID,
            targetWPM: preset?.targetWPM ?? ScriptMetrics.defaultWPM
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

    func selectScript(_ script: DanteScript) {
        selectedScriptID = script.id
        syncActiveScriptToService(script)
    }

    func updateActivePages(_ pages: [String]) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        let normalized = pages.isEmpty ? [""] : pages
        guard allScripts[idx].pages != normalized else { return }
        allScripts[idx].pages = normalized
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
        localeIdentifier: String?? = nil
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
        let copy = DanteScript(
            title: "\(existing.displayTitle) Copy",
            pages: existing.pages,
            presetID: existing.presetID,
            targetWPM: existing.targetWPM,
            isPinned: false,
            folderID: existing.folderID,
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
        scrollSpeed = preset.recommendedScrollWordsPerSecond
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
