import Foundation
import Observation
import Speech
import UIKit

struct SyncSummary: Equatable, Sendable {
    let icon: String
    let shortLabel: String
    let accessibilityLabel: String
    let isActive: Bool
    let isError: Bool
}

@Observable
@MainActor
final class AppModel {
    private enum Key {
        static let script = "ios.script"
        static let scriptLibrary = "ios.scriptLibrary"
        static let selectedScriptID = "ios.selectedScriptID"
        static let currentPageIndex = "ios.currentPageIndex"
        static let hasCompletedOnboarding = "ios.hasCompletedOnboarding"
        static let sessionMode = "ios.sessionMode"
        static let cameraEnabled = "ios.cameraEnabled"
        static let followMode = "ios.followMode"
        static let mirrorEnabled = "ios.mirrorEnabled"
        static let mirrorAxis = "ios.mirrorAxis"
        static let readingPosition = "ios.readingPosition"
        static let scrollSpeed = "ios.scrollSpeed"
        static let fontFamily = "ios.fontFamily"
        static let fontSize = "ios.fontSize"
        static let textColor = "ios.textColor"
        static let cueColor = "ios.cueColor"
        static let cueBrightness = "ios.cueBrightness"
        static let overlayOpacity = "ios.overlayOpacity"
        static let speechLocale = "ios.speechLocale"
        static let appAppearance = "ios.appAppearance"
        static let iCloudSyncEnabled = "ios.iCloudSyncEnabled"
        static let preRollCountdown = "ios.preRollCountdown"
        static let preRollAudioCueEnabled = "ios.preRollAudioCueEnabled"
        static let lanSyncEnabled = "ios.lanSyncEnabled"
        static let captureResolution = "ios.captureResolution"
        static let captureFrameRate = "ios.captureFrameRate"
        static let preferredAudioInputUID = "ios.preferredAudioInputUID"
        static let showSocialSafeZones = "ios.showSocialSafeZones"
        static let showRuleOfThirdsGrid = "ios.showRuleOfThirdsGrid"
        static let smartTextFit = "ios.smartTextFit"
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let filePersistence: ScriptLibraryPersistence?
    @ObservationIgnored private let syncCoordinator: ScriptSyncCoordinator
    @ObservationIgnored private let lanSyncBridge: any LANScriptSyncBridge
    @ObservationIgnored private var allScripts: [DanteScript]
    @ObservationIgnored private var isSynchronizingLibrary = false
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var lanSyncTask: Task<Void, Never>?
    @ObservationIgnored private var diskSaveTask: Task<Void, Never>?
    @ObservationIgnored private var lastCloudSyncAttemptAt: Date?

    let studioRemoteClient = StudioRemoteClient()
    private(set) var scripts: [DanteScript]
    private(set) var syncStatus: ScriptSyncStatus = .idle(lastSynced: nil)
    private(set) var lastLANSyncAt: Date?
    private(set) var isSyncingLAN = false
    private(set) var lastLANSyncError: String?
    var selectedScriptID: UUID
    /// Active page index within `activeScript?.pages` so editing on iOS never truncates
    /// Mac-synced multi-page scripts (`#96` prerequisite).
    var currentPageIndex: Int = 0 {
        didSet {
            defaults.set(currentPageIndex, forKey: Key.currentPageIndex)
        }
    }

