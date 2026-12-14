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
        static let folderLibrary = "ios.folderLibrary"
        static let selectedScriptID = "ios.selectedScriptID"
        static let selectedPageIndex = "ios.selectedPageIndex"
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
        static let readingMarginPercent = "ios.readingMarginPercent"
        static let lineSpacingMultiplier = "ios.lineSpacingMultiplier"
        static let eyeLineIndicatorStyle = "ios.eyeLineIndicatorStyle"
        static let emphasisColorPreset = "ios.emphasisColorPreset"
        static let splitMarkdownOnHeadings = "ios.splitMarkdownOnHeadings"
        static let markdownHeadingSplitLevel = "ios.markdownHeadingSplitLevel"
        static let preRollCountdown = "ios.preRollCountdown"
        static let preRollAudioCueEnabled = "ios.preRollAudioCueEnabled"
        static let lanSyncEnabled = "ios.lanSyncEnabled"
        static let captureResolution = "ios.captureResolution"
        static let captureFrameRate = "ios.captureFrameRate"
        static let preferredAudioInputUID = "ios.preferredAudioInputUID"
        static let showSocialSafeZones = "ios.showSocialSafeZones"
        static let showRuleOfThirdsGrid = "ios.showRuleOfThirdsGrid"
        static let displayMode = "ios.displayMode"
        static let talkingPointsDefaultCardSeconds = "ios.talkingPointsDefaultCardSeconds"
        static let multiTakeEnabled = "ios.multiTakeEnabled"
        static let smartTextFit = "ios.smartTextFit"
        static let speakabilityLinterEnabled = "ios.speakabilityLinterEnabled"
        static let speakabilityMaxWordsPerSentence = "ios.speakabilityMaxWordsPerSentence"
        static let speakabilityIncludePronunciationHints = "ios.speakabilityIncludePronunciationHints"
        static let calibratedBaselineWPM = "ios.calibratedBaselineWPM"
        static let calibratedBaselineUpdatedAt = "ios.calibratedBaselineUpdatedAt"
        static let showPhoneticHints = "ios.showPhoneticHints"
        static let pronunciationDictionary = "ios.pronunciationDictionary"
        static let snippetLibrary = "ios.snippetLibrary"
        static let roughCutMinSilenceSeconds = "ios.roughCutMinSilenceSeconds"
        static let roughCutPrePadSeconds = "ios.roughCutPrePadSeconds"
        static let roughCutPostPadSeconds = "ios.roughCutPostPadSeconds"
        static let synthesisVoiceID = "dante.ios.synthesisVoiceID"
        static let appleSynthesisVoiceID = "dante.ios.appleSynthesisVoiceID"
        static let preferredSynthesisProvider = "dante.ios.preferredSynthesisProvider"
        static let geminiEnabled = "dante.ios.geminiEnabled"
        static let geminiProviderMode = "dante.ios.geminiProviderMode"
        static let geminiModelTier = "dante.ios.geminiModelTier"
        static let geminiHostedProxyBaseURL = "dante.ios.geminiHostedProxyBaseURL"
        static let geminiAllowSearchGrounding = "dante.ios.geminiAllowSearchGrounding"
        static let geminiAllowMediaUpload = "dante.ios.geminiAllowMediaUpload"
        static let geminiDisclosureAccepted = "dante.ios.geminiDisclosureAccepted"
        static let cloudSyncEnabled = "dante.ios.cloudSyncEnabled"
        static let enterpriseNDALocalOnly = "dante.ios.enterpriseNDALocalOnly"
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let filePersistence: ScriptLibraryPersistence?
    @ObservationIgnored private let syncCoordinator: ScriptSyncCoordinator
    @ObservationIgnored private let paceCalibrationSyncCoordinator: PaceCalibrationSyncCoordinator
    @ObservationIgnored private let pronunciationStore: PronunciationDictionaryStore
    @ObservationIgnored private let lanSyncBridge: any LANScriptSyncBridge
    @ObservationIgnored private var allScripts: [DanteScript]
    @ObservationIgnored private var allFolders: [DanteFolder]
    @ObservationIgnored private var allSnippets: [StudioSnippet]
    @ObservationIgnored private var snippetsDeferredDueToUnreadableStorage = false
    @ObservationIgnored private var isSynchronizingLibrary = false
    @ObservationIgnored private var isApplyingSyncedCalibration = false
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored private var needsFollowUpSync = false
    @ObservationIgnored private var lanSyncTask: Task<Void, Never>?
    @ObservationIgnored private var diskSaveTask: Task<Void, Never>?
    @ObservationIgnored private var launchThumbnailGCTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailPruneTask: Task<Void, Never>?
    @ObservationIgnored private var pendingImmediateThumbnailPurges: Set<String> = []
    @ObservationIgnored private var thumbnailAttachGenerationByScriptID: [UUID: Int] = [:]
    @ObservationIgnored private var lastCloudSyncAttemptAt: Date?

    let studioRemoteClient = StudioRemoteClient()
    let localFileSync: LocalFileSyncCoordinator
    let thumbnailStore: ScriptThumbnailStore
    private(set) var thumbnailHydrationRevision: Int = 0
    private(set) var scripts: [DanteScript]
    private(set) var recentlyDeletedScripts: [RecentlyDeletedScriptItem] = []
    private(set) var folders: [DanteFolder]
    @ObservationIgnored private var variantGroupIndex: [UUID: [DanteScript]] = [:]
    @ObservationIgnored private var pendingSuppressedLanguageForScript: (scriptID: UUID, languageCode: String)?
    private(set) var snippets: [StudioSnippet]
    private(set) var syncStatus: ScriptSyncStatus = .idle(lastSynced: nil)
    private(set) var lastLANSyncAt: Date?
    private(set) var isSyncingLAN = false
    private(set) var lastLANSyncError: String?
    var selectedScriptID: UUID
    private(set) var selectedPageIndex: Int = 0
    /// Read-only alias for `selectedPageIndex` so Table Read and multi-page callers share one source of truth (`#96`).
    var currentPageIndex: Int { selectedPageIndex }
    var selectedFolderFilter: ScriptFolderFilter = .all
    var selectedTagFilter: String? = nil

    var script: String {
        didSet {
            if filePersistence == nil {
                defaults.set(script, forKey: Key.script)
            }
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
    var displayMode: PrompterDisplayMode {
        didSet { defaults.set(displayMode.rawValue, forKey: Key.displayMode) }
    }
    var talkingPointsDefaultCardSeconds: Int {
        didSet {
            let clamped = max(5, min(300, talkingPointsDefaultCardSeconds))
            if talkingPointsDefaultCardSeconds != clamped {
                talkingPointsDefaultCardSeconds = clamped
                return
            }
            defaults.set(clamped, forKey: Key.talkingPointsDefaultCardSeconds)
        }
    }
    var multiTakeEnabled: Bool {
        didSet { defaults.set(multiTakeEnabled, forKey: Key.multiTakeEnabled) }
    }
    /// Session-scoped toggle to film all non-empty hook variants sequentially before the main script body.
    var filmAllHookVariants: Bool = false
    var smartTextFit: SmartTextFitConfiguration {
        didSet {
            if let encoded = try? JSONEncoder().encode(smartTextFit) {
                defaults.set(encoded, forKey: Key.smartTextFit)
            }
        }
    }
    var speakabilityLinterEnabled: Bool {
        didSet { defaults.set(speakabilityLinterEnabled, forKey: Key.speakabilityLinterEnabled) }
    }
    var speakabilityMaxWordsPerSentence: Int {
        didSet {
            let clamped = SpeakabilityConfiguration.clampedSentenceWordLimit(speakabilityMaxWordsPerSentence)
            if clamped != speakabilityMaxWordsPerSentence {
                speakabilityMaxWordsPerSentence = clamped
                return
            }
            defaults.set(clamped, forKey: Key.speakabilityMaxWordsPerSentence)
        }
    }
    var speakabilityIncludePronunciationHints: Bool {
        didSet { defaults.set(speakabilityIncludePronunciationHints, forKey: Key.speakabilityIncludePronunciationHints) }
    }
    var showPhoneticHints: Bool {
        didSet { defaults.set(showPhoneticHints, forKey: Key.showPhoneticHints) }
    }
    var synthesisVoiceID: String {
        didSet { defaults.set(synthesisVoiceID, forKey: Key.synthesisVoiceID) }
    }
    var appleSynthesisVoiceID: String {
        didSet { defaults.set(appleSynthesisVoiceID, forKey: Key.appleSynthesisVoiceID) }
    }
    var preferredSynthesisProvider: String {
        didSet { defaults.set(preferredSynthesisProvider, forKey: Key.preferredSynthesisProvider) }
    }
    var geminiEnabled: Bool {
        didSet { defaults.set(geminiEnabled, forKey: Key.geminiEnabled) }
    }
    var geminiProviderMode: GeminiProviderMode {
        didSet { defaults.set(geminiProviderMode.rawValue, forKey: Key.geminiProviderMode) }
    }
    var geminiModelTier: GeminiModelTier {
        didSet { defaults.set(geminiModelTier.rawValue, forKey: Key.geminiModelTier) }
    }
    var geminiHostedProxyBaseURL: String {
        didSet { defaults.set(geminiHostedProxyBaseURL, forKey: Key.geminiHostedProxyBaseURL) }
    }
    var geminiAllowSearchGrounding: Bool {
        didSet { defaults.set(geminiAllowSearchGrounding, forKey: Key.geminiAllowSearchGrounding) }
    }
    var geminiAllowMediaUpload: Bool {
        didSet { defaults.set(geminiAllowMediaUpload, forKey: Key.geminiAllowMediaUpload) }
    }
    var geminiDisclosureAccepted: Bool {
        didSet { defaults.set(geminiDisclosureAccepted, forKey: Key.geminiDisclosureAccepted) }
    }
    var geminiSettingsSnapshot: GeminiSettingsSnapshot {
        let policy = effectiveEnterpriseNDAPolicy
        let effectiveEnabled = geminiEnabled && !(geminiProviderMode == .hostedProxy && !policy.isHostedAIProxyPermitted)
        let effectiveAllowMediaUpload = geminiAllowMediaUpload && policy.isCloudAssetUploadPermitted
        return GeminiSettingsSnapshot(
            isEnabled: effectiveEnabled,
            providerMode: geminiProviderMode,
            modelTier: geminiModelTier,
            hostedProxyBaseURL: geminiHostedProxyBaseURL,
            allowSearchGrounding: geminiAllowSearchGrounding,
            allowMediaUpload: effectiveAllowMediaUpload,
            disclosureAccepted: geminiDisclosureAccepted
        )
    }
    var cloudSyncEnabled: Bool {
        didSet {
            defaults.set(cloudSyncEnabled, forKey: Key.cloudSyncEnabled)
            if cloudSyncEnabled && iCloudSyncEnabled {
                iCloudSyncEnabled = false
            }
        }
    }
    var enterpriseNDALocalOnly: Bool {
        didSet {
            defaults.set(enterpriseNDALocalOnly, forKey: Key.enterpriseNDALocalOnly)
            if enterpriseNDALocalOnly && iCloudSyncEnabled {
                iCloudSyncEnabled = false
            }
        }
    }
    var isCloudKitSyncPermitted: Bool {
        iCloudSyncEnabled && !enterpriseNDALocalOnly && !cloudSyncEnabled
    }
    var effectiveEnterpriseNDAPolicy: EnterpriseNDAPolicy {
        if enterpriseNDALocalOnly {
            return EnterpriseNDAPolicy.strictNDA(
                orgName: "Local Studio NDA Shield",
                policyHash: "local-settings-nda"
            )
        }
        return EnterpriseNDAPolicy.standardDefault
    }
    /// Monotonically increments whenever an external linked-file reload updates the active script (`#45`, `SEC-6`).
    var externalReloadRevision: Int = 0
    /// Synchronizes cached synthesis voice/provider properties after `@AppStorage` edits in SettingsView.
    @discardableResult
    func refreshSynthesisPreferencesFromDefaults() -> Bool {
        var didChange = false
        let latestVoice = defaults.string(forKey: Key.synthesisVoiceID) ?? "af_heart"
        if synthesisVoiceID != latestVoice {
            synthesisVoiceID = latestVoice
            didChange = true
        }
        let latestAppleVoice = defaults.string(forKey: Key.appleSynthesisVoiceID) ?? ""
        if appleSynthesisVoiceID != latestAppleVoice {
            appleSynthesisVoiceID = latestAppleVoice
            didChange = true
        }
        let latestProvider = defaults.string(forKey: Key.preferredSynthesisProvider) ?? "automatic"
        if preferredSynthesisProvider != latestProvider {
            preferredSynthesisProvider = latestProvider
            didChange = true
        }
        return didChange
    }
    var pronunciationDictionary: PronunciationDictionary {
        pronunciationStore.dictionary
    }
    var speakabilityConfiguration: SpeakabilityConfiguration {
        SpeakabilityConfiguration(
            maxWordsPerSentence: speakabilityMaxWordsPerSentence,
            includePronunciationHints: speakabilityIncludePronunciationHints
        )
    }
    var iCloudSyncEnabled: Bool {
        didSet {
            if iCloudSyncEnabled && enterpriseNDALocalOnly {
                iCloudSyncEnabled = false
                return
            }
            defaults.set(iCloudSyncEnabled, forKey: Key.iCloudSyncEnabled)
            if iCloudSyncEnabled && cloudSyncEnabled {
                cloudSyncEnabled = false
            }
            let permitted = isCloudKitSyncPermitted
            syncCoordinator.setEnabled(permitted)
            if permitted && !CloudKitScriptSyncTransport.isPreviewOrTestEnvironment() {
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
    var readingMarginPercent: Double {
        didSet {
            let clamped = ReadingErgonomicsBounds.clampMargin(readingMarginPercent)
            if clamped != readingMarginPercent {
                readingMarginPercent = clamped
                return
            }
            defaults.set(clamped, forKey: Key.readingMarginPercent)
        }
    }
    var lineSpacingMultiplier: Double {
        didSet {
            let clamped = ReadingErgonomicsBounds.clampLineSpacing(lineSpacingMultiplier)
            if clamped != lineSpacingMultiplier {
                lineSpacingMultiplier = clamped
                return
            }
            defaults.set(clamped, forKey: Key.lineSpacingMultiplier)
        }
    }
    var eyeLineIndicatorStyle: EyeLineIndicatorStyle {
        didSet { defaults.set(eyeLineIndicatorStyle.rawValue, forKey: Key.eyeLineIndicatorStyle) }
    }
    var emphasisColorPreset: EmphasisColorPreset {
        didSet { defaults.set(emphasisColorPreset.rawValue, forKey: Key.emphasisColorPreset) }
    }
    var splitMarkdownOnHeadings: Bool {
        didSet { defaults.set(splitMarkdownOnHeadings, forKey: Key.splitMarkdownOnHeadings) }
    }
    var markdownHeadingSplitLevel: MarkdownHeadingSplitLevel {
        didSet { defaults.set(markdownHeadingSplitLevel.rawValue, forKey: Key.markdownHeadingSplitLevel) }
    }
    var roughCutMinSilenceSeconds: Double {
        didSet {
            let clamped = RoughCutOptions.clampedMinSilence(roughCutMinSilenceSeconds)
            if clamped != roughCutMinSilenceSeconds {
                roughCutMinSilenceSeconds = clamped
            }
            defaults.set(clamped, forKey: Key.roughCutMinSilenceSeconds)
        }
    }
    var roughCutPrePadSeconds: Double {
        didSet {
            let clamped = RoughCutOptions.clampedPad(roughCutPrePadSeconds, fallback: RoughCutOptions.defaultPrePadSeconds)
            if clamped != roughCutPrePadSeconds {
                roughCutPrePadSeconds = clamped
            }
            defaults.set(clamped, forKey: Key.roughCutPrePadSeconds)
        }
    }
    var roughCutPostPadSeconds: Double {
        didSet {
            let clamped = RoughCutOptions.clampedPad(roughCutPostPadSeconds, fallback: RoughCutOptions.defaultPostPadSeconds)
            if clamped != roughCutPostPadSeconds {
                roughCutPostPadSeconds = clamped
            }
            defaults.set(clamped, forKey: Key.roughCutPostPadSeconds)
        }
    }
    var roughCutOptions: RoughCutOptions {
        RoughCutOptions(
            minSilenceToCutSeconds: roughCutMinSilenceSeconds,
            prePadSeconds: roughCutPrePadSeconds,
            postPadSeconds: roughCutPostPadSeconds
        )
    }
    func resetRoughCutDefaults() {
        roughCutMinSilenceSeconds = RoughCutOptions.defaultMinSilenceSeconds
        roughCutPrePadSeconds = RoughCutOptions.defaultPrePadSeconds
        roughCutPostPadSeconds = RoughCutOptions.defaultPostPadSeconds
    }
    /// Personal calibrated natural speaking pace (WPM), nil until calibrated.
    var calibratedBaselineWPM: Int? {
        didSet {
            if let value = calibratedBaselineWPM {
                let clamped = ScriptMetrics.clampedWPM(value)
                if clamped != value {
                    calibratedBaselineWPM = clamped
                    return
                }
            }
            if isApplyingSyncedCalibration {
                return
            }
            if calibratedBaselineWPM == nil && oldValue == nil {
                return
            }
            let nextTimestamp = SyncedPaceCalibration.nextMonotonicTimestamp(after: calibratedBaselineUpdatedAt)
            calibratedBaselineUpdatedAt = nextTimestamp
            PaceCalibrationPolicy.storePreference(
                SyncedPaceCalibration(baselineWPM: calibratedBaselineWPM, updatedAt: nextTimestamp),
                in: defaults,
                valueKey: Key.calibratedBaselineWPM,
                updatedAtKey: Key.calibratedBaselineUpdatedAt
            )
        }
    }

    private(set) var calibratedBaselineUpdatedAt: Date?

    var paceCalibrationPreference: SyncedPaceCalibration? {
        guard let updatedAt = calibratedBaselineUpdatedAt else { return nil }
        return SyncedPaceCalibration(baselineWPM: calibratedBaselineWPM, updatedAt: updatedAt)
    }

    var effectiveBaselineWPM: Int {
        PaceCalibrationPolicy.effectiveBaselineWPM(calibrated: calibratedBaselineWPM)
    }

    var hasCalibratedPace: Bool {
        calibratedBaselineWPM != nil
    }

    func effectiveTargetWPM(for preset: CreatorPreset?) -> Int {
        CreatorPreset.effectiveTargetWPM(for: preset?.id, baseline: calibratedBaselineWPM)
    }

    func effectiveTargetWPM(for presetID: CreatorPresetID?) -> Int {
        CreatorPreset.effectiveTargetWPM(for: presetID, baseline: calibratedBaselineWPM)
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
    var isShowingRambleSheet = false
    var isShowingSnippetsSheet = false
    var isShowingURLImporter = false
    var pendingImportURLString = ""
    var pendingImportFolderID: UUID? = nil

    init(
        defaults: UserDefaults = .standard,
        filePersistence: ScriptLibraryPersistence? = nil,
        syncCoordinator: ScriptSyncCoordinator? = nil,
        lanSyncBridge: (any LANScriptSyncBridge)? = nil,
        paceCalibrationSyncCoordinator: PaceCalibrationSyncCoordinator? = nil,
        pronunciationPersistence: PronunciationDictionaryPersistence? = nil,
        pronunciationSyncCoordinator: PronunciationSyncCoordinator? = nil,
        localFileSync: LocalFileSyncCoordinator? = nil,
        thumbnailStore: ScriptThumbnailStore? = nil
    ) {
        self.defaults = defaults
        let resolvedPersistence: ScriptLibraryPersistence? =
            filePersistence ?? (defaults === UserDefaults.standard ? ScriptLibraryPersistence() : nil)
        self.filePersistence = resolvedPersistence
        let resolvedThumbnailStore: ScriptThumbnailStore
        if let thumbnailStore {
            resolvedThumbnailStore = thumbnailStore
        } else if let resolvedPersistence {
            resolvedThumbnailStore = ScriptThumbnailStore(
                directoryURL: ScriptThumbnailStore.defaultDirectoryURL(alongsideLibraryFileURL: resolvedPersistence.fileURL)
            )
        } else {
            let isolatedThumbDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("dante-ios-thumbs-\(UUID().uuidString)", isDirectory: true)
            resolvedThumbnailStore = ScriptThumbnailStore(directoryURL: isolatedThumbDir)
        }
        self.thumbnailStore = resolvedThumbnailStore
        let coordinator = syncCoordinator ?? ScriptSyncCoordinator.makeDefault(thumbnailStore: resolvedThumbnailStore)
        self.syncCoordinator = coordinator
        self.paceCalibrationSyncCoordinator = paceCalibrationSyncCoordinator
            ?? PaceCalibrationSyncCoordinator.makeDefault()

        let resolvedPronunciationPersistence: PronunciationDictionaryPersistence?
        if let pronunciationPersistence {
            resolvedPronunciationPersistence = pronunciationPersistence
        } else if let filePersistence {
            let siblingURL = filePersistence.fileURL
                .deletingLastPathComponent()
                .appendingPathComponent("pronunciations.json")
            resolvedPronunciationPersistence = PronunciationDictionaryPersistence(fileURL: siblingURL)
        } else if resolvedPersistence != nil {
            resolvedPronunciationPersistence = PronunciationDictionaryPersistence()
        } else {
            resolvedPronunciationPersistence = nil
        }

        let resolvedPronunciationSync: PronunciationSyncCoordinator
        if let pronunciationSyncCoordinator {
            resolvedPronunciationSync = pronunciationSyncCoordinator
        } else if syncCoordinator != nil || resolvedPersistence == nil {
            resolvedPronunciationSync = PronunciationSyncCoordinator(
                transport: InMemoryPronunciationSyncTransport(available: false)
            )
        } else {
            resolvedPronunciationSync = PronunciationSyncCoordinator.makeDefault()
        }

        self.pronunciationStore = PronunciationDictionaryStore(
            persistence: resolvedPronunciationPersistence,
            defaultsFallback: resolvedPronunciationPersistence == nil ? defaults : nil,
            defaultsFallbackKey: Key.pronunciationDictionary,
            syncCoordinator: resolvedPronunciationSync
        )
        self.lanSyncBridge = lanSyncBridge ?? self.studioRemoteClient
        if let localFileSync {
            self.localFileSync = localFileSync
        } else if let resolvedPersistence {
            self.localFileSync = LocalFileSyncCoordinator(
                persistence: LinkedFilePersistence(alongsideLibraryFileURL: resolvedPersistence.fileURL)
            )
        } else {
            let isolatedURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("dante-ios-test-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("linked-files.json")
            self.localFileSync = LocalFileSyncCoordinator(
                persistence: LinkedFilePersistence(fileURL: isolatedURL)
            )
        }

        let loadedFolders = Self.loadInitialFolders(
            defaults: defaults,
            filePersistence: resolvedPersistence
        )
        self.allFolders = loadedFolders
        self.folders = loadedFolders.filter { !$0.isDeleted }

        let initialSnippets = Self.loadInitialSnippets(
            defaults: defaults,
            filePersistence: resolvedPersistence
        )
        self.snippetsDeferredDueToUnreadableStorage = initialSnippets.isUnreadable
        self.allSnippets = initialSnippets.all
        self.snippets = StudioSnippetLibrary.visible(initialSnippets.all)
        if initialSnippets.shouldPersist {
            if let resolvedPersistence {
                resolvedPersistence.saveSnippets(initialSnippets.all)
            } else if let encoded = try? ScriptLibraryJSONCodec.encode(initialSnippets.all) {
                defaults.set(encoded, forKey: Key.snippetLibrary)
            }
        }

        var normalizedAll = Self.loadInitialScripts(
            defaults: defaults,
            filePersistence: resolvedPersistence
        )
        let prePruneThumbnails = ScriptSyncCoordinator.referencedThumbnailIDs(
            in: normalizedAll,
            includeRecentlyDeleted: true
        )
        let expiredOnLaunch = ScriptTrashOperations.pruneExpiredTombstones(in: &normalizedAll)
        var visible = normalizedAll.filter { !$0.isDeleted }
        if visible.isEmpty {
            let welcome = DanteScript.welcomeScript(forMac: false)
            normalizedAll.removeAll { $0.id == welcome.id }
            normalizedAll.append(welcome)
            normalizedAll = ScriptLibraryPersistence.sorted(normalizedAll)
            visible = normalizedAll.filter { !$0.isDeleted }
        }
        let postPruneThumbnails = ScriptSyncCoordinator.referencedThumbnailIDs(
            in: normalizedAll,
            includeRecentlyDeleted: true
        )
        let expiredThumbnailOrphans = prePruneThumbnails.subtracting(postPruneThumbnails)
        if !expiredThumbnailOrphans.isEmpty {
            coordinator.enqueueCloudThumbnailDeletes(expiredThumbnailOrphans)
        }
        self.allScripts = normalizedAll
        self.scripts = visible
        self.recentlyDeletedScripts = ScriptTrashOperations.recentlyDeletedItems(from: normalizedAll)
        self.variantGroupIndex = ScriptLanguageVariants.buildVariantIndex(from: visible)
        if !expiredOnLaunch.isEmpty {
            if let resolvedPersistence {
                resolvedPersistence.save(normalizedAll)
            } else if let encoded = try? ScriptLibraryJSONCodec.encode(normalizedAll) {
                defaults.set(encoded, forKey: Key.scriptLibrary)
            }
            RehearsalSessionStore.purgeInBackground(scriptIDs: expiredOnLaunch)
        }

        let savedSelection = defaults.string(forKey: Key.selectedScriptID).flatMap(UUID.init(uuidString:))
        let initialSelected = visible.first(where: { $0.id == savedSelection }) ?? visible[0]
        self.selectedScriptID = initialSelected.id

        let savedPageIdx = defaults.integer(forKey: Key.selectedPageIndex)
        let clampedPageIdx = max(0, min(savedPageIdx, max(0, initialSelected.pages.count - 1)))
        self.selectedPageIndex = clampedPageIdx

        if resolvedPersistence == nil,
           let explicitSavedScript = defaults.string(forKey: Key.script),
           initialSelected.pages.count <= 1 {
            script = explicitSavedScript
        } else {
            script = initialSelected.pages[clampedPageIdx]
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
        cueBrightness = CueBrightness(rawValue: defaults.string(forKey: Key.cueBrightness) ?? "") ?? .medium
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
        displayMode = PrompterDisplayMode(
            rawValue: defaults.string(forKey: Key.displayMode) ?? ""
        ) ?? .teleprompter
        let savedCardSeconds = defaults.integer(forKey: Key.talkingPointsDefaultCardSeconds)
        talkingPointsDefaultCardSeconds = savedCardSeconds > 0
            ? max(5, min(300, savedCardSeconds))
            : 20
        multiTakeEnabled = defaults.object(forKey: Key.multiTakeEnabled) as? Bool ?? false
        if let savedFitData = defaults.data(forKey: Key.smartTextFit),
           let decodedFit = try? JSONDecoder().decode(SmartTextFitConfiguration.self, from: savedFitData) {
            smartTextFit = decodedFit
        } else {
            smartTextFit = .defaultForIOS(isTablet: UIDevice.current.userInterfaceIdiom == .pad)
        }
        speakabilityLinterEnabled = defaults.object(forKey: Key.speakabilityLinterEnabled) as? Bool ?? true
        if defaults.object(forKey: Key.speakabilityMaxWordsPerSentence) != nil {
            speakabilityMaxWordsPerSentence = SpeakabilityConfiguration.clampedSentenceWordLimit(
                defaults.integer(forKey: Key.speakabilityMaxWordsPerSentence)
            )
        } else {
            speakabilityMaxWordsPerSentence = SpeakabilityConfiguration.defaultMaxWordsPerSentence
        }
        speakabilityIncludePronunciationHints = defaults.object(forKey: Key.speakabilityIncludePronunciationHints) as? Bool ?? false
        showPhoneticHints = defaults.object(forKey: Key.showPhoneticHints) as? Bool ?? true
        synthesisVoiceID = defaults.string(forKey: Key.synthesisVoiceID) ?? "af_heart"
        appleSynthesisVoiceID = defaults.string(forKey: Key.appleSynthesisVoiceID) ?? ""
        preferredSynthesisProvider = defaults.string(forKey: Key.preferredSynthesisProvider) ?? "automatic"
        geminiEnabled = defaults.object(forKey: Key.geminiEnabled) as? Bool ?? false
        geminiProviderMode = GeminiProviderMode(
            rawValue: defaults.string(forKey: Key.geminiProviderMode) ?? ""
        ) ?? .byok
        geminiModelTier = GeminiModelTier(
            rawValue: defaults.string(forKey: Key.geminiModelTier) ?? ""
        ) ?? .balanced
        geminiHostedProxyBaseURL = defaults.string(forKey: Key.geminiHostedProxyBaseURL)
            ?? GeminiProxyEndpointValidator.defaultHostedProxyBaseURL
        geminiAllowSearchGrounding = defaults.object(forKey: Key.geminiAllowSearchGrounding) as? Bool ?? false
        geminiAllowMediaUpload = defaults.object(forKey: Key.geminiAllowMediaUpload) as? Bool ?? false
        geminiDisclosureAccepted = defaults.object(forKey: Key.geminiDisclosureAccepted) as? Bool ?? false
        let loadedCloudSync = defaults.object(forKey: Key.cloudSyncEnabled) as? Bool ?? false
        let loadedEnterpriseNDA = defaults.object(forKey: Key.enterpriseNDALocalOnly) as? Bool ?? false
        let rawICloudSync = defaults.object(forKey: Key.iCloudSyncEnabled) as? Bool ?? true
        cloudSyncEnabled = loadedCloudSync
        enterpriseNDALocalOnly = loadedEnterpriseNDA
        iCloudSyncEnabled = (loadedCloudSync || loadedEnterpriseNDA) ? false : rawICloudSync
        lanSyncEnabled = defaults.object(forKey: Key.lanSyncEnabled) as? Bool ?? true
        preRollCountdown = PreRollCountdownDuration(
            seconds: defaults.integer(forKey: Key.preRollCountdown)
        )
        preRollAudioCueEnabled = defaults.object(forKey: Key.preRollAudioCueEnabled) as? Bool ?? true
        hasCompletedOnboarding = defaults.bool(forKey: Key.hasCompletedOnboarding)

        if defaults.object(forKey: Key.readingMarginPercent) != nil {
            readingMarginPercent = ReadingErgonomicsBounds.clampMargin(defaults.double(forKey: Key.readingMarginPercent))
        } else {
            readingMarginPercent = ReadingErgonomicsBounds.defaultMargin
        }
        if defaults.object(forKey: Key.lineSpacingMultiplier) != nil {
            lineSpacingMultiplier = ReadingErgonomicsBounds.clampLineSpacing(defaults.double(forKey: Key.lineSpacingMultiplier))
        } else {
            lineSpacingMultiplier = ReadingErgonomicsBounds.defaultLineSpacing
        }
        eyeLineIndicatorStyle = EyeLineIndicatorStyle(
            rawValue: defaults.string(forKey: Key.eyeLineIndicatorStyle) ?? ""
        ) ?? .off
        emphasisColorPreset = EmphasisColorPreset(
            rawValue: defaults.string(forKey: Key.emphasisColorPreset) ?? ""
        ) ?? .auto
        splitMarkdownOnHeadings = defaults.object(forKey: Key.splitMarkdownOnHeadings) as? Bool ?? true
        markdownHeadingSplitLevel = MarkdownHeadingSplitLevel(
            rawValue: defaults.string(forKey: Key.markdownHeadingSplitLevel) ?? ""
        ) ?? .h1Only
        if defaults.object(forKey: Key.roughCutMinSilenceSeconds) != nil {
            roughCutMinSilenceSeconds = RoughCutOptions.clampedMinSilence(
                defaults.double(forKey: Key.roughCutMinSilenceSeconds)
            )
        } else {
            roughCutMinSilenceSeconds = RoughCutOptions.defaultMinSilenceSeconds
        }
        if defaults.object(forKey: Key.roughCutPrePadSeconds) != nil {
            roughCutPrePadSeconds = RoughCutOptions.clampedPad(
                defaults.double(forKey: Key.roughCutPrePadSeconds),
                fallback: RoughCutOptions.defaultPrePadSeconds
            )
        } else {
            roughCutPrePadSeconds = RoughCutOptions.defaultPrePadSeconds
        }
        if defaults.object(forKey: Key.roughCutPostPadSeconds) != nil {
            roughCutPostPadSeconds = RoughCutOptions.clampedPad(
                defaults.double(forKey: Key.roughCutPostPadSeconds),
                fallback: RoughCutOptions.defaultPostPadSeconds
            )
        } else {
            roughCutPostPadSeconds = RoughCutOptions.defaultPostPadSeconds
        }
        let loadedPacePreference = PaceCalibrationPolicy.loadPreference(
            from: defaults,
            valueKey: Key.calibratedBaselineWPM,
            updatedAtKey: Key.calibratedBaselineUpdatedAt
        )
        calibratedBaselineWPM = loadedPacePreference?.baselineWPM
        calibratedBaselineUpdatedAt = loadedPacePreference?.updatedAt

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
        coordinator.setEnabled(isCloudKitSyncPermitted)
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
            self?.isShowingSession ?? false
        }
        coordinator.referencedThumbnailIDsProvider = { [weak self] in
            guard let self else { return [] }
            return ScriptSyncCoordinator.referencedThumbnailIDs(
                in: self.allScripts,
                includeRecentlyDeleted: true
            )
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
        self.localFileSync.host = self
        // Unconditionally register the initial script so linking it immediately attaches a watcher (RC-2 / SCC-1).
        self.localFileSync.setActiveScript(initialSelected.id)

        // One-shot deferred post-launch orphan thumbnail GC (zero repeating timers — `PERF-6`).
        if !expiredThumbnailOrphans.isEmpty || resolvedPersistence != nil {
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

    var allScriptsSnapshot: [DanteScript] {
        allScripts
    }

    var normalizedScript: PromptScript { PromptScript(script) }
    var canStart: Bool {
        if let active = activeScript {
            let usesBodyOnlyFlow = displayMode == .talkingPoints
                || (sessionMode == .record && multiTakeEnabled && !effectiveFilmAllHookVariants)
            if usesBodyOnlyFlow {
                return active.pages.contains { $0.contains(where: { !$0.isWhitespace }) }
            }
            return active.hasPlayableContent
        }
        return script.contains(where: { !$0.isWhitespace })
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

    var activePageTitles: [String] {
        activeScript?.pageTitles ?? []
    }

    var activeHookVariants: [String] {
        activeScript?.hookVariants ?? []
    }

    var activeHookVariantIndex: Int {
        activeScript?.clampedActiveHookVariantIndex ?? 0
    }

    var activeHookText: String? {
        activeScript?.activeHookText
    }

    var nonEmptyHookVariantCount: Int {
        activeScript?.nonEmptyHookVariantCount ?? 0
    }

    var canFilmAllHookVariants: Bool {
        displayMode == .teleprompter && nonEmptyHookVariantCount >= 2
    }

    var effectiveFilmAllHookVariants: Bool {
        filmAllHookVariants && canFilmAllHookVariants
    }

    func titleForActivePage(at index: Int) -> String? {
        guard index >= 0, index < activePageTitles.count else { return nil }
        let trimmed = activePageTitles[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var activeTargetWPM: Int {
        activeScript?.targetWPM ?? effectiveBaselineWPM
    }

    var activePreset: CreatorPreset? {
        activeScript?.presetID.map { CreatorPreset.preset(for: $0) }
    }

    var scriptMetrics: ScriptMetrics {
        ScriptMetrics.measure(
            activeHook: activeHookText,
            pages: activePages,
            wordsPerMinute: activeTargetWPM
        )
    }

    var defaultImportOptions: ScriptImportOptions {
        ScriptImportOptions(
            splitMarkdownHeadings: splitMarkdownOnHeadings,
            headingSplitLevel: markdownHeadingSplitLevel,
            preserveBoldEmphasis: true
        )
    }

    var validFolderIDs: Set<UUID> {
        Set(folders.map(\.id))
    }

    var availableTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in scripts {
            for tag in item.tags {
                let key = tag.lowercased()
                if seen.insert(key).inserted {
                    result.append(tag)
                }
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    func folder(for item: DanteScript) -> DanteFolder? {
        guard let fid = item.folderID else { return nil }
        return folders.first { $0.id == fid }
    }

    func scriptCount(for filter: ScriptFolderFilter) -> Int {
        let validIDs = validFolderIDs
        switch filter {
        case .all:
            return scripts.count
        case .unfiled:
            return scripts.filter { item in
                guard let fid = item.folderID else { return true }
                return !validIDs.contains(fid)
            }.count
        case .folder(let folderID):
            return scripts.filter { $0.folderID == folderID }.count
        }
    }

    func filteredScripts(query: String = "") -> [DanteScript] {
        ScriptLibraryPersistence.filtered(
            scripts,
            query: query,
            folderFilter: selectedFolderFilter,
            validFolderIDs: validFolderIDs,
            tag: selectedTagFilter
        )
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

    func apply(preset: CreatorPreset, preserveScriptTargetWPM: Bool = false) {
        sessionMode = preset.prefersRecordModeOnIOS ? .record : .read
        if sessionMode == .record {
            cameraEnabled = true
        }
        followMode = preset.prefersWordTracking ? .wordTracking : .classic
        readingPosition = preset.prefersNearCamera ? .nearCamera : .center
        fontSize = preset.prefersLargeFont ? .lg : .sm
        cueBrightness = preset.prefersBrightCues ? .bright : .medium
        scrollSpeed = preset.recommendedScrollWordsPerSecond(forBaseline: calibratedBaselineWPM)
        showSocialSafeZones = preset.prefersSocialSafeZones

        if let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) {
            allScripts[idx].presetID = preset.id
            if !preserveScriptTargetWPM {
                allScripts[idx].targetWPM = effectiveTargetWPM(for: preset)
            }
            allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
            refreshVisibleScripts()
            persistLibrary()
        }
    }

    /// Saves (or resets with `nil`) the creator's personal baseline WPM and propagates
    /// calibrated preset targets across the active script, Classic auto-scroll speed
    /// (when uncustomized), and uncustomized default-target library scripts in a single O(N) pass.
    @discardableResult
    func applyCalibratedBaselineWPM(_ newBaselineWPM: Int?) -> Set<UUID> {
        let previousBaseline = calibratedBaselineWPM
        let sanitizedNew = newBaselineWPM.map(ScriptMetrics.clampedWPM)
        calibratedBaselineWPM = sanitizedNew
        scrollSpeed = PaceCalibrationPolicy.updatedScrollSpeed(
            current: scrollSpeed,
            activePresetID: activeScript?.presetID,
            previousBaselineWPM: previousBaseline,
            newBaselineWPM: sanitizedNew
        )

        let update = PaceCalibrationPolicy.applyingBaselineChange(
            to: allScripts,
            activeScriptID: selectedScriptID,
            previousBaselineWPM: previousBaseline,
            newBaselineWPM: sanitizedNew
        )

        if update.hasChanges {
            allScripts = update.scripts
            refreshVisibleScripts()
            persistLibrary(
                triggerSync: update.shouldTriggerSync,
                immediateDiskWrite: true,
                includeFolders: false
            )
        }
        if iCloudSyncEnabled && !(update.hasChanges && update.shouldTriggerSync) {
            scheduleSync()
        }
        return update.changedIDs
    }

    @discardableResult
    private func applySyncedPaceCalibration(_ synced: SyncedPaceCalibration) -> Bool {
        let merged = SyncedPaceCalibration.merge(local: paceCalibrationPreference, remote: synced)
        guard let merged, !SyncedPaceCalibration.isSyncEquivalent(merged, paceCalibrationPreference) else {
            return false
        }
        let previousBaseline = calibratedBaselineWPM
        isApplyingSyncedCalibration = true
        calibratedBaselineWPM = merged.baselineWPM
        calibratedBaselineUpdatedAt = merged.updatedAt
        isApplyingSyncedCalibration = false
        PaceCalibrationPolicy.storePreference(
            merged,
            in: defaults,
            valueKey: Key.calibratedBaselineWPM,
            updatedAtKey: Key.calibratedBaselineUpdatedAt
        )
        guard previousBaseline != calibratedBaselineWPM else { return false }
        scrollSpeed = PaceCalibrationPolicy.updatedScrollSpeed(
            current: scrollSpeed,
            activePresetID: activeScript?.presetID,
            previousBaselineWPM: previousBaseline,
            newBaselineWPM: calibratedBaselineWPM
        )
        let update = PaceCalibrationPolicy.applyingBaselineChange(
            to: allScripts,
            activeScriptID: nil,
            previousBaselineWPM: previousBaseline,
            newBaselineWPM: calibratedBaselineWPM
        )
        if update.hasChanges {
            allScripts = update.scripts
            refreshVisibleScripts()
            persistLibrary(
                triggerSync: false,
                immediateDiskWrite: true,
                includeFolders: false
            )
        }
        return true
    }

    func applyCaptureRigSettings(_ settings: CaptureRigSettings) {
        captureResolution = settings.resolution
        captureFrameRate = settings.frameRate
        preferredAudioInputUID = settings.preferredAudioInputUID
        showSocialSafeZones = settings.showSocialSafeZones
        showRuleOfThirdsGrid = settings.showRuleOfThirdsGrid
    }

    // MARK: - Pronunciation Dictionary CRUD & Sync

    func savePronunciationDictionary(_ updated: PronunciationDictionary) {
        pronunciationStore.save(updated)
        if iCloudSyncEnabled {
            scheduleSync()
        }
    }

    func upsertPronunciationEntry(
        _ entry: PronunciationEntry,
        replacingID: UUID? = nil,
        mergeAliasesOnly: Bool = false
    ) {
        pronunciationStore.upsert(
            entry,
            replacingID: replacingID,
            mergeAliasesOnly: mergeAliasesOnly
        )
        if iCloudSyncEnabled {
            scheduleSync()
        }
    }

    func deletePronunciationEntry(id: UUID) {
        pronunciationStore.deleteEntry(id: id)
        if iCloudSyncEnabled {
            scheduleSync()
        }
    }

    // MARK: - Composite CloudKit & Bonjour LAN Sync

    func startCloudSyncOnLaunch() async {
        guard isCloudKitSyncPermitted else { return }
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
                let snippetBudget = StudioRemotePayloadValidator.remainingSnippetByteBudget(forScripts: allScripts)
                let boundedSnippets = StudioSnippetLibrary.lanOutboundSnapshot(
                    from: allSnippets,
                    maxCount: StudioBonjour.maxSyncSnippetCount,
                    maxBytes: snippetBudget
                )
                let rawMerged = try await lanSyncBridge.syncLibrary(
                    localScripts: allScripts,
                    localSnippets: boundedSnippets
                )
                switch StudioRemotePayloadValidator.validateSyncPayload(
                    scripts: rawMerged.scripts,
                    snippets: rawMerged.snippets
                ) {
                case .success(let sanitized):
                    _ = applyMergedScripts(
                        sanitized.scripts,
                        hardDeletedIDs: [],
                        enqueueCloudThumbnailDeletes: true
                    )
                    if let remoteSnippets = sanitized.snippets {
                        _ = applyMergedSnippets(remoteSnippets, enforceLANBounds: true)
                    }
                    lastLANSyncAt = Date()
                case .failure(let validationError):
                    lastLANSyncError = validationError.localizedDescription
                }
            } catch {
                lastLANSyncError = error.localizedDescription
            }
        }

        if isCloudKitSyncPermitted {
            await syncWithCloud()
        }
    }

    func syncWithCloud() async {
        guard isCloudKitSyncPermitted else { return }
        if isSyncing {
            needsFollowUpSync = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }

        repeat {
            needsFollowUpSync = false
            let cloudKitAllowed = isCloudKitSyncPermitted
            lastCloudSyncAttemptAt = Date()
            if let syncedPace = await paceCalibrationSyncCoordinator.synchronize(
                local: paceCalibrationPreference,
                enabled: cloudKitAllowed
            ) {
                _ = applySyncedPaceCalibration(syncedPace)
            }
            let merged = await syncCoordinator.synchronize(
                scriptsProvider: { [weak self] in self?.allScripts ?? [] },
                foldersProvider: { [weak self] in self?.allFolders ?? [] },
                snippetsProvider: { [weak self] in self?.allSnippets ?? [] },
                enabled: cloudKitAllowed
            )
            let scriptsChanged = applyMergedScripts(
                merged.scripts,
                hardDeletedIDs: syncCoordinator.lastHardDeletedIDs
            )
            let localFolderEdited = applyMergedFolders(merged.folders)
            let pronunciationLocalWon = await pronunciationStore.syncWithCloud(enabled: cloudKitAllowed)
            let snippetOutcome = applyMergedSnippets(merged.snippets, enforceLANBounds: false)
            if (localFolderEdited || snippetOutcome.localWon || (scriptsChanged && merged.scripts != allScripts) || pronunciationLocalWon)
                && isCloudKitSyncPermitted {
                needsFollowUpSync = true
            }
        } while needsFollowUpSync
    }

    func handleRemoteCloudKitNotification() async -> BackgroundPullResult {
        guard isCloudKitSyncPermitted else { return .noData }
        lastCloudSyncAttemptAt = Date()
        var paceDidChange = false
        if let syncedPace = await paceCalibrationSyncCoordinator.pullRemote(
            local: paceCalibrationPreference,
            enabled: true
        ) {
            paceDidChange = applySyncedPaceCalibration(syncedPace)
        }
        let outcome = await syncCoordinator.pullRemoteChanges(
            snapshotProvider: { [weak self] in self?.allScripts ?? [] },
            enabled: true
        )
        let scriptsChanged = applyMergedScripts(
            outcome.scripts,
            hardDeletedIDs: syncCoordinator.lastHardDeletedIDs
        )
        let pronResult = await pronunciationStore.pullRemoteChanges(enabled: true)
        let remoteSnippets = await syncCoordinator.fetchCachedRemoteSnippets()
        let snippetsChanged: Bool
        if !remoteSnippets.isEmpty {
            snippetsChanged = applyMergedSnippets(remoteSnippets, enforceLANBounds: false).didChange
        } else {
            snippetsChanged = false
        }
        let didChange = scriptsChanged || snippetsChanged
        if (didChange || paceDidChange) && lanSyncEnabled && lanSyncBridge.isLANSyncReady {
            scheduleLANSync(delayMilliseconds: 300)
        }
        if outcome.result == .newData || pronResult == .newData || snippetsChanged || paceDidChange {
            return .newData
        }
        if outcome.result == .failed || pronResult == .failed {
            return .failed
        }
        return .noData
    }

    // MARK: - Studio Snippets CRUD

    var allSnippetsSnapshot: [StudioSnippet] {
        allSnippets
    }

    var outboundSnippetsForSync: [StudioSnippet] {
        StudioSnippetLibrary.syncableOutboundSnapshot(from: allSnippets)
    }

    func filteredSnippets(query: String) -> [StudioSnippet] {
        StudioSnippet.filtered(snippets, query: query)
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
            persistLibrary()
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
            persistLibrary()
            return .success(())
        }
    }

    func deleteSnippet(id: UUID) {
        let updatedAll = StudioSnippetLibrary.softDelete(in: allSnippets, id: id)
        guard updatedAll != allSnippets else { return }
        allSnippets = updatedAll
        snippets = StudioSnippetLibrary.visible(allSnippets)
        persistLibrary()
    }

    @discardableResult
    private func applyMergedSnippets(
        _ incomingSnippets: [StudioSnippet],
        enforceLANBounds: Bool
    ) -> StudioSnippetMergeOutcome {
        let outcome = StudioSnippetLibrary.reconcileMerged(
            local: allSnippets,
            incoming: incomingSnippets,
            maxCount: enforceLANBounds ? StudioBonjour.maxSyncSnippetCount : nil
        )
        if outcome.didChange {
            allSnippets = outcome.allSnippets
            snippets = outcome.visibleSnippets
            persistLibrary(triggerSync: false)
        }
        return outcome
    }

    func handleCloudAccountChanged() async {
        await paceCalibrationSyncCoordinator.handleAccountChanged()
        await syncCoordinator.handleAccountChanged()
        await pronunciationStore.handleCloudAccountChanged()
        await startCloudSyncOnLaunch()
    }

    func handleSceneDidBecomeActive() async {
        localFileSync.recheckActiveLink()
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
        let coordinator = localFileSync
        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "LocalFileSyncFlush") {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }
        Task { @MainActor in
            await coordinator.handleEnterBackground()
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }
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
            persistLibrary(triggerSync: false)
        }
        return localWonFolder
    }

    @discardableResult
    private func applyMergedScripts(
        _ incoming: [DanteScript],
        hardDeletedIDs: Set<UUID>,
        enqueueCloudThumbnailDeletes: Bool = false
    ) -> Bool {
        // Re-merge against live local scripts so edits typed during async I/O are never lost.
        let previousActive = activeScript
        let previousAll = allScripts
        let previousPurgedIDs = Set(previousAll.filter(\.isPermanentlyDeleted).map(\.id))
        let incomingByID = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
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

        let expiredIDs = ScriptTrashOperations.expiredTombstoneIDs(previous: previousAll, current: nextAll)
        let newlyPurgedIDs = Set(nextAll.compactMap { script -> UUID? in
            guard script.isPermanentlyDeleted, !previousPurgedIDs.contains(script.id) else { return nil }
            return script.id
        })
        let rehearsalPurgeIDs = hardDeletedIDs.union(expiredIDs).union(newlyPurgedIDs)
        if !rehearsalPurgeIDs.isEmpty {
            RehearsalSessionStore.purgeInBackground(scriptIDs: rehearsalPurgeIDs)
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
        scripts = visible
        recentlyDeletedScripts = ScriptTrashOperations.recentlyDeletedItems(from: nextAll)
        variantGroupIndex = ScriptLanguageVariants.buildVariantIndex(from: visible)

        if !droppedThumbnails.isEmpty {
            pruneUnreferencedThumbnails(
                immediatePurgeIDs: purgedScriptThumbnails,
                enqueueCloudDelete: enqueueCloudThumbnailDeletes && !purgedScriptThumbnails.isEmpty
            )
        }
        if let active = visible.first(where: { $0.id == selectedScriptID }) {
            let clamped = max(0, min(selectedPageIndex, max(0, active.pages.count - 1)))
            selectedPageIndex = clamped
            defaults.set(clamped, forKey: Key.selectedPageIndex)
            let nextText = active.pages.isEmpty ? "" : active.pages[clamped]
            if script != nextText {
                isSynchronizingLibrary = true
                script = nextText
                isSynchronizingLibrary = false
            }
        } else if let fallback = ScriptLanguageVariants.nextSelectionAfterDeleting(
            deletedScript: previousActive,
            remainingVisible: visible
        ) {
            selectScript(fallback)
        }

        persistLibrary(triggerSync: false)
        let previousPagesByID = Dictionary(previousAll.map { ($0.id, $0.pages) }, uniquingKeysWith: { _, latest in latest })
        let liveIDs = Set(visible.map(\.id))
        let changedIDs = Set(visible.compactMap { item -> UUID? in
            previousPagesByID[item.id] != item.pages ? item.id : nil
        })
        localFileSync.handleLibraryScriptsMerged(liveScriptIDs: liveIDs, changedScriptIDs: changedIDs)
        return true
    }

    private func refreshVisibleScripts() {
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        recentlyDeletedScripts = ScriptTrashOperations.recentlyDeletedItems(from: allScripts)
        variantGroupIndex = ScriptLanguageVariants.buildVariantIndex(from: scripts)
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
    func groupedSections(matchedScripts: [DanteScript]) -> ScriptLibraryGroupedSections {
        ScriptLanguageVariants.groupedSections(
            matchedScripts: matchedScripts,
            allActiveScripts: scripts,
            selectedScriptID: selectedScriptID,
            fallbackLocale: speechLocaleIdentifier,
            prebuiltIndex: variantGroupIndex
        )
    }

    private func refreshVisibleFolders() {
        allFolders = ScriptLibraryPersistence.sortedFolders(allFolders)
        folders = allFolders.filter { !$0.isDeleted }
    }

    // MARK: - Folders (Non-Destructive Delete)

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
        refreshVisibleFolders()
        persistLibrary()
        return folder
    }

    func renameFolder(id: UUID, to newName: String) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        allFolders[idx].name = trimmed
        allFolders[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allFolders[idx].syncTimestamp)
        refreshVisibleFolders()
        persistLibrary()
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
        refreshVisibleFolders()
        persistLibrary()
    }

    /// Soft-deletes ONLY the `DanteFolder` tombstone; member scripts stay untouched and appear as Unfiled.
    func deleteFolder(id: UUID) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let now = DanteScript.nextMonotonicTimestamp(after: allFolders[idx].syncTimestamp)
        allFolders[idx].deletedAt = now
        allFolders[idx].updatedAt = now
        folders = allFolders.filter { !$0.isDeleted }
        if selectedFolderFilter == .folder(id) {
            selectedFolderFilter = .all
        }
        persistLibrary()
    }

    // MARK: - Creator Script Library & Multi-Page Management

    @discardableResult
    func createNewScript(
        title: String = "Untitled Script",
        text: String = "",
        pages: [String]? = nil,
        presetID: CreatorPresetID? = nil,
        targetWPM: Int? = nil,
        folderID: UUID? = nil,
        tags: [String] = [],
        pageTitles: [String] = []
    ) -> DanteScript {
        let resolvedPages = (pages?.isEmpty == false) ? pages! : [text]
        let resolvedFolderID: UUID?
        if let folderID {
            resolvedFolderID = validFolderIDs.contains(folderID) ? folderID : nil
        } else if case .folder(let activeFolderID) = selectedFolderFilter,
                  validFolderIDs.contains(activeFolderID) {
            resolvedFolderID = activeFolderID
        } else {
            resolvedFolderID = nil
        }
        let resolvedPresetID = presetID ?? activePreset?.id
        let resolvedWPM = targetWPM ?? effectiveTargetWPM(for: resolvedPresetID)
        let newEntry = DanteScript(
            title: title,
            pages: resolvedPages,
            presetID: resolvedPresetID,
            targetWPM: ScriptMetrics.clampedWPM(resolvedWPM),
            folderID: resolvedFolderID,
            tags: tags,
            pageTitles: pageTitles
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
            targetWPM: effectiveTargetWPM(for: preset),
            folderID: activeFolderFilterID
        )
        allScripts.insert(newEntry, at: 0)
        refreshVisibleScripts()
        selectScript(newEntry)
        apply(preset: preset)
        return newEntry
    }

    private var activeFolderFilterID: UUID? {
        if case .folder(let id) = selectedFolderFilter, validFolderIDs.contains(id) {
            return id
        }
        return nil
    }

    func selectScript(_ entry: DanteScript) {
        let isDifferentScript = selectedScriptID != entry.id
        if isDifferentScript && diskSaveTask != nil {
            flushPendingDiskSave(includeFolders: false, includeSnippets: false)
        }
        selectedScriptID = entry.id
        defaults.set(entry.id.uuidString, forKey: Key.selectedScriptID)
        if isDifferentScript {
            selectedPageIndex = 0
            filmAllHookVariants = false
        } else {
            selectedPageIndex = max(0, min(selectedPageIndex, max(0, entry.pages.count - 1)))
            if entry.nonEmptyHookVariantCount < 2 {
                filmAllHookVariants = false
            }
        }
        defaults.set(selectedPageIndex, forKey: Key.selectedPageIndex)
        let nextText = entry.pages.indices.contains(selectedPageIndex) ? entry.pages[selectedPageIndex] : ""
        if script != nextText {
            isSynchronizingLibrary = true
            script = nextText
            isSynchronizingLibrary = false
        }
        if isDifferentScript {
            localFileSync.setActiveScript(entry.id)
        }
    }

    func selectPage(at index: Int) {
        guard let active = activeScript else { return }
        let clamped = max(0, min(index, max(0, active.pages.count - 1)))
        selectedPageIndex = clamped
        defaults.set(clamped, forKey: Key.selectedPageIndex)
        isSynchronizingLibrary = true
        script = active.pages[clamped]
        isSynchronizingLibrary = false
    }

    func addPage(text: String = "") {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        let mutatedID = allScripts[idx].id
        allScripts[idx].pages.append(text)
        if !allScripts[idx].pageTitles.isEmpty {
            while allScripts[idx].pageTitles.count < allScripts[idx].pages.count {
                allScripts[idx].pageTitles.append("")
            }
        }
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        let newIndex = allScripts[idx].pages.count - 1
        refreshVisibleScripts()
        selectedPageIndex = newIndex
        defaults.set(newIndex, forKey: Key.selectedPageIndex)
        isSynchronizingLibrary = true
        script = text
        isSynchronizingLibrary = false
        persistLibrary()
        didMutateLocalPages(for: mutatedID)
    }

    func removePage(at index: Int) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }),
              allScripts[idx].pages.count > 1,
              allScripts[idx].pages.indices.contains(index) else { return }
        let mutatedID = allScripts[idx].id
        allScripts[idx].pages.remove(at: index)
        if index < allScripts[idx].pageTitles.count {
            allScripts[idx].pageTitles.remove(at: index)
        }
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        let nextIndex = max(0, min(selectedPageIndex, allScripts[idx].pages.count - 1))
        let nextText = allScripts[idx].pages[nextIndex]
        refreshVisibleScripts()
        selectedPageIndex = nextIndex
        defaults.set(nextIndex, forKey: Key.selectedPageIndex)
        isSynchronizingLibrary = true
        script = nextText
        isSynchronizingLibrary = false
        persistLibrary()
        didMutateLocalPages(for: mutatedID)
    }

    func moveScript(scriptID: UUID, toFolderID folderID: UUID?) {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }) else { return }
        let validated = folderID.flatMap { validFolderIDs.contains($0) ? $0 : nil }
        guard allScripts[idx].folderID != validated else { return }
        allScripts[idx].folderID = validated
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        refreshVisibleScripts()
        persistLibrary()
    }

    func updateTags(scriptID: UUID, tags: [String]) {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }) else { return }
        let normalized = DanteScript.normalizedTags(tags)
        guard allScripts[idx].tags != normalized else { return }
        allScripts[idx].tags = normalized
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        refreshVisibleScripts()
        persistLibrary()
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
        let copy = ScriptLanguageVariants.makeDuplicate(of: existing, validFolderIDs: validFolderIDs)
        allScripts.insert(copy, at: 0)
        refreshVisibleScripts()
        selectScript(copy)
        persistLibrary()
        return copy
    }

    func deleteScript(scriptID: UUID) {
        thumbnailAttachGenerationByScriptID[scriptID, default: 0] &+= 1
        guard let deletedSnapshot = ScriptTrashOperations.softDelete(id: scriptID, in: &allScripts) else {
            return
        }
        refreshVisibleScripts()
        if selectedScriptID == scriptID,
           let next = ScriptLanguageVariants.nextSelectionAfterDeleting(
            deletedScript: deletedSnapshot,
            remainingVisible: scripts
           ) {
            selectScript(next)
        }
        persistLibrary()
        if localFileSync.isLinked(scriptID) {
            localFileSync.cancelPendingWriteBack(for: scriptID)
            Task { @MainActor [weak self] in
                await self?.localFileSync.unlinkScript(scriptID, flushPendingWrite: false)
            }
        }
    }

    @discardableResult
    func restoreScript(scriptID: UUID) -> ScriptRestoreOutcome {
        let outcome = ScriptTrashOperations.restore(
            id: scriptID,
            in: &allScripts,
            validFolderIDs: validFolderIDs,
            fallbackLocale: speechLocaleIdentifier
        )
        guard let restored = outcome.restoredScript else { return outcome }
        refreshVisibleScripts()
        selectScript(restored)
        persistLibrary()
        return outcome
    }

    func permanentlyDeleteScript(scriptID: UUID) {
        thumbnailAttachGenerationByScriptID[scriptID, default: 0] &+= 1
        let purgedAssetID = allScripts
            .first(where: { $0.id == scriptID && !$0.isPermanentlyDeleted })?
            .normalizedPackaging?.thumbnailAssetID
        let purged = ScriptTrashOperations.permanentlyDelete(ids: [scriptID], in: &allScripts)
        guard !purged.isEmpty else { return }
        refreshVisibleScripts()
        persistLibrary()
        if let purgedAssetID {
            pruneUnreferencedThumbnails(
                immediatePurgeIDs: [purgedAssetID],
                enqueueCloudDelete: true
            )
        }
        RehearsalSessionStore.purgeInBackground(scriptIDs: purged)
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
        refreshVisibleScripts()
        persistLibrary()
        if !candidateAssets.isEmpty {
            pruneUnreferencedThumbnails(
                immediatePurgeIDs: candidateAssets,
                enqueueCloudDelete: true
            )
        }
        RehearsalSessionStore.purgeInBackground(scriptIDs: purged)
    }

    // MARK: - Title & Thumbnail Packaging Scratchpad (`#44`)

    var activePackagingSnapshot: PackagingReferenceSnapshot {
        PackagingReferenceSnapshot(packaging: activeScript?.normalizedPackaging)
    }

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
        renameScript(scriptID: selectedScriptID, to: clean)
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
                enabled: self.isCloudKitSyncPermitted,
                keepingReferencedIDs: keeping
            )
        }
    }

    func handleMemoryWarning() {
        let store = thumbnailStore
        Task {
            await store.evictAllMemoryCaches()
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
                flushPendingDiskSave(includeFolders: false, includeSnippets: false)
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

        // Fast path (`PERF-3`): update visible `scripts` and `variantGroupIndex` in place
        // when the script already leads its pinned/unpinned partition and folder didn't change.
        let visibleIdx = scripts.firstIndex(where: { $0.id == scriptID })
        let needsResort: Bool = {
            guard let vIdx = visibleIdx else { return true }
            if vIdx == 0 { return false }
            let prev = scripts[vIdx - 1]
            return prev.isPinned == candidate.isPinned
        }()
        if needsResort || folderChanged {
            refreshVisibleScripts()
        } else if let visibleIdx {
            scripts[visibleIdx] = candidate
            if let groupID = ScriptLanguageVariants.validatedGroupID(candidate.linkedVariantGroupID),
               var bucket = variantGroupIndex[groupID],
               let bucketIdx = bucket.firstIndex(where: { $0.id == candidate.id }) {
                bucket[bucketIdx] = candidate
                variantGroupIndex[groupID] = bucket
            }
        } else {
            refreshVisibleScripts()
        }

        persistLibrary(
            triggerSync: true,
            immediateDiskWrite: immediateDiskWrite,
            includeFolders: false,
            includeSnippets: false
        )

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

    // MARK: - Linked Multi-Language Variants (#43)

    /// Creates (or selects an existing deduplicated) linked language variant on `sourceID`
    /// without altering the creator's global `speechLocaleIdentifier`.
    @discardableResult
    func createLanguageVariant(
        from sourceID: UUID,
        localeIdentifier: String
    ) -> ScriptVariantCreateOutcome {
        let outcome = ScriptLanguageVariants.createVariant(
            in: &allScripts,
            sourceID: sourceID,
            localeIdentifier: localeIdentifier,
            fallbackSourceLocale: speechLocaleIdentifier,
            validFolderIDs: validFolderIDs
        )
        switch outcome {
        case .created(let variant, let sourceStampedLocale):
            let suppressedCode = ScriptLanguageVariants.primaryLanguageCode(sourceStampedLocale)
            if !suppressedCode.isEmpty {
                pendingSuppressedLanguageForScript = (variant.id, suppressedCode)
            }
            refreshVisibleScripts()
            selectScript(variant)
            persistLibrary()
        case .existing(let existing):
            selectScript(existing)
        case .groupLimitReached, .invalidLocale, .sourceNotFound:
            break
        }
        return outcome
    }

    /// Consumes a one-shot scaffold language suppression seeded when creating a linked variant,
    /// ensuring `.onChange(of: effectiveSpeechLocaleIdentifier)` does not wipe it immediately (`#43`).
    func consumePendingSuppressedLanguage(for scriptID: UUID) -> String? {
        guard let pending = pendingSuppressedLanguageForScript else { return nil }
        pendingSuppressedLanguageForScript = nil
        return pending.scriptID == scriptID ? pending.languageCode : nil
    }

    /// Finds a linked sibling variant matching `detectedLocaleIdentifier` on the active script (`#43`).
    func matchingSiblingVariant(for detectedLocaleIdentifier: String) -> DanteScript? {
        guard let active = activeScript else { return nil }
        return ScriptLanguageVariants.matchingSiblingVariant(
            for: active,
            detectedLocaleIdentifier: detectedLocaleIdentifier,
            in: linkedVariants(for: active)
        )
    }

    /// Detaches a script from its `linkedVariantGroupID` without mutating siblings.
    @discardableResult
    func unlinkLanguageVariant(scriptID: UUID) -> Bool {
        guard ScriptLanguageVariants.unlinkVariant(id: scriptID, in: &allScripts) else { return false }
        refreshVisibleScripts()
        persistLibrary()
        return true
    }

    func togglePinForGroup(representativeID: UUID, targetPinned: Bool) {
        guard ScriptLanguageVariants.setPinnedForGroup(
            representativeID: representativeID,
            isPinned: targetPinned,
            in: &allScripts
        ) else { return }
        refreshVisibleScripts()
        persistLibrary()
    }

    func moveGroupToFolder(representativeID: UUID, toFolderID folderID: UUID?) {
        guard ScriptLanguageVariants.moveGroupToFolder(
            representativeID: representativeID,
            folderID: folderID,
            validFolderIDs: validFolderIDs,
            in: &allScripts
        ) else { return }
        refreshVisibleScripts()
        persistLibrary()
    }

    func setActiveTargetWPM(_ wpm: Int) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        allScripts[idx].targetWPM = ScriptMetrics.clampedWPM(wpm)
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        refreshVisibleScripts()
        persistLibrary()
    }

    func updatePages(_ updatedPages: [String], forScriptID targetScriptID: UUID? = nil) {
        let normalized = updatedPages.isEmpty ? [""] : updatedPages
        let resolvedID = targetScriptID ?? selectedScriptID
        if let idx = allScripts.firstIndex(where: { $0.id == resolvedID }) {
            if allScripts[idx].pages != normalized {
                allScripts[idx].pages = normalized
                allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
                refreshVisibleScripts()
                persistLibrary(triggerSync: true, immediateDiskWrite: true)
                didMutateLocalPages(for: resolvedID)
            }
        }
        if resolvedID == selectedScriptID {
            let clamped = max(0, min(selectedPageIndex, normalized.count - 1))
            let nextSelected = normalized[clamped]
            if script != nextSelected {
                isSynchronizingLibrary = true
                script = nextSelected
                isSynchronizingLibrary = false
            }
        }
    }

    // MARK: - A/B Hook Variants (Issue #32)

    @discardableResult
    func addHookVariant(initialText: String = "") -> Bool {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return false }
        var candidate = allScripts[idx]
        guard candidate.addHookVariant(initialText) != nil else { return false }
        guard candidate.estimatedPayloadUTF8Bytes <= StudioBonjour.maxSingleScriptBytes else { return false }
        candidate.updatedAt = DanteScript.nextMonotonicTimestamp(after: candidate.syncTimestamp)
        allScripts[idx] = candidate
        refreshVisibleScripts()
        persistLibrary(triggerSync: true, immediateDiskWrite: true)
        return true
    }

    @discardableResult
    func updateHookVariant(at index: Int, text: String, immediateDiskWrite: Bool = false) -> Bool {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return false }
        var candidate = allScripts[idx]
        guard candidate.updateHookVariant(at: index, text: text) else { return false }
        guard candidate.estimatedPayloadUTF8Bytes <= StudioBonjour.maxSingleScriptBytes else { return false }
        candidate.updatedAt = DanteScript.nextMonotonicTimestamp(after: candidate.syncTimestamp)
        allScripts[idx] = candidate
        if candidate.nonEmptyHookVariantCount < 2 {
            filmAllHookVariants = false
        }
        refreshVisibleScripts()
        persistLibrary(triggerSync: true, immediateDiskWrite: immediateDiskWrite)
        return true
    }

    @discardableResult
    func removeHookVariant(at index: Int) -> Bool {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return false }
        var candidate = allScripts[idx]
        guard candidate.removeHookVariant(at: index) else { return false }
        candidate.updatedAt = DanteScript.nextMonotonicTimestamp(after: candidate.syncTimestamp)
        allScripts[idx] = candidate
        if candidate.nonEmptyHookVariantCount < 2 {
            filmAllHookVariants = false
        }
        refreshVisibleScripts()
        persistLibrary(triggerSync: true, immediateDiskWrite: true)
        return true
    }

    @discardableResult
    func selectHookVariant(at index: Int) -> Bool {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return false }
        var candidate = allScripts[idx]
        guard candidate.selectHookVariant(at: index) else { return false }
        candidate.updatedAt = DanteScript.nextMonotonicTimestamp(after: candidate.syncTimestamp)
        allScripts[idx] = candidate
        refreshVisibleScripts()
        persistLibrary(triggerSync: true, immediateDiskWrite: true)
        return true
    }

    /// Targeted single-hook compare-and-swap update for mid-take inline edits so concurrent
    /// CloudKit/LAN edits to sibling hook variants or deleted tombstones are never clobbered.
    @discardableResult
    func updateHookVariant(
        scriptID targetScriptID: UUID?,
        at variantIndex: Int,
        replacing expectedText: String,
        with newText: String
    ) -> Bool {
        let resolvedID = targetScriptID ?? selectedScriptID
        guard let idx = allScripts.firstIndex(where: { $0.id == resolvedID && !$0.isDeleted }),
              allScripts[idx].hookVariants.indices.contains(variantIndex) else {
            return false
        }
        let currentNormalized = PromptInlineEditor.normalizeLineEndings(allScripts[idx].hookVariants[variantIndex])
        let expectedNormalized = PromptInlineEditor.normalizeLineEndings(expectedText)
        guard currentNormalized == expectedNormalized else { return false }
        guard allScripts[idx].hookVariants[variantIndex] != newText else { return true }
        var candidate = allScripts[idx]
        candidate.hookVariants[variantIndex] = newText
        guard candidate.estimatedPayloadUTF8Bytes <= StudioBonjour.maxSingleScriptBytes else { return false }
        candidate.updatedAt = DanteScript.nextMonotonicTimestamp(after: candidate.syncTimestamp)
        allScripts[idx] = candidate
        if resolvedID == selectedScriptID && candidate.nonEmptyHookVariantCount < 2 {
            filmAllHookVariants = false
        }
        refreshVisibleScripts()
        persistLibrary(triggerSync: true, immediateDiskWrite: true)
        return true
    }

    /// Persists hook variant array updates back to the matching non-deleted script.
    func updateHookVariants(_ updatedHooks: [String], forScriptID targetScriptID: UUID? = nil) {
        let resolvedID = targetScriptID ?? selectedScriptID
        guard let idx = allScripts.firstIndex(where: { $0.id == resolvedID && !$0.isDeleted }) else { return }
        let bounded = Array(updatedHooks.prefix(DanteScript.maxHookVariantsCount))
        var candidate = allScripts[idx]
        candidate.hookVariants = bounded
        candidate.activeHookVariantIndex = DanteScript.clampedHookVariantIndex(
            candidate.activeHookVariantIndex,
            count: bounded.count
        )
        guard candidate.estimatedPayloadUTF8Bytes <= StudioBonjour.maxSingleScriptBytes else { return }
        guard allScripts[idx].hookVariants != bounded else { return }
        candidate.updatedAt = DanteScript.nextMonotonicTimestamp(after: candidate.syncTimestamp)
        allScripts[idx] = candidate
        if resolvedID == selectedScriptID && candidate.nonEmptyHookVariantCount < 2 {
            filmAllHookVariants = false
        }
        refreshVisibleScripts()
        persistLibrary(triggerSync: true, immediateDiskWrite: true)
    }

    /// Strict `#103` locale precedence: `script.localeIdentifier ?? globalSpeechLocale`.
    var effectiveSpeechLocaleIdentifier: String {
        LocalizedNarrationCoordinator.effectiveLocale(
            scriptLocaleIdentifier: activeScript?.localeIdentifier,
            globalSpeechLocale: speechLocaleIdentifier
        )
    }

    /// Sets the active script's locale without mutating the creator's global default (`#103`, `#43`).
    @discardableResult
    func setActiveLocaleIdentifier(_ localeIdentifier: String?) -> ScriptLocaleUpdateOutcome {
        let outcome = ScriptLanguageVariants.setLocale(
            localeIdentifier,
            for: selectedScriptID,
            in: &allScripts
        )
        if case .updated = outcome {
            refreshVisibleScripts()
            persistLibrary()
        }
        return outcome
    }

    /// Imports `.md`, `.docx`, `.rtf`, `.txt`, `.pptx`, or `.key` off the main actor and stores
    /// the resulting multi-page script (with chapter/slide titles) into the library.
    @discardableResult
    func importDocument(
        from url: URL,
        options: ScriptImportOptions? = nil,
        folderID: UUID? = nil
    ) async throws -> DanteScript {
        let resolvedOptions = options ?? defaultImportOptions
        let document = try await Task.detached(priority: .userInitiated) {
            try await ScriptImporter.importDocument(from: url, options: resolvedOptions)
        }.value
        return createNewScript(
            title: document.title,
            pages: document.pages,
            presetID: document.suggestedPresetID ?? activePreset?.id,
            folderID: folderID,
            pageTitles: document.pageTitles
        )
    }

    /// Commits a pre-converted web article import result into the library, honoring explicit
    /// `Unfiled` (`folderID == nil`) selection and opt-in Talking Points display mode switch (`Issue #40`).
    @discardableResult
    func importArticle(
        from result: URLImportedScriptResult,
        folderID: UUID? = nil,
        switchToTalkingPointsIfOptedIn: Bool = false
    ) -> DanteScript {
        let resolvedFolderID: UUID? = folderID.flatMap { validFolderIDs.contains($0) ? $0 : nil }
        let resolvedPresetID = activePreset?.id
        let resolvedWPM = effectiveTargetWPM(for: resolvedPresetID)
        let newEntry = DanteScript(
            title: result.title,
            pages: result.pages.isEmpty ? [""] : result.pages,
            presetID: resolvedPresetID,
            targetWPM: ScriptMetrics.clampedWPM(resolvedWPM),
            folderID: resolvedFolderID,
            tags: [],
            pageTitles: result.pageTitles
        )
        allScripts.insert(newEntry, at: 0)
        refreshVisibleScripts()
        selectScript(newEntry)
        if switchToTalkingPointsIfOptedIn && result.mode == .talkingPoints {
            displayMode = .talkingPoints
        }
        persistLibrary()
        return newEntry
    }

    private func syncScriptTextToActiveLibraryEntry(_ newText: String) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        if allScripts[idx].pages.isEmpty {
            allScripts[idx].pages = [""]
        }
        let clampedPage = max(0, min(selectedPageIndex, allScripts[idx].pages.count - 1))
        selectedPageIndex = clampedPage
        guard allScripts[idx].pages[clampedPage] != newText else { return }
        // Preserve all other pages synced from multi-page macOS scripts.
        allScripts[idx].pages[clampedPage] = newText
        if let fid = allScripts[idx].folderID, !validFolderIDs.contains(fid) {
            allScripts[idx].folderID = nil
        }
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        refreshVisibleScripts()
        persistLibrary(triggerSync: true, immediateDiskWrite: false)
        didMutateLocalPages(for: selectedScriptID)
    }

    private func didMutateLocalPages(for scriptID: UUID) {
        localFileSync.notifyLocalEdit(scriptID: scriptID)
    }

    /// Targeted external linked-file update preserving `presetID`, `targetWPM`, `title`,
    /// `folderID`, `tags`, `isPinned`, `localeIdentifier`, and `speakerVoiceAssignments` (AC-1).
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
        refreshVisibleScripts()

        if scriptID == selectedScriptID {
            let clamped = max(0, min(selectedPageIndex, max(0, normalized.count - 1)))
            selectedPageIndex = clamped
            defaults.set(clamped, forKey: Key.selectedPageIndex)
            let nextText = normalized[clamped]
            if script != nextText {
                isSynchronizingLibrary = true
                script = nextText
                isSynchronizingLibrary = false
            }
            externalReloadRevision &+= 1
        }

        persistLibrary(triggerSync: true, immediateDiskWrite: true)
    }

    private func persistLibrary(
        triggerSync: Bool = true,
        immediateDiskWrite: Bool = true,
        includeFolders: Bool = true,
        includeSnippets: Bool = true
    ) {
        defaults.set(selectedScriptID.uuidString, forKey: Key.selectedScriptID)
        defaults.set(selectedPageIndex, forKey: Key.selectedPageIndex)
        if immediateDiskWrite || filePersistence == nil {
            flushPendingDiskSave(includeFolders: includeFolders, includeSnippets: includeSnippets)
        } else {
            diskSaveTask?.cancel()
            diskSaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self else { return }
                self.diskSaveTask = nil
                self.writeLibraryToStorage(includeFolders: includeFolders, includeSnippets: includeSnippets)
            }
        }
        if triggerSync {
            scheduleSync()
        }
    }

    private func flushPendingDiskSave(
        includeFolders: Bool = true,
        includeSnippets: Bool = true
    ) {
        diskSaveTask?.cancel()
        diskSaveTask = nil
        writeLibraryToStorage(includeFolders: includeFolders, includeSnippets: includeSnippets)
    }

    private func writeLibraryToStorage(
        includeFolders: Bool = true,
        includeSnippets: Bool = true
    ) {
        if let filePersistence {
            // Only remove legacy UserDefaults backup after atomic file write succeeds.
            if filePersistence.save(allScripts) {
                defaults.removeObject(forKey: Key.scriptLibrary)
            }
            if includeFolders {
                filePersistence.saveFolders(allFolders)
            }
            if includeSnippets {
                if snippetsDeferredDueToUnreadableStorage {
                    switch filePersistence.loadSnippetsResult() {
                    case .unreadable:
                        // File is still locked/unreadable (e.g. pre-first-unlock); do not overwrite!
                        break
                    case .loaded(let diskSnippets):
                        let merged = StudioSnippet.merge(local: allSnippets, remote: diskSnippets)
                        allSnippets = merged
                        snippets = StudioSnippetLibrary.visible(merged)
                        snippetsDeferredDueToUnreadableStorage = false
                        filePersistence.saveSnippets(allSnippets)
                    case .missing, .corrupt:
                        snippetsDeferredDueToUnreadableStorage = false
                        filePersistence.saveSnippets(allSnippets)
                    }
                } else {
                    filePersistence.saveSnippets(allSnippets)
                }
            }
        } else {
            if let encoded = try? ScriptLibraryJSONCodec.encode(allScripts) {
                defaults.set(encoded, forKey: Key.scriptLibrary)
            }
            if includeFolders, let encodedFolders = try? ScriptLibraryJSONCodec.encode(allFolders) {
                defaults.set(encodedFolders, forKey: Key.folderLibrary)
            }
            if includeSnippets, let encodedSnippets = try? ScriptLibraryJSONCodec.encode(allSnippets) {
                defaults.set(encodedSnippets, forKey: Key.snippetLibrary)
            }
        }
    }

    private static func loadInitialScripts(
        defaults: UserDefaults,
        filePersistence: ScriptLibraryPersistence?
    ) -> [DanteScript] {
        // File storage is primary on production iOS to avoid the 4 MB UserDefaults ceiling.
        if let filePersistence {
            let fileLoaded = filePersistence.load()
            if !fileLoaded.isEmpty {
                if defaults.data(forKey: Key.scriptLibrary) != nil {
                    defaults.removeObject(forKey: Key.scriptLibrary)
                }
                return fileLoaded
            }
            // One-time migration from legacy UserDefaults blobs to Application Support JSON
            if let data = defaults.data(forKey: Key.scriptLibrary) {
                let migrated = ScriptLibraryJSONCodec.decodeArrayLossy(DanteScript.self, from: data)
                if !migrated.isEmpty {
                    let sorted = ScriptLibraryPersistence.sorted(migrated)
                    if filePersistence.save(sorted) {
                        defaults.removeObject(forKey: Key.scriptLibrary)
                        defaults.removeObject(forKey: Key.script)
                    }
                    return sorted
                }
            }
            if let existingSingleScript = defaults.string(forKey: Key.script) {
                let migrated = [
                    DanteScript(
                        title: "My Script",
                        pages: [existingSingleScript],
                        presetID: .shortsReels,
                        targetWPM: ScriptMetrics.defaultWPM
                    )
                ]
                if filePersistence.save(migrated) {
                    defaults.removeObject(forKey: Key.script)
                }
                return migrated
            }
            return [DanteScript.welcomeScript(forMac: false)]
        }

        if let data = defaults.data(forKey: Key.scriptLibrary) {
            let decoded = ScriptLibraryJSONCodec.decodeArrayLossy(DanteScript.self, from: data)
            if !decoded.isEmpty {
                return ScriptLibraryPersistence.sorted(decoded)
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

    private static func loadInitialFolders(
        defaults: UserDefaults,
        filePersistence: ScriptLibraryPersistence?
    ) -> [DanteFolder] {
        if let filePersistence {
            return filePersistence.loadFolders()
        }
        if let data = defaults.data(forKey: Key.folderLibrary) {
            let decoded = ScriptLibraryJSONCodec.decodeArrayLossy(DanteFolder.self, from: data)
            return ScriptLibraryPersistence.sortedFolders(decoded)
        }
        return []
    }

    private static func loadInitialSnippets(
        defaults: UserDefaults,
        filePersistence: ScriptLibraryPersistence?
    ) -> (all: [StudioSnippet], shouldPersist: Bool, isUnreadable: Bool) {
        if let filePersistence {
            let result = filePersistence.loadSnippetsResult()
            let initData = StudioSnippetLibrary.initialSnippets(from: result)
            return (initData.all, initData.shouldPersist, result == .unreadable)
        }
        if let data = defaults.data(forKey: Key.snippetLibrary) {
            let decoded = ScriptLibraryJSONCodec.decodeArrayLossy(StudioSnippet.self, from: data)
            return (StudioSnippet.sorted(decoded), false, false)
        }
        return (StudioSnippet.sorted(StudioSnippet.starterTemplates), true, false)
    }

    func configuration() -> PromptSessionConfiguration {
        let pages = activePages
        let clampedPage = max(0, min(selectedPageIndex, max(0, pages.count - 1)))
        return PromptSessionConfiguration(
            script: pages[clampedPage],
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
            fallbackSpeechLocaleIdentifier: speechLocaleIdentifier,
            targetWPM: activeTargetWPM,
            scriptTitle: activeScript?.displayTitle ?? "Untitled Take",
            pages: pages,
            pageTitles: activePageTitles,
            initialPageIndex: clampedPage,
            readingMarginPercent: readingMarginPercent,
            lineSpacingMultiplier: lineSpacingMultiplier,
            eyeLineIndicatorStyle: eyeLineIndicatorStyle,
            emphasisColorPreset: emphasisColorPreset,
            preRollDuration: preRollCountdown,
            preRollAudioCueEnabled: preRollAudioCueEnabled,
            captureRigSettings: CaptureRigSettings(
                resolution: captureResolution,
                frameRate: captureFrameRate,
                preferredAudioInputUID: preferredAudioInputUID,
                showSocialSafeZones: showSocialSafeZones,
                showRuleOfThirdsGrid: showRuleOfThirdsGrid
            ),
            scriptID: activeScript?.id,
            displayMode: displayMode,
            talkingPointsDefaultCardSeconds: talkingPointsDefaultCardSeconds,
            multiTakeEnabled: sessionMode == .record && multiTakeEnabled && !effectiveFilmAllHookVariants,
            smartTextFit: smartTextFit,
            hookVariants: activeHookVariants,
            activeHookVariantIndex: activeHookVariantIndex,
            filmAllHookVariants: effectiveFilmAllHookVariants,
            showPhoneticHints: showPhoneticHints,
            pronunciationDictionary: pronunciationDictionary,
            roughCutOptions: roughCutOptions
        )
    }

    private static let sampleScript = DanteScript.welcomeScript(forMac: false).pages[0]
}