    var script: String {
        didSet {
            defaults.set(script, forKey: Key.script)
            if !isSynchronizingLibrary {
                syncScriptTextToActiveLibraryEntry(script)
            }
        }
    }
    var sessionMode: SessionMode { didSet { defaults.set(sessionMode.rawValue, forKey: Key.sessionMode) } }
    var cameraEnabled: Bool { didSet { defaults.set(cameraEnabled, forKey: Key.cameraEnabled) } }
    var followMode: FollowMode { didSet { defaults.set(followMode.rawValue, forKey: Key.followMode) } }
    var mirrorEnabled: Bool { didSet { defaults.set(mirrorEnabled, forKey: Key.mirrorEnabled) } }
    var mirrorAxis: PromptMirrorAxis { didSet { defaults.set(mirrorAxis.rawValue, forKey: Key.mirrorAxis) } }
    var readingPosition: PromptReadingPosition {
        didSet { defaults.set(readingPosition.rawValue, forKey: Key.readingPosition) }
    }
    var scrollSpeed: Double { didSet { defaults.set(scrollSpeed, forKey: Key.scrollSpeed) } }
    var fontFamily: PromptFontFamily { didSet { defaults.set(fontFamily.rawValue, forKey: Key.fontFamily) } }
    var fontSize: PromptFontSize { didSet { defaults.set(fontSize.rawValue, forKey: Key.fontSize) } }
    var textColor: PromptColorPreset { didSet { defaults.set(textColor.rawValue, forKey: Key.textColor) } }
    var cueColor: PromptColorPreset { didSet { defaults.set(cueColor.rawValue, forKey: Key.cueColor) } }
    var cueBrightness: CueBrightness { didSet { defaults.set(cueBrightness.rawValue, forKey: Key.cueBrightness) } }
    var overlayOpacity: Double { didSet { defaults.set(overlayOpacity, forKey: Key.overlayOpacity) } }
    var speechLocaleIdentifier: String { didSet { defaults.set(speechLocaleIdentifier, forKey: Key.speechLocale) } }
    var appAppearance: AppAppearance {
        didSet { defaults.set(appAppearance.rawValue, forKey: Key.appAppearance) }
    }
    var captureResolution: CaptureResolution {
        didSet { defaults.set(captureResolution.rawValue, forKey: Key.captureResolution) }
    }
    var captureFrameRate: CaptureFrameRate {
        didSet { defaults.set(captureFrameRate.rawValue, forKey: Key.captureFrameRate) }
    }
    /// Local-only AVAudioSession port UID. Never synced to CloudKit or displayed in UI.
    var preferredAudioInputUID: String? {
        didSet {
            if let preferredAudioInputUID, !preferredAudioInputUID.isEmpty {
                defaults.set(preferredAudioInputUID, forKey: Key.preferredAudioInputUID)
            } else {
                defaults.removeObject(forKey: Key.preferredAudioInputUID)
            }
        }
    }
    var showSocialSafeZones: Bool {
        didSet { defaults.set(showSocialSafeZones, forKey: Key.showSocialSafeZones) }
    }
    var showRuleOfThirdsGrid: Bool {
        didSet { defaults.set(showRuleOfThirdsGrid, forKey: Key.showRuleOfThirdsGrid) }
    }
    var smartTextFit: SmartTextFitConfiguration {
        didSet {
            if let encoded = try? JSONEncoder().encode(smartTextFit) {
                defaults.set(encoded, forKey: Key.smartTextFit)
            }
        }
    }
    var iCloudSyncEnabled: Bool {
        didSet {
            defaults.set(iCloudSyncEnabled, forKey: Key.iCloudSyncEnabled)
            syncCoordinator.setEnabled(iCloudSyncEnabled)
            if iCloudSyncEnabled && !CloudKitScriptSyncTransport.isPreviewOrTestEnvironment() {
                Task { @MainActor [weak self] in
                    await self?.startCloudSyncOnLaunch()
                }
            }
        }
    }
    var lanSyncEnabled: Bool {
        didSet {
            defaults.set(lanSyncEnabled, forKey: Key.lanSyncEnabled)
            if lanSyncEnabled && lanSyncBridge.isLANSyncReady {
                scheduleLANSync(delayMilliseconds: 150)
            }
        }
    }
    var preRollCountdown: PreRollCountdownDuration {
        didSet { defaults.set(preRollCountdown.rawValue, forKey: Key.preRollCountdown) }
    }
    var preRollAudioCueEnabled: Bool {
        didSet { defaults.set(preRollAudioCueEnabled, forKey: Key.preRollAudioCueEnabled) }
    }
    var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Key.hasCompletedOnboarding) }
    }
    var isShowingSession = false
    var isShowingSettings = false
    var isShowingLibrary = false
    var isShowingOnboarding = false
    var isShowingQuickComposer = false
    var isShowingStudioRemote = false
    var isShowingRehearsalStudio = false
    var isShowingPronunciationEditor = false
    var isShowingVoiceoverStudio = false

    init(
        defaults: UserDefaults = .standard,
        filePersistence: ScriptLibraryPersistence? = nil,
        syncCoordinator: ScriptSyncCoordinator? = nil,
        lanSyncBridge: (any LANScriptSyncBridge)? = nil
    ) {
        self.defaults = defaults
        let resolvedPersistence: ScriptLibraryPersistence? =
            filePersistence ?? (defaults === UserDefaults.standard ? ScriptLibraryPersistence() : nil)
        self.filePersistence = resolvedPersistence
        let coordinator = syncCoordinator ?? ScriptSyncCoordinator.makeDefault()
        self.syncCoordinator = coordinator
        self.lanSyncBridge = lanSyncBridge ?? self.studioRemoteClient

        let hasPersistedLibrary = defaults.data(forKey: Key.scriptLibrary) != nil
            || (resolvedPersistence?.load().isEmpty == false)
        let loadedAll = Self.loadInitialScripts(
            defaults: defaults,
            filePersistence: resolvedPersistence
        )
        var visible = loadedAll.filter { !$0.isDeleted }
        var normalizedAll = loadedAll
        if visible.isEmpty {
            let welcome = DanteScript.welcomeScript(forMac: false)
            normalizedAll.append(welcome)
            normalizedAll = ScriptLibraryPersistence.sorted(normalizedAll)
            visible = normalizedAll.filter { !$0.isDeleted }
        }
        self.allScripts = normalizedAll
        self.scripts = visible

        let savedSelection = defaults.string(forKey: Key.selectedScriptID).flatMap(UUID.init(uuidString:))
        let initialSelected = visible.first(where: { $0.id == savedSelection }) ?? visible[0]
        self.selectedScriptID = initialSelected.id

        let savedPageIndex = defaults.integer(forKey: Key.currentPageIndex)
        let clampedPageIndex = max(0, min(savedPageIndex, max(0, initialSelected.pages.count - 1)))
        self.currentPageIndex = clampedPageIndex

        if hasPersistedLibrary, !initialSelected.pages.isEmpty {
            script = initialSelected.pages[clampedPageIndex]
        } else if let explicitSavedScript = defaults.string(forKey: Key.script) {
            script = explicitSavedScript
        } else {
            script = initialSelected.pages.first ?? Self.sampleScript
        }

        let restoredSessionMode = SessionMode(
            rawValue: defaults.string(forKey: Key.sessionMode) ?? ""
        ) ?? .read
        sessionMode = restoredSessionMode
        cameraEnabled = restoredSessionMode == .record
            || (defaults.object(forKey: Key.cameraEnabled) as? Bool ?? false)
        followMode = FollowMode(rawValue: defaults.string(forKey: Key.followMode) ?? "") ?? .wordTracking
        mirrorEnabled = defaults.object(forKey: Key.mirrorEnabled) as? Bool ?? false
        mirrorAxis = PromptMirrorAxis(
            rawValue: defaults.string(forKey: Key.mirrorAxis) ?? ""
        ) ?? .horizontal
        readingPosition = PromptReadingPosition(
            rawValue: defaults.string(forKey: Key.readingPosition) ?? ""
        ) ?? .nearCamera
        let savedSpeed = defaults.double(forKey: Key.scrollSpeed)
        scrollSpeed = savedSpeed > 0 ? savedSpeed : 3
        fontFamily = PromptFontFamily(rawValue: defaults.string(forKey: Key.fontFamily) ?? "") ?? .sans
        fontSize = PromptFontSize(rawValue: defaults.string(forKey: Key.fontSize) ?? "") ?? .lg
        textColor = PromptColorPreset(rawValue: defaults.string(forKey: Key.textColor) ?? "") ?? .white
        cueColor = PromptColorPreset(rawValue: defaults.string(forKey: Key.cueColor) ?? "") ?? .white
        cueBrightness = CueBrightness(rawValue: defaults.string(forKey: Key.cueBrightness) ?? "") ?? .dim
        let savedOpacity = defaults.double(forKey: Key.overlayOpacity)
        overlayOpacity = savedOpacity > 0 ? savedOpacity : 0.52
        appAppearance = AppAppearance(rawValue: defaults.string(forKey: Key.appAppearance) ?? "") ?? .system
        captureResolution = CaptureResolution(
            rawValue: defaults.string(forKey: Key.captureResolution) ?? ""
        ) ?? .hd1080
        captureFrameRate = CaptureFrameRate(
            rawValue: defaults.integer(forKey: Key.captureFrameRate)
        ) ?? .fps30
        if let savedAudioUID = defaults.string(forKey: Key.preferredAudioInputUID),
           !savedAudioUID.isEmpty {
            preferredAudioInputUID = savedAudioUID
        } else {
            preferredAudioInputUID = nil
        }
        showSocialSafeZones = defaults.object(forKey: Key.showSocialSafeZones) as? Bool ?? false
        showRuleOfThirdsGrid = defaults.object(forKey: Key.showRuleOfThirdsGrid) as? Bool ?? false
        if let savedFitData = defaults.data(forKey: Key.smartTextFit),
           let decodedFit = try? JSONDecoder().decode(SmartTextFitConfiguration.self, from: savedFitData) {
            smartTextFit = decodedFit
        } else {
            smartTextFit = .defaultForIOS(isTablet: UIDevice.current.userInterfaceIdiom == .pad)
        }
        iCloudSyncEnabled = defaults.object(forKey: Key.iCloudSyncEnabled) as? Bool ?? true
        lanSyncEnabled = defaults.object(forKey: Key.lanSyncEnabled) as? Bool ?? true
        preRollCountdown = PreRollCountdownDuration(
            seconds: defaults.integer(forKey: Key.preRollCountdown)
        )
        preRollAudioCueEnabled = defaults.object(forKey: Key.preRollAudioCueEnabled) as? Bool ?? true
        hasCompletedOnboarding = defaults.bool(forKey: Key.hasCompletedOnboarding)
        if let savedLocale = defaults.string(forKey: Key.speechLocale), !savedLocale.isEmpty {
            speechLocaleIdentifier = savedLocale
        } else {
            // Asking Speech for every supported locale can synchronously load
            // linguistic assets. Keep cold launch lightweight; Settings loads
            // the full list only when the user opens it.
            // en-US is guaranteed by Speech on supported iOS devices and is a
            // valid Picker tag until Settings lazily resolves a closer locale.
            speechLocaleIdentifier = "en-US"
            defaults.set(speechLocaleIdentifier, forKey: Key.speechLocale)
        }
        coordinator.onStatusChange = { [weak self] status in
            self?.syncStatus = status
        }

        studioRemoteClient.onLANSyncBecameAvailable = { [weak self] in
            guard let self, self.lanSyncEnabled else { return }
            Task { @MainActor [weak self] in
                await self?.syncScripts()
            }
        }
        studioRemoteClient.onRemoteLibraryChanged = { [weak self] in
            guard let self, self.lanSyncEnabled else { return }
            self.scheduleLANSync(delayMilliseconds: 400)
        }
    }

    var allScriptsSnapshot: [DanteScript] {
        allScripts
    }

    var normalizedScript: PromptScript { PromptScript(script) }
    var canStart: Bool {
        activePages.contains { !PromptScript($0).text.isEmpty }
    }

    var activeScript: DanteScript? {
        scripts.first { $0.id == selectedScriptID }
    }

    var activePages: [String] {
        activeScript?.pages ?? [script]
    }

    var activePageCount: Int {
        max(1, activePages.count)
    }

    var activeTargetWPM: Int {
        activeScript?.targetWPM ?? ScriptMetrics.defaultWPM
    }

    var activePreset: CreatorPreset? {
        activeScript?.presetID.map { CreatorPreset.preset(for: $0) }
    }

    var scriptMetrics: ScriptMetrics {
        ScriptMetrics.measure(pages: activePages, wordsPerMinute: activeTargetWPM)
    }

    func selectPage(at index: Int) {
        let pages = activePages
        guard !pages.isEmpty else { return }
        let clamped = max(0, min(index, pages.count - 1))
        currentPageIndex = clamped
        isSynchronizingLibrary = true
        script = pages[clamped]
        isSynchronizingLibrary = false
    }

    func addPage(text: String = "") {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        allScripts[idx].pages.append(text)
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        let newIndex = allScripts[idx].pages.count - 1
        refreshVisibleScripts()
        selectPage(at: newIndex)
        persistLibrary()
    }

    var isLANSyncReady: Bool {
        lanSyncEnabled && lanSyncBridge.isLANSyncReady
    }

    var syncSummary: SyncSummary {
        if isSyncingLAN {
            return SyncSummary(
                icon: "wifi",
                shortLabel: "Syncing via Wi-Fi…",
                accessibilityLabel: "Syncing scripts with connected Mac over local Wi-Fi",
                isActive: true,
                isError: false
            )
        }
        if case .syncing = syncStatus {
            return SyncSummary(
                icon: "icloud",
                shortLabel: "Syncing via iCloud…",
                accessibilityLabel: "Syncing scripts with iCloud",
                isActive: true,
                isError: false
            )
        }
        if let lanError = lastLANSyncError, lanSyncEnabled {
            return SyncSummary(
                icon: "wifi.exclamationmark",
                shortLabel: "Wi-Fi sync error",
                accessibilityLabel: "Local Wi-Fi script sync error: \(lanError)",
                isActive: false,
                isError: true
            )
        }
        if isLANSyncReady {
            let host = lanSyncBridge.connectedHostDisplayName ?? "Mac"
            return SyncSummary(
                icon: "wifi",
                shortLabel: lastLANSyncAt != nil ? "Synced via Wi-Fi · \(host)" : "Wi-Fi Sync ready · \(host)",
                accessibilityLabel: "Local Wi-Fi script sync connected to \(host)",
                isActive: true,
                isError: false
            )
        }
        if iCloudSyncEnabled {
            switch syncStatus {
            case .idle(let date):
                let label = date != nil ? "Synced via iCloud" : "iCloud Ready"
                return SyncSummary(
                    icon: "icloud.fill",
                    shortLabel: label,
                    accessibilityLabel: label,
                    isActive: true,
                    isError: false
                )
            case .offline:
                return SyncSummary(
                    icon: "icloud.slash",
                    shortLabel: "iCloud Offline",
                    accessibilityLabel: "iCloud sync is offline. Changes will sync when reconnected.",
                    isActive: false,
                    isError: true
                )
            case .unavailable:
                return SyncSummary(
                    icon: lanSyncEnabled ? "wifi" : "icloud.slash",
                    shortLabel: lanSyncEnabled ? "Connect Mac for Wi-Fi Sync" : "Local Only",
                    accessibilityLabel: lanSyncEnabled
                        ? "iCloud unavailable; connect to your Mac in Studio Remote for local Wi-Fi sync"
                        : "Scripts stored locally on this device",
                    isActive: false,
                    isError: false
                )
            case .disabled, .syncing:
                break
            }
        }
        if lanSyncEnabled {
            return SyncSummary(
                icon: "wifi",
                shortLabel: "Wi-Fi Sync · Pair Mac",
                accessibilityLabel: "Local Wi-Fi sync enabled. Open Studio Remote to pair with your Mac.",
                isActive: false,
                isError: false
            )
        }
        return SyncSummary(
            icon: "internaldrive",
            shortLabel: "Local Only",
            accessibilityLabel: "Sync disabled. Scripts stored locally on this device.",
            isActive: false,
            isError: false
        )
    }

    func startSession() {
        guard canStart else { return }
        isShowingSession = true
    }

    func markOnboardingCompleted() {
        hasCompletedOnboarding = true
    }

    func apply(preset: CreatorPreset) {
        sessionMode = preset.prefersRecordModeOnIOS ? .record : .read
        if sessionMode == .record {
            cameraEnabled = true
        }
        followMode = preset.prefersWordTracking ? .wordTracking : .classic
        readingPosition = preset.prefersNearCamera ? .nearCamera : .center
        fontSize = preset.prefersLargeFont ? .lg : .sm
        cueBrightness = preset.prefersBrightCues ? .bright : .medium
        scrollSpeed = preset.recommendedScrollWordsPerSecond
        showSocialSafeZones = preset.prefersSocialSafeZones

        if let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) {
            allScripts[idx].presetID = preset.id
            allScripts[idx].targetWPM = preset.targetWPM
            allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
            refreshVisibleScripts()
            persistLibrary()
        }
    }

    func applyCaptureRigSettings(_ settings: CaptureRigSettings) {
        captureResolution = settings.resolution
        captureFrameRate = settings.frameRate
        preferredAudioInputUID = settings.preferredAudioInputUID
        showSocialSafeZones = settings.showSocialSafeZones
        showRuleOfThirdsGrid = settings.showRuleOfThirdsGrid
    }

    // MARK: - Composite CloudKit & Bonjour LAN Sync

    func startCloudSyncOnLaunch() async {
        guard iCloudSyncEnabled else { return }
        await syncCoordinator.registerSubscriptionIfNeeded(enabled: true)
        await syncWithCloud()
    }

    /// Runs a 1-RTT Bonjour LAN merge when paired with a Mac that has Wi-Fi Sync enabled,
    /// followed by iCloud CloudKit sync when enabled.
    func syncScripts() async {
        if lanSyncEnabled && lanSyncBridge.isLANSyncReady {
            isSyncingLAN = true
            lastLANSyncError = nil
            defer { isSyncingLAN = false }
            do {
                let rawMerged = try await lanSyncBridge.syncScripts(localScripts: allScripts)
                switch StudioRemotePayloadValidator.validateSyncScripts(rawMerged) {
                case .success(let sanitized):
                    _ = applyMergedScripts(sanitized, hardDeletedIDs: [])
                    lastLANSyncAt = Date()
                case .failure(let validationError):
                    lastLANSyncError = validationError.localizedDescription
                }
            } catch {
                lastLANSyncError = error.localizedDescription
            }
        }

        if iCloudSyncEnabled {
            await syncWithCloud()
        }
    }

    func syncWithCloud() async {
        lastCloudSyncAttemptAt = Date()
        let merged = await syncCoordinator.synchronize(
            snapshotProvider: { [weak self] in self?.allScripts ?? [] },
            enabled: iCloudSyncEnabled
        )
        let didChange = applyMergedScripts(merged, hardDeletedIDs: syncCoordinator.lastHardDeletedIDs)
        if didChange && merged != allScripts {
            scheduleSync()
        }
    }

    func handleRemoteCloudKitNotification() async -> BackgroundPullResult {
        guard iCloudSyncEnabled else { return .noData }
        lastCloudSyncAttemptAt = Date()
        let outcome = await syncCoordinator.pullRemoteChanges(
            snapshotProvider: { [weak self] in self?.allScripts ?? [] },
            enabled: true
        )
        let didChange = applyMergedScripts(
            outcome.scripts,
            hardDeletedIDs: syncCoordinator.lastHardDeletedIDs
        )
        if didChange && lanSyncEnabled && lanSyncBridge.isLANSyncReady {
            scheduleLANSync(delayMilliseconds: 300)
        }
        return outcome.result
    }

    func handleCloudAccountChanged() async {
        await syncCoordinator.handleAccountChanged()
        await startCloudSyncOnLaunch()
    }

    func handleSceneDidBecomeActive() async {
        if lanSyncEnabled && lanSyncBridge.isLANSyncReady {
            await syncScripts()
            return
        }
        guard iCloudSyncEnabled else { return }
        if let last = lastCloudSyncAttemptAt, Date().timeIntervalSince(last) < 30 {
            return
        }
        await syncWithCloud()
    }

    func handleSceneDidEnterBackground() {
        syncTask?.cancel()
        syncTask = nil
        lanSyncTask?.cancel()
        lanSyncTask = nil
        flushPendingDiskSave()
        studioRemoteClient.prepareForBackground()
    }

    private func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self else { return }
            await self.syncScripts()
        }
    }

    private func scheduleLANSync(delayMilliseconds: Int = 400) {
        lanSyncTask?.cancel()
        lanSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, let self else { return }
            guard self.lanSyncEnabled && self.lanSyncBridge.isLANSyncReady else { return }
            await self.syncScripts()
        }
    }

    @discardableResult
    private func applyMergedScripts(
        _ incoming: [DanteScript],
        hardDeletedIDs: Set<UUID>
    ) -> Bool {
        // Re-merge against live local scripts so edits typed during async I/O are never lost.
        let previousAll = allScripts
        let incomingByID = Dictionary(uniqueKeysWithValues: incoming.map { ($0.id, $0) })
        let filteredLocal = hardDeletedIDs.isEmpty
            ? allScripts
            : allScripts.filter { script in
                !(hardDeletedIDs.contains(script.id) && incomingByID[script.id] == nil)
            }
        var nextAll = DanteScript.merge(local: filteredLocal, remote: incoming)
        var visible = nextAll.filter { !$0.isDeleted }
        if visible.isEmpty {
            let welcome = DanteScript.welcomeScript(forMac: false)
            nextAll.removeAll { $0.id == welcome.id }
            nextAll.append(welcome)
            nextAll = ScriptLibraryPersistence.sorted(nextAll)
            visible = nextAll.filter { !$0.isDeleted }
        }
        guard nextAll != previousAll else { return false }

        allScripts = nextAll
        scripts = visible
        if let active = visible.first(where: { $0.id == selectedScriptID }) {
            let clamped = max(0, min(currentPageIndex, max(0, active.pages.count - 1)))
            currentPageIndex = clamped
            let nextText = active.pages.isEmpty ? "" : active.pages[clamped]
            if script != nextText {
                isSynchronizingLibrary = true
                script = nextText
                isSynchronizingLibrary = false
            }
        } else if let first = visible.first {
            selectScript(first)
        }
        persistLibrary(triggerSync: false)
        return true
    }

    private func refreshVisibleScripts() {
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
    }

    // MARK: - Creator Script Library

    @discardableResult
    func createNewScript(title: String = "Untitled Script", text: String = "") -> DanteScript {
        let newEntry = DanteScript(
            title: title,
            pages: [text],
            presetID: activePreset?.id,
            targetWPM: activeTargetWPM
        )
        allScripts.insert(newEntry, at: 0)
        refreshVisibleScripts()
        selectScript(newEntry)
        persistLibrary()
        return newEntry
    }

    @discardableResult
    func createScriptFromTemplate(_ preset: CreatorPreset) -> DanteScript {
        let newEntry = DanteScript(
            title: "\(preset.name) Script",
            pages: preset.starterPages.isEmpty ? [""] : preset.starterPages,
            presetID: preset.id,
            targetWPM: preset.targetWPM
        )
        allScripts.insert(newEntry, at: 0)
        refreshVisibleScripts()
        selectScript(newEntry)
        apply(preset: preset)
        persistLibrary()
        return newEntry
    }

    func selectScript(_ entry: DanteScript) {
        selectedScriptID = entry.id
        currentPageIndex = 0
        defaults.set(entry.id.uuidString, forKey: Key.selectedScriptID)
        let nextText = entry.pages.first ?? ""
        if script != nextText {
            isSynchronizingLibrary = true
            script = nextText
            isSynchronizingLibrary = false
        }
    }

    func renameScript(scriptID: UUID, to newTitle: String) {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID }) else { return }
        allScripts[idx].title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        refreshVisibleScripts()
        persistLibrary()
    }

    func togglePin(scriptID: UUID) {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID }) else { return }
        allScripts[idx].isPinned.toggle()
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        refreshVisibleScripts()
        persistLibrary()
    }

    @discardableResult
    func duplicateScript(scriptID: UUID) -> DanteScript? {
        guard let existing = scripts.first(where: { $0.id == scriptID }) else { return nil }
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
        refreshVisibleScripts()
        selectScript(copy)
        persistLibrary()
        return copy
    }

    func deleteScript(scriptID: UUID) {
        guard scripts.count > 1 else { return }
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID }) else { return }
        let now = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts[idx].deletedAt = now
        allScripts[idx].updatedAt = now
        _ = RehearsalSessionStore().deleteSessions(forScriptID: scriptID)
        refreshVisibleScripts()
        if selectedScriptID == scriptID, let first = scripts.first {
            selectScript(first)
        }
        persistLibrary()
    }

    func setActiveTargetWPM(_ wpm: Int) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        allScripts[idx].targetWPM = ScriptMetrics.clampedWPM(wpm)
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        refreshVisibleScripts()
        persistLibrary()
    }

    /// Strict `#103` locale precedence: `script.localeIdentifier ?? globalSpeechLocale`.
    var effectiveSpeechLocaleIdentifier: String {
        LocalizedNarrationCoordinator.effectiveLocale(
            scriptLocaleIdentifier: activeScript?.localeIdentifier,
            globalSpeechLocale: speechLocaleIdentifier
        )
    }

    /// Sets the active script's locale without mutating the creator's global default (`#103`).
    func setActiveLocaleIdentifier(_ localeIdentifier: String?) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        allScripts[idx].localeIdentifier = localeIdentifier
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        refreshVisibleScripts()
        persistLibrary()
    }

    private func syncScriptTextToActiveLibraryEntry(_ newText: String) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        if allScripts[idx].pages.isEmpty {
            allScripts[idx].pages = [""]
        }
        let safePageIdx = max(0, min(currentPageIndex, allScripts[idx].pages.count - 1))
        currentPageIndex = safePageIdx
        guard allScripts[idx].pages[safePageIdx] != newText else { return }
        // Preserve all other pages synced from multi-page macOS scripts.
        allScripts[idx].pages[safePageIdx] = newText
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        refreshVisibleScripts()
        persistLibrary(triggerSync: true, immediateDiskWrite: false)
    }

    private func persistLibrary(triggerSync: Bool = true, immediateDiskWrite: Bool = true) {
        defaults.set(selectedScriptID.uuidString, forKey: Key.selectedScriptID)
        if immediateDiskWrite {
            flushPendingDiskSave()
        } else {
            diskSaveTask?.cancel()
            diskSaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self else { return }
                self.writeLibraryToStorage()
            }
        }
        if triggerSync {
            scheduleSync()
        }
    }

    private func flushPendingDiskSave() {
        diskSaveTask?.cancel()
        diskSaveTask = nil
        writeLibraryToStorage()
    }

    private func writeLibraryToStorage() {
        if let filePersistence {
            // Only remove legacy UserDefaults backup after atomic file write succeeds.
            if filePersistence.save(allScripts) {
                defaults.removeObject(forKey: Key.scriptLibrary)
            }
        } else if let encoded = try? StudioRemoteCodec.makeEncoder().encode(allScripts) {
            defaults.set(encoded, forKey: Key.scriptLibrary)
        }
    }

    private static func loadInitialScripts(
        defaults: UserDefaults,
        filePersistence: ScriptLibraryPersistence?
    ) -> [DanteScript] {
        // File storage is primary on production iOS to avoid the 4 MB UserDefaults ceiling.
        if let fileLoaded = filePersistence?.load(), !fileLoaded.isEmpty {
            if defaults.data(forKey: Key.scriptLibrary) != nil {
                defaults.removeObject(forKey: Key.scriptLibrary)
            }
            return fileLoaded
        }

        if let data = defaults.data(forKey: Key.scriptLibrary) {
            let decoded: [DanteScript]? = (try? StudioRemoteCodec.makeDecoder().decode([DanteScript].self, from: data))
                ?? {
                    let legacy = JSONDecoder()
                    legacy.dateDecodingStrategy = .iso8601
                    return try? legacy.decode([DanteScript].self, from: data)
                }()
            if let decoded, !decoded.isEmpty {
                let sorted = ScriptLibraryPersistence.sorted(decoded)
                if let filePersistence {
                    if filePersistence.save(sorted) {
                        defaults.removeObject(forKey: Key.scriptLibrary)
                    }
                }
                return sorted
            }
        }

        if let existingSingleScript = defaults.string(forKey: Key.script) {
            return [
                DanteScript(
                    title: "My Script",
                    pages: [existingSingleScript],
                    presetID: .shortsReels,
                    targetWPM: ScriptMetrics.defaultWPM
                )
            ]
        }

        return [DanteScript.welcomeScript(forMac: false)]
    }

    func configuration() -> PromptSessionConfiguration {
        PromptSessionConfiguration(
            script: activePages.joined(separator: "\n\n"),
            sessionMode: sessionMode,
            cameraEnabled: cameraEnabled,
            followMode: followMode,
            mirrorEnabled: mirrorEnabled,
            mirrorAxis: mirrorAxis,
            readingPosition: readingPosition,
            scrollSpeed: scrollSpeed,
            fontFamily: fontFamily,
            fontSize: fontSize,
            textColor: textColor,
            cueColor: cueColor,
            cueBrightness: cueBrightness,
            overlayOpacity: overlayOpacity,
            speechLocaleIdentifier: effectiveSpeechLocaleIdentifier,
            targetWPM: activeTargetWPM,
            scriptTitle: activeScript?.displayTitle ?? "Untitled Take",
            preRollDuration: preRollCountdown,
            preRollAudioCueEnabled: preRollAudioCueEnabled,
            captureRigSettings: CaptureRigSettings(
                resolution: captureResolution,
                frameRate: captureFrameRate,
                preferredAudioInputUID: preferredAudioInputUID,
                showSocialSafeZones: showSocialSafeZones,
                showRuleOfThirdsGrid: showRuleOfThirdsGrid
            ),
            smartTextFit: smartTextFit
        )
    }

    private static let sampleScript = DanteScript.welcomeScript(forMac: false).pages[0]
}
