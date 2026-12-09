//
//  NotchOverlayController.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import AppKit
import SwiftUI
import Combine

/// A nonactivating panel that can still receive keyboard and control events.
/// This keeps the prompter interactive while another app (for example, a
/// screen recorder) remains the active application.
final class PrompterPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: style,
            backing: backingStoreType,
            defer: flag
        )
        hidesOnDeactivate = false
    }
}

@Observable
class NotchFrameTracker {
    var visibleHeight: CGFloat = 37 {
        didSet { updatePanel() }
    }
    var visibleWidth: CGFloat = 200 {
        didSet { updatePanel() }
    }
    weak var panel: NSPanel?
    var screenMidX: CGFloat = 0
    var screenMaxY: CGFloat = 0
    var menuBarHeight: CGFloat = 0
    var onFrameUpdated: (() -> Void)?

    func updatePanel() {
        guard let panel else { return }
        let x = screenMidX - visibleWidth / 2
        let y = screenMaxY - visibleHeight
        panel.setFrame(NSRect(x: x, y: y, width: visibleWidth, height: visibleHeight), display: false)
        onFrameUpdated?()
    }
}

@Observable
class OverlayContent {
    var words: [String] = []
    var promptScript: PromptScript = PromptScript("")
    var paragraphBreakBeforeWordIndices: Set<Int> = []
    var totalCharCount: Int = 0
    var hasNextPage: Bool = false
    var targetWPM: Int = ScriptMetrics.defaultWPM
    var scriptTitle: String = ""
    var rawText: String = ""

    // Page picker & chapter titles
    var pageCount: Int = 1
    var currentPageIndex: Int = 0
    var pagePreviews: [String] = []
    var pageTitles: [String] = []
    var showPagePicker: Bool = false
    var showSmartFitPopover: Bool = false
    var jumpToPageIndex: Int? = nil

    // Monotonic revisions for layout cache & multi-page TakeTimelineRecorder lifecycle
    var sessionRevision: Int = 0
    var contentRevision: Int = 0

    // Live studio remote telemetry & triggers
    var livePaceWPM: Int = 0
    var livePaceDeltaSeconds: Int = 0
    var liveElapsedSeconds: Int = 0
    var liveEffectiveCharCount: Int = 0
    var isEffectivelyListening: Bool = false
    var manualMarkerRevision: Int = 0
    var lastMarkerLabel: String = "Studio Marker"
    var isClassicPaused: Bool = false
    var takeRestartRevision: Int = 0
    /// Incremented ONLY on fresh session show, page switch, or full restart (never on inline edit).
    var contentResetRevision: Int = 0

    /// Transient per-take screen-share override (never persisted to UserDefaults).
    var allowScreenShareForThisTake: Bool = false

    /// Live indicator for whether the docked camera framing preview panel is open (`#56`).
    var isCameraPreviewVisible: Bool = false

    // Mid-take inline edit state
    var isInlineEditing: Bool = false
    var inlineEditContext: PromptInlineEditContext? = nil
    var inlineEditError: String? = nil
    var inlineEditRevision: Int = 0
    var inlineEditTargetCharOffset: Int = 0

    // Talking Points / Cue Cards state
    var talkingPointsDeck: TalkingPointsDeck? = nil
    var talkingPointsDeckRevision: Int = 0
    var activeCardIndex: Int = 0
    var cardElapsedSeconds: Int = 0

    // Custom pronunciation phonetic hints (`#39`)
    var phoneticHints: [Int: String] = [:]
    var phoneticHintsRevision: Int = 0

    private static var nextContentRevision: Int = 0

    static func allocateContentRevision() -> Int {
        nextContentRevision &+= 1
        if nextContentRevision == 0 {
            nextContentRevision = 1
        }
        return nextContentRevision
    }

    var currentPageTitle: String? {
        guard currentPageIndex >= 0, currentPageIndex < pageTitles.count else { return nil }
        let trimmed = pageTitles[currentPageIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func applyScriptText(_ text: String, hasNextPage: Bool? = nil) {
        rawText = text
        let built = PromptScript(text)
        promptScript = built
        words = built.words.map(\.text)
        paragraphBreakBeforeWordIndices = paragraphBreakWordIndices(in: text, script: built)
        totalCharCount = built.characterCount
        if let hasNextPage {
            self.hasNextPage = hasNextPage
        }
        contentRevision = Self.allocateContentRevision()
    }

    func refreshPronunciationHints(
        scriptID: UUID?,
        localeIdentifier: String,
        dictionary: PronunciationDictionary
    ) {
        let resolved = dictionary.phoneticHints(
            for: promptScript,
            scriptID: scriptID,
            localeIdentifier: localeIdentifier
        )
        if resolved != phoneticHints {
            phoneticHints = resolved
            phoneticHintsRevision &+= 1
            if phoneticHintsRevision == 0 {
                phoneticHintsRevision = 1
            }
        }
    }

    func copyPronunciationHints(from source: OverlayContent) {
        phoneticHints = source.phoneticHints
        phoneticHintsRevision = source.phoneticHintsRevision
    }

    // Pre-roll countdown & global hotkey status
    var preRollRemaining: Int = 0
    var preRollTotal: Int = 0
    var isPreRollActive: Bool { preRollRemaining > 0 }
    var hotkeyMonitorStatus: GlobalHotkeyMonitorStatus = .globalActive
    var isAccessibilityBannerDismissed: Bool = false

    // A/B Hook Variants live stage badge & inter-hook reset cue state
    var hookStageBadge: String? = nil
    var hookStageCompactBadge: String? = nil
    var hookStageAccessibilityBadge: String? = nil
    var isHookStageAutoAdvance: Bool = false
    var isHookResetCueActive: Bool = false
    var preRollHeadlineOverride: String? = nil
    var preRollSkipTitleOverride: String? = nil

    func resetTransientHookAndPreRollState() {
        preRollRemaining = 0
        preRollTotal = 0
        hookStageBadge = nil
        hookStageCompactBadge = nil
        hookStageAccessibilityBadge = nil
        isHookStageAutoAdvance = false
        isHookResetCueActive = false
        preRollHeadlineOverride = nil
        preRollSkipTitleOverride = nil
    }

    func resetForNewSession(bannerDismissedForLaunch: Bool = false) {
        isClassicPaused = false
        allowScreenShareForThisTake = false
        isCameraPreviewVisible = false
        resetTransientHookAndPreRollState()
        showPagePicker = false
        showSmartFitPopover = false
        jumpToPageIndex = nil
        livePaceWPM = 0
        livePaceDeltaSeconds = 0
        liveElapsedSeconds = 0
        isInlineEditing = false
        inlineEditContext = nil
        inlineEditError = nil
        inlineEditTargetCharOffset = 0
        talkingPointsDeck = nil
        activeCardIndex = 0
        cardElapsedSeconds = 0
        phoneticHints = [:]
        phoneticHintsRevision = 0
        contentResetRevision &+= 1
        isAccessibilityBannerDismissed = bannerDismissedForLaunch
    }
}

@MainActor
class NotchOverlayController: NSObject {
    private let cursorOffset: CGFloat = 8
    private let screenEdgeMargin: CGFloat = 5
    var panel: NSPanel?
    let speechRecognizer = SpeechRecognizer()
    let overlayContent = OverlayContent()
    let takeSession = TakeSessionController()
    let cameraCoordinator: MacCameraSessionCoordinator
    private let takeHistoryStore: TakeHistoryStore
    private let dictionaryProvider: () -> PronunciationDictionary
    private let scriptLocaleProvider: (UUID?) -> String?
    private var activeScriptID: UUID? = nil
    private let hardwareBridge = HardwareControlBridge()
    private var keyMonitor: StudioKeyMonitor?
    private var preRollCoordinator: PreRollCountdownCoordinator?
    private var preRollCuePlayer: PreRollAudioCuePlayer?
    var onComplete: (() -> Void)?
    var onSessionEnding: ((UUID?) -> Void)?
    var onNextPage: (() -> Void)?
    private var cancellables = Set<AnyCancellable>()
    private(set) var isDismissing = false
    private var hasNotifiedSessionEnding = false
    var sessionGeneration: UInt64 = 0
    private var activePromptText: String = ""
    var frameTracker: NotchFrameTracker?
    nonisolated(unsafe) private var mouseTrackingTimer: AnyCancellable?
    nonisolated(unsafe) private var cursorTrackingTimer: AnyCancellable?
    nonisolated(unsafe) private var talkingPointsTimer: AnyCancellable?
    private var currentScreenID: UInt32 = 0
    var stopButtonPanel: NSPanel?
    var cameraPreviewPanel: NSPanel?
    var cameraPreviewOpenedForPreRoll = false
    var cameraPreviewPinnedManually = false
    nonisolated(unsafe) var cameraPreviewRevealTask: Task<Void, Never>?
    var lastResolvedCameraDockSide: CameraPreviewDockSide?
    var activeSessionOverlayMode: OverlayMode = .pinned
    var activeSessionFollowCursor: Bool = false
    var cameraOwnerStoppedHookToken: UUID?
    nonisolated(unsafe) var cameraParentWindowObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var keepAwakeActivity: NSObjectProtocol?
    private var pendingTakeText: String?
    nonisolated(unsafe) private var pendingDismissWorkItem: DispatchWorkItem?
    private var dismissGeneration: UInt64 = 0
    private var hasDismissedAccessibilityBannerForLaunch = false
    private var previousFrontmostApp: NSRunningApplication?
    private var preInlineEditPanelFrame: NSRect?

    /// In-memory per-take screen-share override (`#146` D22 / SCC-06). Never mutates `NotchSettings.shared.hideFromScreenShare`.
    private(set) var sessionAllowScreenShareOverride: Bool = false

    private var effectivePanelSharingType: NSWindow.SharingType {
        let shouldHide = NotchSettings.shared.hideFromScreenShare && !sessionAllowScreenShareOverride
        return shouldHide ? .none : .readOnly
    }

    /// Updates active prompter panels' sharingType live whenever global screen-share privacy or per-take override changes.
    func syncActivePanelSharingType() {
        let desired = effectivePanelSharingType
        panel?.sharingType = desired
        stopButtonPanel?.sharingType = desired
        syncCameraPreviewPanelSharingType()
    }
    private var preInlineEditMovableByBackground: Bool?
    private var preInlineEditIgnoresMouseEvents: Bool?

    var isDismissingSession: Bool { isDismissing }

    deinit {
        pendingDismissWorkItem?.cancel()
        cameraPreviewRevealTask?.cancel()
        for observer in cameraParentWindowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        mouseTrackingTimer?.cancel()
        cursorTrackingTimer?.cancel()
        talkingPointsTimer?.cancel()
        if let keepAwakeActivity {
            ProcessInfo.processInfo.endActivity(keepAwakeActivity)
        }
    }

    @MainActor
    private func resolveKeyMonitor() -> StudioKeyMonitor {
        if let keyMonitor { return keyMonitor }
        let created = StudioKeyMonitor(
            isLocalControlFocused: { [weak self] in
                (self?.overlayContent.isInlineEditing ?? false)
                    || StudioKeyMonitor.defaultIsLocalControlFocused()
            }
        )
        keyMonitor = created
        return created
    }

    @MainActor
    private func resolvePreRollCoordinator() -> PreRollCountdownCoordinator {
        if let preRollCoordinator { return preRollCoordinator }
        let created = PreRollCountdownCoordinator()
        preRollCoordinator = created
        return created
    }

    @MainActor
    private func resolvePreRollCuePlayer() -> PreRollAudioCuePlayer {
        if let preRollCuePlayer { return preRollCuePlayer }
        let created = PreRollAudioCuePlayer()
        preRollCuePlayer = created
        return created
    }

    func teardownMonitorsForTermination() {
        dismissGeneration &+= 1
        pendingDismissWorkItem?.cancel()
        pendingDismissWorkItem = nil
        hideCameraPreview(reason: .appTerminating, waitForTerminationDrain: true)
        cancelPreRoll()
        removeKeyMonitor()
        MainActor.assumeIsolated {
            AccessibilityPermissionMonitor.shared.stopPolling()
        }
        endKeepAwakeActivity()
    }

    func refreshKeyMonitor() {
        guard isShowing, !isDismissing else { return }
        MainActor.assumeIsolated {
            let status = resolveKeyMonitor().refresh(globalEnabled: NotchSettings.shared.globalHotkeysEnabled)
            overlayContent.hotkeyMonitorStatus = status
            if status == .globalActive {
                AccessibilityPermissionMonitor.shared.stopPolling()
            }
        }
    }

    func updatePendingTakeText(_ text: String) {
        activePromptText = text
        if overlayContent.isPreRollActive {
            pendingTakeText = text
        }
    }

    func skipPreRoll() {
        guard overlayContent.isPreRollActive, !isDismissing else { return }
        MainActor.assumeIsolated {
            preRollCuePlayer?.stop()
            preRollCoordinator?.skip()
        }
    }

    func cancelPreRoll() {
        MainActor.assumeIsolated {
            preRollCoordinator?.cancel()
            preRollCuePlayer?.stop()
        }
        pendingTakeText = nil
        overlayContent.preRollRemaining = 0
        overlayContent.preRollTotal = 0
        overlayContent.isHookResetCueActive = false
        overlayContent.preRollHeadlineOverride = nil
        overlayContent.preRollSkipTitleOverride = nil
        handlePreRollEndedForCameraPreview()
    }

    func requestAccessibilityFromOverlay() {
        let needsRelaunch = overlayContent.hotkeyMonitorStatus == .localOnlyNeedsRelaunch
        if NotchSettings.shared.overlayMode == .fullscreen {
            dismiss()
        }
        MainActor.assumeIsolated {
            if needsRelaunch {
                AccessibilityPermissionMonitor.shared.openSystemSettings()
            } else {
                AccessibilityPermissionMonitor.shared.requestAccess()
            }
        }
    }

    func dismissAccessibilityBanner() {
        hasDismissedAccessibilityBannerForLaunch = true
        overlayContent.isAccessibilityBannerDismissed = true
    }

    init(
        takeHistoryStore: TakeHistoryStore? = nil,
        dictionaryProvider: (() -> PronunciationDictionary)? = nil,
        scriptLocaleProvider: ((UUID?) -> String?)? = nil,
        cameraCoordinator: MacCameraSessionCoordinator? = nil
    ) {
        self.takeHistoryStore = takeHistoryStore ?? .shared
        self.dictionaryProvider = dictionaryProvider ?? { ScriptLibraryStore.shared.pronunciationDictionary }
        self.scriptLocaleProvider = scriptLocaleProvider ?? { id in
            guard let id else { return nil }
            return ScriptLibraryStore.shared.scripts.first(where: { $0.id == id })?.localeIdentifier
        }
        self.cameraCoordinator = cameraCoordinator ?? .shared
        super.init()
    }

    private var resolvedSpeechLocale: String {
        LocalizedNarrationCoordinator.effectiveLocale(
            scriptLocaleIdentifier: activeSessionSpeechLocaleIdentifier ?? scriptLocaleProvider(activeScriptID),
            globalSpeechLocale: NotchSettings.shared.speechLocale
        )
    }

    func refreshPronunciationHintsForCurrentContent() {
        overlayContent.refreshPronunciationHints(
            scriptID: activeScriptID,
            localeIdentifier: resolvedSpeechLocale,
            dictionary: dictionaryProvider()
        )
    }

    func refreshPronunciationForActiveSession() {
        refreshPronunciationHintsForCurrentContent()
        guard !overlayContent.isPreRollActive,
              NotchSettings.shared.listeningMode != .classic else { return }
        let recognitionText: String
        if let deck = overlayContent.talkingPointsDeck {
            recognitionText = deck.spokenPromptScript.rawText
        } else {
            recognitionText = activePromptText
        }
        guard !recognitionText.isEmpty else { return }
        updateSpeechRecognitionText(
            recognitionText,
            preservingCharCount: speechRecognizer.recognizedCharCount
        )
    }

    private func resolvedPromptScriptForRecognition(_ text: String) -> PromptScript {
        if overlayContent.promptScript.rawText == text {
            return overlayContent.promptScript
        }
        return PromptScript(text)
    }

    private func startSpeechRecognition(with text: String) {
        let dictionary = dictionaryProvider()
        let locale = resolvedSpeechLocale
        let aliases = dictionary.asrAliasMap(for: activeScriptID, localeIdentifier: locale)
        let contextualTerms = dictionary.contextualStrings(
            for: resolvedPromptScriptForRecognition(text),
            scriptID: activeScriptID,
            localeIdentifier: locale,
            limit: 50
        )
        speechRecognizer.start(
            with: text,
            localeIdentifier: activeSessionSpeechLocaleIdentifier,
            speechAliases: aliases,
            contextualTerms: contextualTerms
        )
    }

    func updateSpeechRecognitionText(_ text: String, preservingCharCount offset: Int) {
        let dictionary = dictionaryProvider()
        let locale = resolvedSpeechLocale
        let aliases = dictionary.asrAliasMap(for: activeScriptID, localeIdentifier: locale)
        let contextualTerms = dictionary.contextualStrings(
            for: resolvedPromptScriptForRecognition(text),
            scriptID: activeScriptID,
            localeIdentifier: locale,
            limit: 50
        )
        speechRecognizer.updateText(
            text,
            preservingCharCount: offset,
            speechAliases: aliases,
            contextualTerms: contextualTerms
        )
    }

    var isActiveSession: Bool {
        panel != nil && !isDismissing
    }

    /// Per-session speech locale override from the launched script variant (`#43`).
    private(set) var activeSessionSpeechLocaleIdentifier: String? = nil

    func show(
        text: String,
        pageIndex: Int = 0,
        chapterTitle: String? = nil,
        hasNextPage: Bool = false,
        targetWPM: Int = ScriptMetrics.defaultWPM,
        scriptID: UUID? = nil,
        scriptTitle: String? = nil,
        anchorTimestamp: TimeInterval? = nil,
        obsAnchored: Bool = false,
        awaitingOBSStart: Bool = false,
        bypassPreRoll: Bool = false,
        speechLocaleIdentifier: String? = nil,
        onSessionEnding: ((UUID?) -> Void)? = nil,
        onComplete: (() -> Void)? = nil,
        timelineStageIndex: Int? = nil,
        initialMarkerKind: TakeMarkerKind = .chapter,
        hookStageBadge: String? = nil,
        hookStageCompactBadge: String? = nil,
        hookStageAccessibilityBadge: String? = nil,
        isHookStageAutoAdvance: Bool = false,
        allowScreenShareOverride: Bool = false
    ) {
        dismissGeneration &+= 1
        pendingDismissWorkItem?.cancel()
        pendingDismissWorkItem = nil
        let settings = NotchSettings.shared
        let keepWarmLocalModel = settings.listeningMode == .wordTracking && settings.speechEngine == .local

        // Finalize and close any prior active session while its callbacks & takeSession are intact.
        forceClose(releaseLocalModel: !keepWarmLocalModel)

        sessionGeneration &+= 1
        self.activeSessionOverlayMode = settings.overlayMode
        self.activeSessionFollowCursor = settings.followCursorWhenUndocked
        self.sessionAllowScreenShareOverride = allowScreenShareOverride
        self.activeSessionSpeechLocaleIdentifier = ScriptLanguageVariants.normalizeLocaleIdentifier(speechLocaleIdentifier)
        self.isDismissing = false
        self.hasNotifiedSessionEnding = false
        self.onComplete = onComplete
        self.onSessionEnding = onSessionEnding
        self.onNextPage = {
            TextreamService.shared.advanceToNextPage()
        }
        self.activePromptText = text
        self.activeScriptID = scriptID
        observeDismiss()

        // Populate overlay content & start a new TakeTimelineRecorder session
        overlayContent.resetForNewSession(
            bannerDismissedForLaunch: hasDismissedAccessibilityBannerForLaunch
        )
        overlayContent.allowScreenShareForThisTake = allowScreenShareOverride
        let clampedWPM = ScriptMetrics.clampedWPM(targetWPM)
        let resolvedTitle = scriptTitle ?? TextreamService.shared.activeScriptTitle
        overlayContent.rawText = text
        overlayContent.hasNextPage = hasNextPage
        overlayContent.targetWPM = clampedWPM
        overlayContent.currentPageIndex = pageIndex
        overlayContent.hookStageBadge = hookStageBadge
        overlayContent.hookStageCompactBadge = hookStageCompactBadge
        overlayContent.hookStageAccessibilityBadge = hookStageAccessibilityBadge
        overlayContent.isHookStageAutoAdvance = isHookStageAutoAdvance
        overlayContent.sessionRevision &+= 1
        overlayContent.scriptTitle = resolvedTitle
        overlayContent.liveEffectiveCharCount = 0

        let (_, promptScript, recognitionText) = populateDisplayContent(
            rawText: text,
            targetWPM: clampedWPM,
            startAtLastCard: false
        )

        let preRollDuration: PreRollCountdownDuration
        #if BENCHMARK
        preRollDuration = .off
        #else
        if awaitingOBSStart || bypassPreRoll || !settings.preRollCountdown.isEnabled || SpeechRecognizer.shouldBypassPreRoll(for: settings) {
            preRollDuration = .off
        } else {
            preRollDuration = settings.preRollCountdown
        }
        #endif

        takeSession.beginSession(
            script: promptScript,
            pageIndex: timelineStageIndex ?? pageIndex,
            chapterTitle: chapterTitle,
            scriptID: scriptID,
            scriptTitle: resolvedTitle,
            targetWPM: clampedWPM,
            anchorTimestamp: anchorTimestamp,
            obsAnchored: obsAnchored,
            awaitingOBSStart: awaitingOBSStart,
            awaitingPreRoll: preRollDuration.isEnabled,
            initialMarkerKind: initialMarkerKind,
            localeIdentifier: resolvedSpeechLocale
        )

        let screen: NSScreen
        switch settings.notchDisplayMode {
        case .followMouse:
            screen = screenUnderMouse() ?? NSScreen.main ?? NSScreen.screens[0]
        case .fixedDisplay:
            screen = NSScreen.screens.first(where: { $0.displayID == settings.pinnedScreenID }) ?? NSScreen.main ?? NSScreen.screens[0]
        }

        let screenFrame = screen.frame

        if settings.overlayMode == .fullscreen {
            let fsScreen: NSScreen
            if settings.fullscreenScreenID != 0,
               let match = NSScreen.screens.first(where: { $0.displayID == settings.fullscreenScreenID }) {
                fsScreen = match
            } else {
                fsScreen = screen
            }
            showFullscreen(settings: settings, screen: fsScreen)
        } else if settings.overlayMode == .floating && settings.followCursorWhenUndocked {
            showFollowCursor(settings: settings, screen: screen)
        } else {
            switch settings.overlayMode {
            case .pinned:
                showPinned(settings: settings, screen: screen)
            case .floating:
                showFloating(settings: settings, screenFrame: screenFrame)
            case .fullscreen:
                break // handled above
            }
        }

        // Show floating stop button only in follow-cursor mode (panel ignores mouse events)
        if settings.overlayMode == .floating && settings.followCursorWhenUndocked {
            showStopButton(on: screen)
        }

        installKeyMonitor()
        updateKeepAwakeActivity(enabled: settings.keepScreenAwake)
        updateTalkingPointsTimerLifecycle()

        benchLog("overlay.show", ["mode": settings.overlayMode.rawValue, "words": overlayContent.words.count])
        benchAttachProbe(to: panel, label: "overlay") { [weak speechRecognizer] in
            speechRecognizer?.recognizedCharCount ?? 0
        }

        overlayContent.isEffectivelyListening = !awaitingOBSStart && settings.listeningMode == .classic && !preRollDuration.isEnabled
        pendingTakeText = recognitionText
        if awaitingOBSStart {
            // Hold recognition while waiting for OBS_WEBSOCKET_OUTPUT_STARTED.
            return
        }
        if preRollDuration.isEnabled {
            speechRecognizer.preloadLocalModelIfNeeded()
            let revealDelay: Duration
            switch settings.overlayMode {
            case .pinned:
                revealDelay = .milliseconds(350)
            case .floating:
                revealDelay = .milliseconds(200)
            case .fullscreen:
                revealDelay = .zero
            }

            MainActor.assumeIsolated {
                resolvePreRollCoordinator().start(
                    duration: preRollDuration,
                    initialRevealDelay: revealDelay,
                    onStateChange: { [weak self] state in
                        guard let self else { return }
                        self.overlayContent.preRollRemaining = state.remainingSeconds
                        self.overlayContent.preRollTotal = state.totalSeconds
                    },
                    onTick: { [weak self] remaining in
                        guard let self, NotchSettings.shared.preRollAudioCueEnabled else { return }
                        self.resolvePreRollCuePlayer().playBeat(remaining: remaining)
                    },
                    onComplete: { [weak self] _ in
                        self?.beginActiveTake()
                    }
                )
            }
            schedulePreRollCameraPreviewIfEligible(revealDelay: revealDelay)
        } else {
            beginActiveTake()
        }
    }

    /// Populates `overlayContent` for either Teleprompter or Talking Points mode.
    /// Parses `TalkingPointsDeck` lazily ONLY when `displayMode == .talkingPoints` (zero cost on Teleprompter benchmarks).
    @discardableResult
    private func populateDisplayContent(
        rawText: String,
        targetWPM: Int,
        startAtLastCard: Bool
    ) -> (words: [String], promptScript: PromptScript, recognitionText: String) {
        let settings = NotchSettings.shared
        overlayContent.rawText = rawText
        if settings.displayMode == .talkingPoints {
            let deck = TalkingPointsParser.parse(
                rawText,
                targetWPM: targetWPM,
                defaultCardSeconds: settings.talkingPointsDefaultCardSeconds
            )
            let spokenPrompt = deck.spokenPromptScript
            let displayWords = spokenPrompt.words.map(\.text)
            overlayContent.talkingPointsDeck = deck
            overlayContent.talkingPointsDeckRevision &+= 1
            overlayContent.activeCardIndex = startAtLastCard ? max(0, deck.cards.count - 1) : 0
            overlayContent.cardElapsedSeconds = 0
            overlayContent.words = displayWords
            overlayContent.promptScript = spokenPrompt
            overlayContent.paragraphBreakBeforeWordIndices = []
            overlayContent.totalCharCount = spokenPrompt.characterCount
            overlayContent.contentRevision = OverlayContent.allocateContentRevision()
            refreshPronunciationHintsForCurrentContent()
            return (displayWords, spokenPrompt, spokenPrompt.text)
        } else {
            overlayContent.talkingPointsDeck = nil
            overlayContent.activeCardIndex = 0
            overlayContent.cardElapsedSeconds = 0
            overlayContent.applyScriptText(rawText)
            refreshPronunciationHintsForCurrentContent()
            return (overlayContent.words, overlayContent.promptScript, rawText)
        }
    }

    private func beginActiveTake(markLiveStart: Bool = true) {
        guard !isDismissing, !speechRecognizer.shouldDismiss, panel != nil, !takeSession.isAwaitingOBSStart else {
            pendingTakeText = nil
            return
        }
        guard let takeText = pendingTakeText else { return }
        pendingTakeText = nil

        if markLiveStart {
            handlePreRollEndedForCameraPreview()
            takeSession.markLiveStart()
        }

        // Word tracking & silence-paused need the microphone; classic does not
        if NotchSettings.shared.listeningMode != .classic {
            startSpeechRecognition(with: takeText)
        }
    }

    func releaseOBSArmingAndStartTracking(
        anchorTimestamp: TimeInterval?,
        obsAnchored: Bool,
        warningMessage: String?
    ) {
        guard isActiveSession else { return }

        if obsAnchored, let anchorTimestamp {
            takeSession.anchorToOBSStart(at: anchorTimestamp)
        } else {
            takeSession.failOBSArming(
                message: warningMessage ?? "OBS didn't start recording — running locally"
            )
        }

        pendingTakeText = nil
        let recognitionText = NotchSettings.shared.displayMode == .talkingPoints
            ? (overlayContent.talkingPointsDeck?.spokenPromptScript.text ?? activePromptText)
            : activePromptText
        if NotchSettings.shared.listeningMode != .classic,
           !recognitionText.isEmpty,
           !speechRecognizer.isListening,
           !speechRecognizer.isStarting {
            startSpeechRecognition(with: recognitionText)
        }
    }

    func anchorActiveSessionToOBSStart(at timestamp: TimeInterval) {
        guard isActiveSession else { return }
        if takeSession.isAwaitingOBSStart {
            releaseOBSArmingAndStartTracking(
                anchorTimestamp: timestamp,
                obsAnchored: true,
                warningMessage: nil
            )
        } else {
            takeSession.anchorToOBSStart(at: timestamp)
        }
    }

    func updateContent(
        text: String,
        pageIndex: Int,
        chapterTitle: String? = nil,
        hasNextPage: Bool,
        startAtLastCard: Bool = false,
        timelineStageIndex: Int? = nil,
        markerKind: TakeMarkerKind? = nil,
        hookStageBadge: String? = nil,
        hookStageCompactBadge: String? = nil,
        hookStageAccessibilityBadge: String? = nil,
        isHookStageAutoAdvance: Bool = false,
        hookResetCueSeconds: Int = 0,
        hookResetCueNextLabel: String? = nil
    ) {
        if overlayContent.isInlineEditing {
            exitInlineEdit(reactivatePreviousApp: false)
        }
        cancelPreRoll()
        activePromptText = text

        // Fully reset speech state for new stage (sessionRevision is NOT incremented on stage flips)
        speechRecognizer.recognizedCharCount = 0
        speechRecognizer.shouldDismiss = false
        speechRecognizer.shouldAdvancePage = false
        speechRecognizer.lastSpokenText = ""

        let (_, promptScript, recognitionText) = populateDisplayContent(
            rawText: text,
            targetWPM: overlayContent.targetWPM,
            startAtLastCard: startAtLastCard
        )
        overlayContent.hasNextPage = hasNextPage
        overlayContent.currentPageIndex = pageIndex
        overlayContent.hookStageBadge = hookStageBadge
        overlayContent.hookStageCompactBadge = hookStageCompactBadge
        overlayContent.hookStageAccessibilityBadge = hookStageAccessibilityBadge
        overlayContent.isHookStageAutoAdvance = isHookStageAutoAdvance
        overlayContent.showPagePicker = false
        overlayContent.showSmartFitPopover = false
        overlayContent.jumpToPageIndex = nil
        overlayContent.contentResetRevision &+= 1

        let effectiveTimelineSlot = timelineStageIndex ?? pageIndex
        let resolvedChapterTitle = chapterTitle ?? overlayContent.currentPageTitle
        let settings = NotchSettings.shared

        if hookResetCueSeconds > 0 && !takeSession.isAwaitingOBSStart {
            // Pause live recognition during the 2-second inter-hook reset cue while preloading the next hook behind the scrim.
            speechRecognizer.stop()
            pendingTakeText = recognitionText
            overlayContent.isHookResetCueActive = true
            overlayContent.preRollHeadlineOverride = hookResetCueNextLabel ?? "NEXT HOOK"
            overlayContent.preRollSkipTitleOverride = "Next Hook"
            overlayContent.isEffectivelyListening = false

            let expectedSessionGeneration = sessionGeneration
            MainActor.assumeIsolated {
                resolvePreRollCoordinator().start(
                    seconds: hookResetCueSeconds,
                    initialRevealDelay: .zero,
                    onStateChange: { [weak self] state in
                        guard let self, self.sessionGeneration == expectedSessionGeneration else { return }
                        self.overlayContent.preRollRemaining = state.remainingSeconds
                        self.overlayContent.preRollTotal = state.totalSeconds
                    },
                    onTick: { [weak self] remaining in
                        guard let self,
                              self.sessionGeneration == expectedSessionGeneration,
                              !self.takeSession.isOBSAnchored,
                              NotchSettings.shared.preRollAudioCueEnabled else { return }
                        self.resolvePreRollCuePlayer().playBeat(remaining: remaining)
                    },
                    onComplete: { [weak self] _ in
                        guard let self,
                              self.sessionGeneration == expectedSessionGeneration,
                              !self.isDismissing,
                              self.panel != nil else { return }
                        self.overlayContent.isHookResetCueActive = false
                        self.overlayContent.preRollHeadlineOverride = nil
                        self.overlayContent.preRollSkipTitleOverride = nil
                        self.takeSession.switchToPage(
                            index: effectiveTimelineSlot,
                            script: promptScript,
                            chapterTitle: resolvedChapterTitle,
                            markerKind: markerKind,
                            at: ProcessInfo.processInfo.systemUptime
                        )
                        self.overlayContent.isEffectivelyListening = !self.takeSession.isAwaitingOBSStart
                            && NotchSettings.shared.listeningMode == .classic
                        self.beginActiveTake(markLiveStart: false)
                    }
                )
            }
            updateTalkingPointsTimerLifecycle()
            return
        }

        takeSession.switchToPage(
            index: effectiveTimelineSlot,
            script: promptScript,
            chapterTitle: resolvedChapterTitle,
            markerKind: markerKind,
            at: ProcessInfo.processInfo.systemUptime
        )

        if !takeSession.isAwaitingOBSStart && settings.listeningMode != .classic {
            startSpeechRecognition(with: recognitionText)
            if settings.displayMode == .talkingPoints,
               startAtLastCard,
               let deck = overlayContent.talkingPointsDeck,
               deck.cards.indices.contains(overlayContent.activeCardIndex) {
                let targetOffset = deck.cards[overlayContent.activeCardIndex].promptCharacterRange.lowerBound
                speechRecognizer.jumpTo(charOffset: targetOffset, forceTaskRestart: false)
            }
        }
        updateTalkingPointsTimerLifecycle()
    }

    /// Finalizes the active take and notifies `onSessionEnding` without tearing down the panel
    /// or unloading the local speech model, enabling `OBSSyncCoordinator` to cycle OBS recording
    /// cleanly (`.syncedRecording` -> `.awaitingOBSStop` -> `.awaitingOBSStopThenStart`) on restart.
    func finalizeForOBSRestartHandoff() {
        _ = finalizeActiveSessionIfNeeded(notifyEnding: true)
    }

    /// Cleanly restarts the current take from character 0 while keeping any loaded
    /// local GGUF speech model warm in memory.
    func restartCurrentPage(
        text: String,
        hasNextPage: Bool,
        chapterTitle: String? = nil,
        anchorTimestamp: TimeInterval? = nil,
        obsAnchored: Bool = false,
        timelineStageIndex: Int? = nil,
        initialMarkerKind: TakeMarkerKind = .chapter,
        hookStageBadge: String? = nil,
        hookStageCompactBadge: String? = nil,
        hookStageAccessibilityBadge: String? = nil,
        isHookStageAutoAdvance: Bool = false
    ) {
        if overlayContent.isInlineEditing {
            exitInlineEdit(reactivatePreviousApp: false)
        }
        dismissGeneration &+= 1
        pendingDismissWorkItem?.cancel()
        pendingDismissWorkItem = nil
        cancelPreRoll()
        handlePreRollEndedForCameraPreview()
        isDismissing = false
        activePromptText = text

        if takeSession.hasMeaningfulContent {
            _ = finalizeActiveSessionIfNeeded(notifyEnding: false)
        }

        let settings = NotchSettings.shared
        if settings.listeningMode == .classic {
            speechRecognizer.forceStop()
        } else {
            speechRecognizer.stop()
        }

        speechRecognizer.recognizedCharCount = 0
        speechRecognizer.retakeCount = 0
        speechRecognizer.lastSpokenText = ""
        speechRecognizer.audioLevels = Array(repeating: 0, count: 30)
        speechRecognizer.error = nil
        speechRecognizer.permissionSettingsURL = nil
        speechRecognizer.shouldDismiss = false
        speechRecognizer.shouldAdvancePage = false

        let (_, promptScript, recognitionText) = populateDisplayContent(
            rawText: text,
            targetWPM: overlayContent.targetWPM,
            startAtLastCard: false
        )
        overlayContent.hasNextPage = hasNextPage
        overlayContent.hookStageBadge = hookStageBadge
        overlayContent.hookStageCompactBadge = hookStageCompactBadge
        overlayContent.hookStageAccessibilityBadge = hookStageAccessibilityBadge
        overlayContent.isHookStageAutoAdvance = isHookStageAutoAdvance
        overlayContent.showPagePicker = false
        overlayContent.showSmartFitPopover = false
        overlayContent.jumpToPageIndex = nil
        overlayContent.livePaceWPM = 0
        overlayContent.livePaceDeltaSeconds = 0
        overlayContent.liveElapsedSeconds = 0
        overlayContent.liveEffectiveCharCount = 0
        overlayContent.isClassicPaused = false
        overlayContent.isEffectivelyListening = settings.listeningMode == .classic
        overlayContent.takeRestartRevision &+= 1
        overlayContent.contentResetRevision &+= 1

        takeSession.beginSession(
            script: promptScript,
            pageIndex: timelineStageIndex ?? overlayContent.currentPageIndex,
            chapterTitle: chapterTitle,
            scriptID: takeSession.scriptID,
            scriptTitle: takeSession.scriptTitle,
            targetWPM: takeSession.targetWPM,
            anchorTimestamp: anchorTimestamp,
            obsAnchored: obsAnchored,
            initialMarkerKind: initialMarkerKind,
            localeIdentifier: takeSession.localeIdentifier
        )

        if settings.listeningMode != .classic {
            startSpeechRecognition(with: recognitionText)
        }
        updateTalkingPointsTimerLifecycle()
    }

    /// Synchronizes an active overlay session when `NotchSettings.shared.displayMode` or
    /// `talkingPointsDefaultCardSeconds` toggles mid-session.
    func applyDisplayModeChange(_ newMode: PrompterDisplayMode) {
        guard isShowing, !isDismissing else { return }
        if overlayContent.isInlineEditing {
            exitInlineEdit(reactivatePreviousApp: false)
        }
        let raw = overlayContent.rawText.isEmpty ? activePromptText : overlayContent.rawText
        guard !raw.isEmpty else { return }

        let oldPromptOffset: Int
        if NotchSettings.shared.listeningMode == .wordTracking {
            oldPromptOffset = speechRecognizer.recognizedCharCount
        } else {
            oldPromptOffset = PromptInlineEditor.promptOffset(
                fromDisplayOffset: overlayContent.liveEffectiveCharCount,
                inDisplayWords: overlayContent.words,
                prompt: overlayContent.promptScript
            )
        }

        let (_, promptScript, recognitionText) = populateDisplayContent(
            rawText: raw,
            targetWPM: overlayContent.targetWPM,
            startAtLastCard: false
        )

        let mappedOffset: Int
        if newMode == .talkingPoints, let deck = overlayContent.talkingPointsDeck, !deck.cards.isEmpty {
            let clampedCard = max(0, min(overlayContent.activeCardIndex, deck.cards.count - 1))
            overlayContent.activeCardIndex = clampedCard
            mappedOffset = deck.cards[clampedCard].promptCharacterRange.lowerBound
        } else {
            mappedOffset = max(0, min(oldPromptOffset, promptScript.characterCount))
        }

        overlayContent.inlineEditTargetCharOffset = mappedOffset
        overlayContent.inlineEditRevision &+= 1

        takeSession.updateScript(promptScript, preservingCharacterOffset: mappedOffset)
        if NotchSettings.shared.listeningMode != .classic {
            updateSpeechRecognitionText(recognitionText, preservingCharCount: mappedOffset)
            if speechRecognizer.isListening {
                speechRecognizer.jumpTo(charOffset: mappedOffset, forceTaskRestart: true)
            }
        }
        updateTalkingPointsTimerLifecycle()
    }

    // MARK: - Talking Points Central Timer & Navigation

    private func updateTalkingPointsTimerLifecycle() {
        let shouldRun = isShowing
            && !isDismissing
            && NotchSettings.shared.displayMode == .talkingPoints
        if shouldRun {
            guard talkingPointsTimer == nil else { return }
            talkingPointsTimer = Timer.publish(every: 1.0, on: .main, in: .common)
                .autoconnect()
                .sink { [weak self] _ in
                    self?.tickTalkingPointsCardTimer()
                }
        } else {
            talkingPointsTimer?.cancel()
            talkingPointsTimer = nil
        }
    }

    private func tickTalkingPointsCardTimer() {
        guard isShowing,
              !isDismissing,
              NotchSettings.shared.displayMode == .talkingPoints,
              !takeSession.isAwaitingOBSStart,
              !overlayContent.isPreRollActive,
              !overlayContent.isInlineEditing,
              let deck = overlayContent.talkingPointsDeck,
              !deck.cards.isEmpty else { return }

        let isRunning: Bool = {
            switch NotchSettings.shared.listeningMode {
            case .classic:
                return !overlayContent.isClassicPaused
            case .wordTracking, .silencePaused:
                return speechRecognizer.isListening
            }
        }()
        guard isRunning else { return }
        overlayContent.cardElapsedSeconds += 1
    }

    func checkTalkingPointsVoiceAdvance() {
        guard isShowing,
              !isDismissing,
              NotchSettings.shared.displayMode == .talkingPoints,
              NotchSettings.shared.talkingPointsAutoAdvanceOnVoice,
              NotchSettings.shared.listeningMode == .wordTracking,
              !takeSession.isAwaitingOBSStart,
              !overlayContent.isPreRollActive,
              !overlayContent.isInlineEditing,
              let deck = overlayContent.talkingPointsDeck,
              !deck.cards.isEmpty else { return }

        let nextIdx = deck.nextCardIndex(
            from: overlayContent.activeCardIndex,
            recognizedCharacterCount: speechRecognizer.recognizedCharCount
        )
        if nextIdx != overlayContent.activeCardIndex {
            overlayContent.activeCardIndex = nextIdx
            overlayContent.cardElapsedSeconds = 0
        }
    }

    func advanceTalkingPointCard() {
        guard isShowing,
              !isDismissing,
              !takeSession.isAwaitingOBSStart,
              !overlayContent.isPreRollActive,
              !overlayContent.isInlineEditing else { return }
        guard let deck = overlayContent.talkingPointsDeck, !deck.cards.isEmpty else {
            TextreamService.shared.advanceToNextPage()
            return
        }
        if overlayContent.activeCardIndex + 1 < deck.cards.count {
            let nextIdx = overlayContent.activeCardIndex + 1
            overlayContent.activeCardIndex = nextIdx
            overlayContent.cardElapsedSeconds = 0
            let targetOffset = deck.cards[nextIdx].promptCharacterRange.lowerBound
            if NotchSettings.shared.listeningMode != .classic {
                speechRecognizer.jumpTo(charOffset: targetOffset, forceTaskRestart: true)
            }
        } else if overlayContent.hasNextPage {
            TextreamService.shared.advanceToNextPage()
        }
    }

    func rewindTalkingPointCard() {
        guard isShowing,
              !isDismissing,
              !takeSession.isAwaitingOBSStart,
              !overlayContent.isPreRollActive,
              !overlayContent.isInlineEditing else { return }
        guard let deck = overlayContent.talkingPointsDeck, !deck.cards.isEmpty else {
            TextreamService.shared.goToPreviousPage()
            return
        }
        if overlayContent.activeCardIndex > 0 {
            let prevIdx = overlayContent.activeCardIndex - 1
            overlayContent.activeCardIndex = prevIdx
            overlayContent.cardElapsedSeconds = 0
            let targetOffset = deck.cards[prevIdx].promptCharacterRange.lowerBound
            if NotchSettings.shared.listeningMode != .classic {
                speechRecognizer.jumpTo(charOffset: targetOffset, forceTaskRestart: true)
            }
        } else {
            TextreamService.shared.goToPreviousPage(startAtLastCard: true)
        }
    }

    // MARK: - Mid-Take Inline Edit Lifecycle

    func beginInlineEdit() {
        guard isShowing,
              !isDismissing,
              !takeSession.isAwaitingOBSStart,
              !overlayContent.isPreRollActive,
              !overlayContent.isInlineEditing,
              !TextreamService.shared.isDirectorReading else { return }

        let raw = overlayContent.rawText.isEmpty ? activePromptText : overlayContent.rawText
        guard !raw.isEmpty else { return }

        // Pause first if currently running
        triggerPause()

        let settings = NotchSettings.shared
        let scope: InlineEditScope
        let currentPromptOffset: Int

        if settings.displayMode == .talkingPoints, let deck = overlayContent.talkingPointsDeck, !deck.cards.isEmpty {
            let cardIdx = max(0, min(overlayContent.activeCardIndex, deck.cards.count - 1))
            scope = .talkingPointCard(index: cardIdx)
            currentPromptOffset = deck.cards[cardIdx].promptCharacterRange.lowerBound
        } else {
            scope = .sentence
            if settings.listeningMode == .wordTracking {
                currentPromptOffset = speechRecognizer.recognizedCharCount
            } else {
                currentPromptOffset = PromptInlineEditor.promptOffset(
                    fromDisplayOffset: overlayContent.liveEffectiveCharCount,
                    inDisplayWords: overlayContent.words,
                    prompt: overlayContent.promptScript
                )
            }
        }

        guard let context = PromptInlineEditor.extractContext(
            from: raw,
            at: currentPromptOffset,
            scope: scope,
            talkingPointsDeck: overlayContent.talkingPointsDeck
        ) else { return }

        overlayContent.showPagePicker = false
        overlayContent.showSmartFitPopover = false
        overlayContent.inlineEditError = nil
        overlayContent.inlineEditContext = context
        overlayContent.isInlineEditing = true

        // Capture previously active external app before activating Dante for text input.
        previousFrontmostApp = NSWorkspace.shared.frontmostApplication

        // Pause mouse/cursor screen tracking so the editor never teleports while typing.
        stopMouseTracking()
        stopCursorTracking()

        if let panel {
            if settings.overlayMode == .floating {
                preInlineEditMovableByBackground = panel.isMovableByWindowBackground
                preInlineEditIgnoresMouseEvents = panel.ignoresMouseEvents
                panel.isMovableByWindowBackground = false
                panel.ignoresMouseEvents = false
            }

            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)

            if settings.overlayMode == .floating {
                // Floating header is 29pt + 190pt editor = 219pt minimum height.
                let minEditorPanelHeight: CGFloat = 219
                if panel.frame.height < minEditorPanelHeight {
                    preInlineEditPanelFrame = panel.frame
                    let delta = minEditorPanelHeight - panel.frame.height
                    var expanded = panel.frame
                    expanded.origin.y -= delta
                    expanded.size.height = minEditorPanelHeight
                    if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
                        expanded.origin.y = max(visible.minY + 4, min(expanded.origin.y, visible.maxY - expanded.size.height))
                    }
                    panel.setFrame(expanded, display: true, animate: false)
                }
            } else if settings.overlayMode == .pinned {
                if let frameTracker {
                    let expandedHeight = frameTracker.menuBarHeight + max(settings.textAreaHeight, 190)
                    frameTracker.visibleHeight = expandedHeight
                }
            }
        }
    }

    func commitInlineEdit(_ editedSegment: String, resumeAfterSave: Bool) {
        guard overlayContent.isInlineEditing,
              let context = overlayContent.inlineEditContext else { return }

        let raw = overlayContent.rawText.isEmpty ? activePromptText : overlayContent.rawText
        let result: PromptInlineEditResult
        do {
            result = try PromptInlineEditor.apply(
                editedSegment: editedSegment,
                to: raw,
                context: context
            )
        } catch PromptInlineEditError.emptyScriptNotAllowed {
            overlayContent.inlineEditError = "Script cannot be empty. Enter text or cancel."
            return
        } catch {
            overlayContent.inlineEditError = "Unable to apply edit."
            return
        }

        let settings = NotchSettings.shared
        let now = ProcessInfo.processInfo.systemUptime
        activePromptText = result.updatedRawText
        overlayContent.rawText = result.updatedRawText

        let finalPromptScript: PromptScript
        let finalPreservedOffset: Int
        let finalDisplayWords: [String]
        let finalParagraphBreaks: Set<Int>
        let finalTotalChars: Int
        let recognitionText: String

        if settings.displayMode == .talkingPoints {
            let oldCount = overlayContent.talkingPointsDeck?.cards.count ?? 0
            let newDeck = TalkingPointsParser.parse(
                result.updatedRawText,
                targetWPM: overlayContent.targetWPM,
                defaultCardSeconds: settings.talkingPointsDefaultCardSeconds
            )
            let clampedCard = max(0, min(overlayContent.activeCardIndex, max(0, newDeck.cards.count - 1)))
            if newDeck.cards.count < oldCount && clampedCard != overlayContent.activeCardIndex {
                overlayContent.cardElapsedSeconds = 0
            }
            overlayContent.activeCardIndex = clampedCard
            overlayContent.talkingPointsDeck = newDeck
            overlayContent.talkingPointsDeckRevision &+= 1
            finalPromptScript = newDeck.spokenPromptScript
            finalPreservedOffset = newDeck.cards.indices.contains(clampedCard)
                ? newDeck.cards[clampedCard].promptCharacterRange.lowerBound
                : 0
            finalDisplayWords = finalPromptScript.words.map(\.text)
            finalParagraphBreaks = []
            finalTotalChars = finalPromptScript.characterCount
            recognitionText = finalPromptScript.text
        } else {
            finalPromptScript = result.updatedPromptScript
            finalPreservedOffset = result.preservedPromptOffset
            finalDisplayWords = finalPromptScript.words.map(\.text)
            finalParagraphBreaks = paragraphBreakWordIndices(in: result.updatedRawText, script: finalPromptScript)
            finalTotalChars = finalPromptScript.characterCount
            recognitionText = result.updatedRawText
        }

        overlayContent.words = finalDisplayWords
        overlayContent.promptScript = finalPromptScript
        overlayContent.paragraphBreakBeforeWordIndices = finalParagraphBreaks
        overlayContent.totalCharCount = finalTotalChars
        overlayContent.contentRevision = OverlayContent.allocateContentRevision()
        refreshPronunciationHintsForCurrentContent()
        overlayContent.inlineEditTargetCharOffset = finalPreservedOffset
        overlayContent.inlineEditError = nil

        // Update speech recognizer & take analytics in-place without resetting timers or recording false retakes.
        if settings.listeningMode != .classic {
            updateSpeechRecognitionText(recognitionText, preservingCharCount: finalPreservedOffset)
        }
        takeSession.updateScript(
            finalPromptScript,
            preservingCharacterOffset: finalPreservedOffset,
            at: now
        )

        // Increment revision AFTER words/promptScript/targetOffset are all updated.
        overlayContent.inlineEditRevision &+= 1

        // Persist & propagate to ExternalDisplay, BrowserServer, DirectorServer, and ScriptLibraryStore.
        let preservedWordProgress = PromptInlineEditor.displayWordProgress(
            forPromptOffset: finalPreservedOffset,
            inDisplayWords: finalDisplayWords,
            prompt: finalPromptScript
        )
        TextreamService.shared.persistAndPropagateInlineEdit(
            updatedRawText: result.updatedRawText,
            displayWords: finalDisplayWords,
            promptScript: finalPromptScript,
            paragraphBreakBeforeWordIndices: finalParagraphBreaks,
            totalCharCount: finalTotalChars,
            talkingPointsDeck: overlayContent.talkingPointsDeck,
            preservedPromptOffset: finalPreservedOffset,
            preservedWordProgress: preservedWordProgress
        )

        exitInlineEdit(reactivatePreviousApp: true)

        if resumeAfterSave {
            triggerResume()
        }
    }

    func cancelInlineEdit() {
        guard overlayContent.isInlineEditing else { return }
        // Cancel ALWAYS keeps the prompter paused so the creator is never ambushed.
        exitInlineEdit(reactivatePreviousApp: true)
    }

    private func exitInlineEdit(reactivatePreviousApp: Bool) {
        let wasEditing = overlayContent.isInlineEditing
        overlayContent.isInlineEditing = false
        overlayContent.inlineEditContext = nil
        overlayContent.inlineEditError = nil

        let settings = NotchSettings.shared
        if let panel {
            if settings.overlayMode == .floating {
                if let movable = preInlineEditMovableByBackground {
                    panel.isMovableByWindowBackground = movable
                }
                if let ignores = preInlineEditIgnoresMouseEvents {
                    panel.ignoresMouseEvents = ignores
                }
                if let savedFrame = preInlineEditPanelFrame {
                    var restored = panel.frame
                    let heightDelta = restored.size.height - savedFrame.size.height
                    restored.size.height = savedFrame.size.height
                    restored.origin.y += heightDelta
                    if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
                        restored.origin.y = max(visible.minY + 4, min(restored.origin.y, visible.maxY - restored.size.height))
                    }
                    panel.setFrame(restored, display: true, animate: true)
                }
            } else if settings.overlayMode == .pinned, let frameTracker {
                frameTracker.visibleHeight = frameTracker.menuBarHeight + settings.textAreaHeight
            }
        }
        preInlineEditPanelFrame = nil
        preInlineEditMovableByBackground = nil
        preInlineEditIgnoresMouseEvents = nil

        if wasEditing && isShowing && !isDismissing {
            if settings.overlayMode == .pinned && settings.notchDisplayMode == .followMouse {
                startMouseTracking()
            } else if settings.overlayMode == .floating && settings.followCursorWhenUndocked {
                startCursorTracking()
            }
        }

        let appToRestore = previousFrontmostApp
        previousFrontmostApp = nil
        if reactivatePreviousApp,
           let appToRestore,
           !appToRestore.isTerminated {
            if appToRestore.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                appToRestore.activate()
            } else if let panel, panel.isKeyWindow {
                panel.resignKey()
                if let mainWindow = NSApp.windows.first(where: { $0.isVisible && !($0 is PrompterPanel) && $0.canBecomeKey }) {
                    mainWindow.makeKey()
                }
            }
        }
    }

    private func screenUnderMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
    }

    private func startMouseTracking() {
        mouseTrackingTimer?.cancel()
        mouseTrackingTimer = Timer.publish(every: 0.3, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.checkMouseScreen()
            }
    }

    private func stopMouseTracking() {
        mouseTrackingTimer?.cancel()
        mouseTrackingTimer = nil
    }

    private func startCursorTracking() {
        cursorTrackingTimer?.cancel()
        cursorTrackingTimer = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.updateCursorPosition()
            }
    }

    private func stopCursorTracking() {
        cursorTrackingTimer?.cancel()
        cursorTrackingTimer = nil
    }

    private func updateCursorPosition() {
        guard let panel else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = screenUnderMouse() ?? panel.screen ?? NSScreen.main else { return }
        let frame = cursorFollowingFrame(mouse: mouse, panelSize: panel.frame.size, screen: screen)
        panel.setFrame(frame, display: false)
    }

    private func cursorFollowingFrame(mouse: NSPoint, panelSize: NSSize, screen: NSScreen) -> NSRect {
        let screenFrame = screen.frame

        let minimumX = screenFrame.minX + screenEdgeMargin
        let maximumX = max(minimumX, screenFrame.maxX - panelSize.width - screenEdgeMargin)
        let x = min(max(mouse.x + cursorOffset, minimumX), maximumX)

        let minimumY = screenFrame.minY + screenEdgeMargin
        let maximumY = max(minimumY, screen.visibleFrame.maxY - panelSize.height)
        let y = min(max(mouse.y - panelSize.height, minimumY), maximumY)

        return NSRect(origin: NSPoint(x: x, y: y), size: panelSize)
    }

    private func checkMouseScreen() {
        guard let panel, let frameTracker else { return }
        guard let mouseScreen = screenUnderMouse() else { return }
        let mouseScreenID = mouseScreen.displayID
        guard mouseScreenID != currentScreenID else { return }

        // Mouse moved to a different screen — reposition the notch
        // Keep the same panel dimensions since the SwiftUI view's menuBarHeight is fixed
        currentScreenID = mouseScreenID
        let screenFrame = mouseScreen.frame

        frameTracker.screenMidX = screenFrame.midX
        frameTracker.screenMaxY = screenFrame.maxY

        let w = frameTracker.visibleWidth
        let h = frameTracker.visibleHeight
        let x = screenFrame.midX - w / 2
        let y = screenFrame.maxY - h
        let detachedCameraPanel = detachCameraPreviewPanelForScreenMove()
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
        reattachCameraPreviewPanelAfterScreenMove(detachedCameraPanel, on: mouseScreen)
    }

    private func showPinned(settings: NotchSettings, screen: NSScreen) {
        let notchWidth = settings.notchWidth
        let textAreaHeight = settings.textAreaHeight
        let screenFrame = screen.frame
        let visibleFrame = screen.visibleFrame

        // Menu bar / notch height from top of screen
        let menuBarHeight = screenFrame.maxY - visibleFrame.maxY

        let tracker = NotchFrameTracker()
        tracker.screenMidX = screenFrame.midX
        tracker.screenMaxY = screenFrame.maxY
        tracker.menuBarHeight = menuBarHeight
        // Set full expanded dimensions so mouse tracking uses the correct size
        tracker.visibleWidth = notchWidth
        tracker.visibleHeight = menuBarHeight + textAreaHeight
        tracker.onFrameUpdated = { [weak self] in
            self?.repositionCameraPreviewPanel()
        }
        self.frameTracker = tracker
        self.currentScreenID = screen.displayID

        let overlayView = NotchOverlayView(
            content: overlayContent,
            speechRecognizer: speechRecognizer,
            menuBarHeight: menuBarHeight,
            frameTracker: tracker,
            takeSession: takeSession,
            takeHistoryStore: takeHistoryStore,
            onSkipPreRoll: { [weak self] in self?.skipPreRoll() },
            onDismiss: { [weak self] in self?.dismiss() },
            onRequestAccessibilityAccess: { [weak self] in self?.requestAccessibilityFromOverlay() },
            onDismissAccessibilityBanner: { [weak self] in self?.dismissAccessibilityBanner() },
            onRequestInlineEdit: { [weak self] in self?.beginInlineEdit() },
            onSaveInlineEditPaused: { [weak self] text in self?.commitInlineEdit(text, resumeAfterSave: false) },
            onSaveInlineEditAndResume: { [weak self] text in self?.commitInlineEdit(text, resumeAfterSave: true) },
            onCancelInlineEdit: { [weak self] in self?.cancelInlineEdit() },
            onPreviousCard: { [weak self] in self?.rewindTalkingPointCard() },
            onNextCard: { [weak self] in self?.advanceTalkingPointCard() },
            onRewindAction: { [weak self] in self?.triggerRewindSentence() },
            onTogglePause: { [weak self] in self?.triggerTogglePause() },
            onToggleCameraPreview: { [weak self] in self?.toggleCameraPreview() }
        )
        .preferredColorScheme(.dark)
        let contentView = NSHostingView(rootView: overlayView)
        contentView.appearance = NSAppearance(named: .darkAqua)

        // Start panel at full target size (SwiftUI animates the notch shape inside)
        let targetHeight = menuBarHeight + textAreaHeight
        let targetY = screenFrame.maxY - targetHeight
        let xPosition = screenFrame.midX - notchWidth / 2
        let panel = PrompterPanel(
            contentRect: NSRect(x: xPosition, y: targetY, width: notchWidth, height: targetHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        tracker.panel = panel

        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = false
        panel.sharingType = effectivePanelSharingType
        panel.contentView = contentView

        panel.orderFrontRegardless()
        self.panel = panel

        // Start mouse tracking for follow-mouse mode
        if settings.notchDisplayMode == .followMouse {
            startMouseTracking()
        }
    }

    private func showFollowCursor(settings: NotchSettings, screen: NSScreen) {
        let panelWidth = settings.notchWidth
        let panelHeight = settings.textAreaHeight

        let mouse = NSEvent.mouseLocation
        let cursorScreen = screenUnderMouse() ?? screen
        let initialFrame = cursorFollowingFrame(
            mouse: mouse,
            panelSize: NSSize(width: panelWidth, height: panelHeight),
            screen: cursorScreen
        )

        let floatingView = FloatingOverlayView(
            content: overlayContent,
            speechRecognizer: speechRecognizer,
            baseHeight: panelHeight,
            followingCursor: true,
            takeSession: takeSession,
            takeHistoryStore: takeHistoryStore,
            onSkipPreRoll: { [weak self] in self?.skipPreRoll() },
            onDismiss: { [weak self] in self?.dismiss() },
            onRequestAccessibilityAccess: { [weak self] in self?.requestAccessibilityFromOverlay() },
            onDismissAccessibilityBanner: { [weak self] in self?.dismissAccessibilityBanner() },
            onRequestInlineEdit: { [weak self] in self?.beginInlineEdit() },
            onSaveInlineEditPaused: { [weak self] text in self?.commitInlineEdit(text, resumeAfterSave: false) },
            onSaveInlineEditAndResume: { [weak self] text in self?.commitInlineEdit(text, resumeAfterSave: true) },
            onCancelInlineEdit: { [weak self] in self?.cancelInlineEdit() },
            onPreviousCard: { [weak self] in self?.rewindTalkingPointCard() },
            onNextCard: { [weak self] in self?.advanceTalkingPointCard() },
            onRewindAction: { [weak self] in self?.triggerRewindSentence() },
            onTogglePause: { [weak self] in self?.triggerTogglePause() }
        )
        .preferredColorScheme(settings.appAppearance.colorScheme)
        let contentView = NSHostingView(rootView: floatingView)
        contentView.appearance = settings.appAppearance.nsAppearance

        let panel = PrompterPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = settings.appAppearance.nsAppearance
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = true
        panel.sharingType = effectivePanelSharingType
        panel.contentView = contentView

        panel.orderFrontRegardless()
        self.panel = panel

        startCursorTracking()
    }

    private func showFullscreen(settings: NotchSettings, screen: NSScreen) {
        let screenFrame = screen.frame

        let fullscreenView = ExternalDisplayView(
            content: overlayContent,
            speechRecognizer: speechRecognizer,
            mirrorAxis: nil,
            handlesAutoNextPage: true,
            takeSession: takeSession,
            takeHistoryStore: takeHistoryStore,
            onSkipPreRoll: { [weak self] in self?.skipPreRoll() },
            onDismiss: { [weak self] in self?.dismiss() },
            onRequestInlineEdit: { [weak self] in self?.beginInlineEdit() },
            onSaveInlineEditPaused: { [weak self] text in self?.commitInlineEdit(text, resumeAfterSave: false) },
            onSaveInlineEditAndResume: { [weak self] text in self?.commitInlineEdit(text, resumeAfterSave: true) },
            onCancelInlineEdit: { [weak self] in self?.cancelInlineEdit() },
            onPreviousCard: { [weak self] in self?.rewindTalkingPointCard() },
            onNextCard: { [weak self] in self?.advanceTalkingPointCard() },
            onTogglePause: { [weak self] in self?.triggerTogglePause() },
            onToggleCameraPreview: { [weak self] in self?.toggleCameraPreview() }
        )
        .preferredColorScheme(.dark)
        let contentView = NSHostingView(rootView: fullscreenView)
        contentView.appearance = NSAppearance(named: .darkAqua)

        let panel = PrompterPanel(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = true
        panel.backgroundColor = .black
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = false
        panel.sharingType = effectivePanelSharingType
        panel.contentView = contentView
        panel.setFrame(screenFrame, display: true)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func showFloating(settings: NotchSettings, screenFrame: CGRect) {
        let panelWidth = settings.notchWidth
        let panelHeight = settings.textAreaHeight

        let xPosition = screenFrame.midX - panelWidth / 2
        let yPosition = screenFrame.midY - panelHeight / 2 + 100

        let floatingView = FloatingOverlayView(
            content: overlayContent,
            speechRecognizer: speechRecognizer,
            baseHeight: panelHeight,
            takeSession: takeSession,
            takeHistoryStore: takeHistoryStore,
            onSkipPreRoll: { [weak self] in self?.skipPreRoll() },
            onDismiss: { [weak self] in self?.dismiss() },
            onRequestAccessibilityAccess: { [weak self] in self?.requestAccessibilityFromOverlay() },
            onDismissAccessibilityBanner: { [weak self] in self?.dismissAccessibilityBanner() },
            onRequestInlineEdit: { [weak self] in self?.beginInlineEdit() },
            onSaveInlineEditPaused: { [weak self] text in self?.commitInlineEdit(text, resumeAfterSave: false) },
            onSaveInlineEditAndResume: { [weak self] text in self?.commitInlineEdit(text, resumeAfterSave: true) },
            onCancelInlineEdit: { [weak self] in self?.cancelInlineEdit() },
            onPreviousCard: { [weak self] in self?.rewindTalkingPointCard() },
            onNextCard: { [weak self] in self?.advanceTalkingPointCard() },
            onRewindAction: { [weak self] in self?.triggerRewindSentence() },
            onTogglePause: { [weak self] in self?.triggerTogglePause() },
            onEnsureMinimumDoneHeight: { [weak self] minHeight in
                self?.ensureFloatingMinimumDoneHeight(minHeight)
            },
            onToggleCameraPreview: { [weak self] in self?.toggleCameraPreview() }
        )
        .preferredColorScheme(settings.appAppearance.colorScheme)
        let contentView = NSHostingView(rootView: floatingView)
        contentView.appearance = settings.appAppearance.nsAppearance

        let panel = PrompterPanel(
            contentRect: NSRect(x: xPosition, y: yPosition, width: panelWidth, height: panelHeight),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.appearance = settings.appAppearance.nsAppearance
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = false
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: 280, height: panelHeight)
        panel.maxSize = NSSize(width: 500, height: panelHeight + 350)
        panel.sharingType = effectivePanelSharingType
        panel.contentView = contentView

        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func ensureFloatingMinimumDoneHeight(_ minimumHeight: CGFloat) {
        guard let panel, NotchSettings.shared.overlayMode == .floating else { return }
        guard panel.frame.height < minimumHeight else { return }
        let delta = minimumHeight - panel.frame.height
        var expanded = panel.frame
        expanded.origin.y -= delta
        expanded.size.height = minimumHeight
        if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
            expanded.origin.y = max(visible.minY + 4, min(expanded.origin.y, visible.maxY - expanded.size.height))
        }
        panel.setFrame(expanded, display: true, animate: false)
    }

    @discardableResult
    private func finalizeActiveSessionIfNeeded(
        notifyEnding: Bool,
        obsOutputFilename: String? = nil
    ) -> UUID? {
        if let obsOutputFilename {
            takeSession.recordPendingOBSOutputFilename(obsOutputFilename)
        }
        let result = takeSession.finalizeAndPersist(
            at: ProcessInfo.processInfo.systemUptime,
            store: takeHistoryStore,
            isCompletionFreeze: false,
            roughCutOptions: NotchSettings.shared.roughCutOptions
        )
        if let result {
            TextreamService.shared.recordLastTake(result.record)
            if !NotchSettings.shared.hasCompletedFirstSession {
                NotchSettings.shared.hasCompletedFirstSession = true
            }
        } else if takeSession.hasMeaningfulContent && !NotchSettings.shared.hasCompletedFirstSession {
            NotchSettings.shared.hasCompletedFirstSession = true
        }
        let persistedID = result?.record.id ?? takeSession.finalizedSnapshot?.record.id
        if notifyEnding && !hasNotifiedSessionEnding {
            hasNotifiedSessionEnding = true
            onSessionEnding?(persistedID)
        }
        return persistedID
    }

    func finalizeBeforeTermination() {
        guard panel != nil else { return }
        _ = finalizeActiveSessionIfNeeded(notifyEnding: false)
    }

    func dismiss(obsOutputFilename: String? = nil) {
        guard !isDismissing else { return }
        if overlayContent.isInlineEditing {
            exitInlineEdit(reactivatePreviousApp: false)
        }
        isDismissing = true
        sessionAllowScreenShareOverride = false
        overlayContent.allowScreenShareForThisTake = false
        overlayContent.isClassicPaused = true
        talkingPointsTimer?.cancel()
        talkingPointsTimer = nil
        overlayContent.showSmartFitPopover = false

        // Synchronously stop pre-roll/reset-cue, camera preview, global/local key monitors, and speech capture
        cancelPreRoll()
        hideCameraPreview(reason: .prompterDismissed)
        overlayContent.resetTransientHookAndPreRollState()
        TextreamService.shared.clearActiveHookSessionPlan()
        removeKeyMonitor()
        MainActor.assumeIsolated {
            AccessibilityPermissionMonitor.shared.stopPolling()
        }

        _ = finalizeActiveSessionIfNeeded(
            notifyEnding: true,
            obsOutputFilename: obsOutputFilename
        )

        // Trigger the shrink animation
        activeSessionSpeechLocaleIdentifier = nil
        speechRecognizer.shouldDismiss = true
        speechRecognizer.forceStop()

        scheduleDelayedPanelTeardown()
    }

    private func scheduleDelayedPanelTeardown() {
        dismissGeneration &+= 1
        let expectedDismissGeneration = dismissGeneration
        let expectedSessionGeneration = sessionGeneration
        pendingDismissWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.dismissGeneration == expectedDismissGeneration,
                  self.sessionGeneration == expectedSessionGeneration else { return }
            self.pendingDismissWorkItem = nil
            self.stopMouseTracking()
            self.stopCursorTracking()
            self.talkingPointsTimer?.cancel()
            self.talkingPointsTimer = nil
            self.removeStopButton()
            self.removeKeyMonitor()
            self.cancellables.removeAll()
            self.panel?.orderOut(nil)
            self.panel = nil
            self.frameTracker = nil
            self.endKeepAwakeActivity()
            self.speechRecognizer.shouldDismiss = false
            self.isDismissing = false
            self.onComplete?()
        }
        pendingDismissWorkItem = workItem
        // Wait for animation, then remove panel
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: workItem)
    }

    func triggerRewindSentence() {
        guard !isDismissing, !takeSession.isAwaitingOBSStart, !overlayContent.isPreRollActive, !overlayContent.isInlineEditing else { return }
        if NotchSettings.shared.displayMode == .talkingPoints {
            if overlayContent.cardElapsedSeconds > 3 {
                overlayContent.cardElapsedSeconds = 0
                if let deck = overlayContent.talkingPointsDeck,
                   deck.cards.indices.contains(overlayContent.activeCardIndex),
                   NotchSettings.shared.listeningMode != .classic {
                    let targetOffset = deck.cards[overlayContent.activeCardIndex].promptCharacterRange.lowerBound
                    speechRecognizer.jumpTo(charOffset: targetOffset, forceTaskRestart: true)
                }
            } else {
                rewindTalkingPointCard()
            }
            return
        }
        if NotchSettings.shared.listeningMode == .wordTracking {
            speechRecognizer.rewindSentence()
        } else {
            speechRecognizer.rewindSentenceRevision &+= 1
        }
    }

    func triggerTogglePause() {
        guard !isDismissing, !takeSession.isAwaitingOBSStart, !overlayContent.isInlineEditing else { return }
        if overlayContent.isPreRollActive {
            skipPreRoll()
            return
        }
        if NotchSettings.shared.listeningMode == .classic {
            overlayContent.isClassicPaused.toggle()
        } else if speechRecognizer.isListening || speechRecognizer.isStarting {
            speechRecognizer.stop()
        } else {
            speechRecognizer.resume()
        }
    }

    func triggerPause() {
        guard !isDismissing, !takeSession.isAwaitingOBSStart, !overlayContent.isPreRollActive, !overlayContent.isInlineEditing else { return }
        if NotchSettings.shared.listeningMode == .classic {
            overlayContent.isClassicPaused = true
        } else if speechRecognizer.isListening || speechRecognizer.isStarting {
            speechRecognizer.stop()
        }
    }

    func triggerResume() {
        guard !isDismissing, !takeSession.isAwaitingOBSStart, !overlayContent.isInlineEditing else { return }
        if overlayContent.isPreRollActive {
            skipPreRoll()
            return
        }
        if NotchSettings.shared.listeningMode == .classic {
            overlayContent.isClassicPaused = false
        } else if !speechRecognizer.isListening && !speechRecognizer.isStarting {
            speechRecognizer.resume()
        }
    }

    func triggerAdjustSpeed(delta: Double) {
        guard !isDismissing, !takeSession.isAwaitingOBSStart, !overlayContent.isPreRollActive, !overlayContent.isInlineEditing else { return }
        let next = min(8.0, max(0.5, (NotchSettings.shared.scrollSpeed + delta) * 2.0) / 2.0)
        NotchSettings.shared.scrollSpeed = (next * 2).rounded() / 2
    }

    func triggerDropMarker(label: String = "Studio Marker") {
        guard !isDismissing, !takeSession.isAwaitingOBSStart, !overlayContent.isPreRollActive, !overlayContent.isInlineEditing else { return }
        overlayContent.lastMarkerLabel = label
        overlayContent.manualMarkerRevision &+= 1
    }

    private func handleStudioAction(_ action: StudioKeyAction) {
        guard !isDismissing else { return }
        if takeSession.isAwaitingOBSStart && action != .stop {
            return
        }
        if overlayContent.isInlineEditing {
            if action == .stop {
                cancelInlineEdit()
            }
            return
        }
        if overlayContent.isPreRollActive {
            switch action {
            case .togglePause:
                skipPreRoll()
            case .nextPage:
                if overlayContent.isHookResetCueActive {
                    skipPreRoll()
                }
            case .stop:
                dismiss()
            case .rewindSentence, .previousPage, .speedUp, .speedDown, .dropMarker, .editCurrentLine:
                break
            }
            return
        }

        switch action {
        case .togglePause:
            triggerTogglePause()
        case .rewindSentence:
            triggerRewindSentence()
        case .nextPage:
            if NotchSettings.shared.displayMode == .talkingPoints {
                advanceTalkingPointCard()
            } else {
                TextreamService.shared.advanceToNextPage()
            }
        case .previousPage:
            if NotchSettings.shared.displayMode == .talkingPoints {
                rewindTalkingPointCard()
            } else {
                TextreamService.shared.goToPreviousPage()
            }
        case .speedUp:
            triggerAdjustSpeed(delta: 0.5)
        case .speedDown:
            triggerAdjustSpeed(delta: -0.5)
        case .dropMarker:
            triggerDropMarker()
        case .editCurrentLine:
            beginInlineEdit()
        case .stop:
            if overlayContent.showSmartFitPopover {
                overlayContent.showSmartFitPopover = false
            } else if overlayContent.showPagePicker {
                overlayContent.showPagePicker = false
            } else {
                dismiss()
            }
        }
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        MainActor.assumeIsolated {
            hardwareBridge.onAction = { [weak self] action in
                self?.handleStudioAction(action)
            }
            hardwareBridge.start()

            let status = resolveKeyMonitor().start(
                globalEnabled: NotchSettings.shared.globalHotkeysEnabled
            ) { [weak self] action in
                self?.handleStudioAction(action)
            }
            overlayContent.hotkeyMonitorStatus = status
        }

        NotificationCenter.default.publisher(for: .accessibilityTrustDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshKeyMonitor()
            }
            .store(in: &cancellables)
    }

    private func forceClose(releaseLocalModel: Bool = true) {
        if overlayContent.isInlineEditing {
            exitInlineEdit(reactivatePreviousApp: false)
        }
        dismissGeneration &+= 1
        sessionAllowScreenShareOverride = false
        overlayContent.allowScreenShareForThisTake = false
        pendingDismissWorkItem?.cancel()
        pendingDismissWorkItem = nil
        overlayContent.showSmartFitPopover = false
        cancelPreRoll()
        hideCameraPreview(reason: .prompterForceClosed)
        overlayContent.resetTransientHookAndPreRollState()
        talkingPointsTimer?.cancel()
        talkingPointsTimer = nil
        MainActor.assumeIsolated {
            AccessibilityPermissionMonitor.shared.stopPolling()
        }
        if panel != nil {
            _ = finalizeActiveSessionIfNeeded(notifyEnding: true)
        }
        stopMouseTracking()
        stopCursorTracking()
        removeStopButton()
        removeKeyMonitor()
        cancellables.removeAll()
        activeSessionSpeechLocaleIdentifier = nil
        if releaseLocalModel {
            speechRecognizer.forceStop()
        } else {
            speechRecognizer.stop()
        }
        speechRecognizer.recognizedCharCount = 0
        speechRecognizer.retakeCount = 0
        speechRecognizer.lastSpokenText = ""
        speechRecognizer.audioLevels = Array(repeating: 0, count: 30)
        speechRecognizer.error = nil
        speechRecognizer.permissionSettingsURL = nil
        panel?.orderOut(nil)
        panel = nil
        frameTracker = nil
        endKeepAwakeActivity()
        speechRecognizer.shouldDismiss = false
        speechRecognizer.shouldAdvancePage = false
        isDismissing = false
        hasNotifiedSessionEnding = false
        onComplete = nil
        onSessionEnding = nil
    }

    private func observeDismiss() {
        // Single timer polls all conditions instead of separate timers
        Timer.publish(every: 0.1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }

                // Talking Points Smart Follow voice auto-advance
                self.checkTalkingPointsVoiceAdvance()

                // Check for page advance
                if self.speechRecognizer.shouldAdvancePage {
                    self.speechRecognizer.shouldAdvancePage = false
                    if !self.takeSession.isAwaitingOBSStart, !self.overlayContent.isInlineEditing {
                        self.onNextPage?()
                    }
                }

                // Check for page jump from page picker
                if let targetIndex = self.overlayContent.jumpToPageIndex {
                    self.overlayContent.jumpToPageIndex = nil
                    if !self.takeSession.isAwaitingOBSStart, !self.overlayContent.isInlineEditing {
                        TextreamService.shared.jumpToPage(index: targetIndex)
                    }
                }

                // Check for dismiss
                if self.speechRecognizer.shouldDismiss, !self.isDismissing {
                    self.dismiss()
                }
            }
            .store(in: &cancellables)
    }

    private func beginKeepAwakeActivity() {
        endKeepAwakeActivity()
        keepAwakeActivity = ProcessInfo.processInfo.beginActivity(
            options: [
                .userInitiated,
                .idleSystemSleepDisabled,
                .idleDisplaySleepDisabled
            ],
            reason: "Dante for Creators reading session"
        )
    }

    private func endKeepAwakeActivity() {
        guard let keepAwakeActivity else { return }
        ProcessInfo.processInfo.endActivity(keepAwakeActivity)
        self.keepAwakeActivity = nil
    }

    func updateKeepAwakeActivity(enabled: Bool) {
        if enabled && isShowing {
            beginKeepAwakeActivity()
        } else {
            endKeepAwakeActivity()
        }
    }

    var isShowing: Bool {
        panel != nil && !isDismissing
    }

    // MARK: - Floating Stop & Edit Pill (Follow-Cursor Mode)

    private func showStopButton(on screen: NSScreen) {
        guard stopButtonPanel == nil else { return }

        let pillWidth: CGFloat = 118
        let pillHeight: CGFloat = 36
        let margin: CGFloat = 8
        let screenFrame = screen.frame
        let visibleFrame = screen.visibleFrame
        let menuBarBottom = visibleFrame.maxY
        let x = screenFrame.midX - pillWidth / 2
        let y = menuBarBottom - pillHeight - margin

        let stopView = NSHostingView(rootView: StopButtonView(
            content: overlayContent,
            takeSession: takeSession,
            onToggleCameraPreview: { [weak self] in self?.toggleCameraPreview() },
            onEditInline: { [weak self] in self?.beginInlineEdit() },
            onStop: { [weak self] in self?.dismiss() }
        ))

        let panel = PrompterPanel(
            contentRect: NSRect(x: x, y: y, width: pillWidth, height: pillHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = false
        panel.sharingType = effectivePanelSharingType
        panel.contentView = stopView
        panel.orderFrontRegardless()
        stopButtonPanel = panel
    }

    private func removeStopButton() {
        if let stopPanel = stopButtonPanel, cameraPreviewPanel?.parent === stopPanel {
            hideCameraPreview(reason: .prompterDismissed)
        }
        stopButtonPanel?.orderOut(nil)
        stopButtonPanel = nil
    }

    private func removeKeyMonitor() {
        MainActor.assumeIsolated {
            hardwareBridge.stop()
            keyMonitor?.stop()
        }
    }
}

// MARK: - Floating Stop & Edit Pill View

struct StopButtonView: View {
    var content: OverlayContent? = nil
    var takeSession: TakeSessionController? = nil
    var onToggleCameraPreview: (() -> Void)? = nil
    var onEditInline: (() -> Void)? = nil
    let onStop: () -> Void

    private let palette = DantePalette(colorScheme: .dark)

    private var editDisabled: Bool {
        let arming = takeSession?.isAwaitingOBSStart ?? false
        let contentLocked = content.map { $0.isPreRollActive || $0.isInlineEditing } ?? false
        return arming || contentLocked
    }

    private var cameraDisabled: Bool {
        (takeSession?.isAwaitingOBSStart ?? false) || (content?.isInlineEditing ?? false)
    }

    private var isCameraVisible: Bool {
        content?.isCameraPreviewVisible ?? false
    }

    var body: some View {
        HStack(spacing: 6) {
            if let onToggleCameraPreview {
                Button(action: onToggleCameraPreview) {
                    Image(systemName: isCameraVisible ? "video.fill" : "video")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(isCameraVisible ? palette.accent : palette.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(cameraDisabled)
                .opacity(cameraDisabled ? 0.35 : 1)
                .accessibilityLabel(isCameraVisible ? "Hide framing preview" : "Show framing preview")
                .help("Toggle framing preview (⌥⌘K)")
            }

            if let onEditInline {
                Button(action: onEditInline) {
                    Image(systemName: "pencil.line")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(palette.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(editDisabled)
                .opacity(editDisabled ? 0.35 : 1)
                .accessibilityLabel("Edit current line")
                .help("Edit current line (E / ⌘E)")
            }

            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(palette.statusDanger)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop prompter")
            .help("Stop prompter (Esc)")
        }
    }
}

private struct StudioOverlayIconButton: View {
    let systemImage: String
    let isActive: Bool
    var isLoading: Bool = false
    let palette: DantePalette
    var surfaceOverride: Color? = nil

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .tint(isActive ? .white : palette.textSecondary)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
            }
        }
        .foregroundStyle(isActive ? Color.white : palette.textSecondary)
        .frame(width: 24, height: 24)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isActive ? palette.accent : (surfaceOverride ?? palette.surface))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    isActive ? palette.accent.opacity(0.6) : palette.borderStrong,
                    lineWidth: 1
                )
        )
    }
}

private struct StudioPaceBadge: View {
    let snapshot: PaceSnapshot
    let compact: Bool
    let palette: DantePalette

    private var indicatorColor: Color {
        switch snapshot.status {
        case .onPace: return palette.statusSuccess
        case .slow:   return palette.statusWarning
        case .fast:   return palette.accent
        }
    }

    private var statusAccessibilityName: String {
        switch snapshot.status {
        case .onPace: return "On pace"
        case .slow:   return "Slower than target"
        case .fast:   return "Faster than target"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(indicatorColor)
                .frame(width: 5, height: 5)
            Text(compact ? snapshot.wpmLabel : snapshot.compactReadout)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pace: \(statusAccessibilityName), \(compact ? snapshot.wpmLabel : snapshot.compactReadout)")
    }
}

// `StudioTakeSummaryView` moved to `Textream/Studio/Views/StudioTakeSummaryView.swift` (`#146` MNT-4).

// MARK: - Studio Pre-Roll Countdown Overlay

struct StudioPreRollOverlayView: View {
    let remaining: Int
    let total: Int
    let palette: DantePalette
    var showsControls: Bool = true
    var announcesBeats: Bool = true
    var headlineOverride: String? = nil
    var skipTitleOverride: String? = nil
    var onSkip: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var resolvedHeadline: String {
        headlineOverride ?? "GET READY"
    }

    private var resolvedSkipTitle: String {
        skipTitleOverride ?? "Start Now"
    }

    private var resolvedCompactSkipTitle: String {
        skipTitleOverride != nil ? "Next" : "Start"
    }

    private var progress: CGFloat {
        guard total > 0 else { return 0 }
        return min(1, max(0, CGFloat(remaining) / CGFloat(total)))
    }

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let width = geo.size.width

            Group {
                if height < 52 {
                    ultraCompactInlinePill(availableHeight: height)
                } else if height < 148 {
                    compactHorizontalPill
                } else if height < 240 {
                    mediumVerticalCard
                } else {
                    largeStudioCard(availableSize: CGSize(width: width, height: height))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(resolvedHeadline), \(remaining) \(remaining == 1 ? "second" : "seconds")")
        .onAppear {
            announceRemaining(remaining)
        }
        .onChange(of: remaining) { _, newValue in
            announceRemaining(newValue)
        }
    }

    private func announceRemaining(_ value: Int) {
        guard announcesBeats, value > 0 else { return }
        AccessibilityNotification.Announcement("\(value)").post()
    }

    private func ultraCompactInlinePill(availableHeight: CGFloat) -> some View {
        let ringDiameter = min(24, max(18, availableHeight - 6))
        return HStack(spacing: 8) {
            progressRing(diameter: ringDiameter, lineWidth: 2, fontSize: max(10, ringDiameter * 0.52))

            Text(headlineOverride != nil ? "\(resolvedHeadline) · \(remaining)s" : "Starting in \(remaining)s")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
                .monospacedDigit()
                .lineLimit(1)
                .accessibilityLabel("\(resolvedHeadline), \(remaining) \(remaining == 1 ? "second" : "seconds")")

            if showsControls {
                HStack(spacing: 5) {
                    if let onSkip {
                        Button(resolvedCompactSkipTitle, action: onSkip)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(palette.accent, in: Capsule())
                            .buttonStyle(.plain)
                            .accessibilityLabel(resolvedSkipTitle)
                            .help("Skip countdown and start immediately (Space)")
                    }
                    if let onCancel {
                        Button(action: onCancel) {
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(palette.textSecondary)
                                .frame(width: 18, height: 18)
                                .background(palette.surface, in: Circle())
                                .overlay(Circle().strokeBorder(palette.borderStrong, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel countdown")
                        .help("Cancel (Esc)")
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
        .background(
            Capsule()
                .fill(palette.elevatedSurface.opacity(0.94))
        )
        .overlay(
            Capsule()
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
    }

    private var compactHorizontalPill: some View {
        HStack(spacing: 10) {
            progressRing(diameter: 32, lineWidth: 2.5, fontSize: 15)

            VStack(alignment: .leading, spacing: 1) {
                Text(resolvedHeadline)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .tracking(0.8)
                    .lineLimit(1)
                Text("Starting in \(remaining)s")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .monospacedDigit()
                    .accessibilityLabel("Starting in \(remaining) \(remaining == 1 ? "second" : "seconds")")
            }

            if showsControls {
                HStack(spacing: 6) {
                    if let onSkip {
                        Button(resolvedSkipTitle, action: onSkip)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(palette.accent, in: Capsule())
                            .buttonStyle(.plain)
                            .help("Skip countdown and start immediately (Space)")
                    }
                    if let onCancel {
                        Button(action: onCancel) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(palette.textSecondary)
                                .frame(width: 22, height: 22)
                                .background(palette.surface, in: Circle())
                                .overlay(Circle().strokeBorder(palette.borderStrong, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel countdown")
                        .help("Cancel (Esc)")
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            Capsule()
                .fill(palette.elevatedSurface.opacity(0.92))
        )
        .overlay(
            Capsule()
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.24), radius: 10, y: 3)
    }

    private var mediumVerticalCard: some View {
        VStack(spacing: 8) {
            Text(resolvedHeadline)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(palette.textSecondary)
                .tracking(1.1)
                .lineLimit(1)

            progressRing(diameter: 62, lineWidth: 3.5, fontSize: 28)

            if showsControls {
                HStack(spacing: 8) {
                    if let onSkip {
                        Button(resolvedSkipTitle, action: onSkip)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(palette.accent, in: Capsule())
                            .buttonStyle(.plain)
                            .help("Skip countdown and start immediately (Space)")
                    }
                    if let onCancel {
                        Button("Cancel", action: onCancel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(palette.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.borderStrong, lineWidth: 1))
                            .buttonStyle(.plain)
                            .help("Cancel (Esc)")
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.elevatedSurface.opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.28), radius: 14, y: 4)
    }

    private func largeStudioCard(availableSize: CGSize) -> some View {
        let minSide = min(availableSize.width, availableSize.height)
        let ringSize = min(132, max(76, minSide * 0.28))
        let numeralSize = max(36, ringSize * 0.46)

        return VStack(spacing: 14) {
            Text(resolvedHeadline)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(palette.textSecondary)
                .tracking(1.5)
                .lineLimit(1)

            progressRing(diameter: ringSize, lineWidth: 5, fontSize: numeralSize)

            if showsControls {
                HStack(spacing: 10) {
                    if let onSkip {
                        Button {
                            onSkip()
                        } label: {
                            Label(resolvedSkipTitle, systemImage: "play.fill")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(palette.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Skip countdown and start immediately (Space)")
                    }
                    if let onCancel {
                        Button("Cancel", action: onCancel)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(palette.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.borderStrong, lineWidth: 1))
                            .buttonStyle(.plain)
                            .help("Cancel (Esc)")
                    }
                }
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 20)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(palette.elevatedSurface.opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.32), radius: 20, y: 6)
    }

    private func progressRing(diameter: CGFloat, lineWidth: CGFloat, fontSize: CGFloat) -> some View {
        ZStack {
            Circle()
                .stroke(palette.borderStrong, lineWidth: lineWidth)

            Circle()
                .trim(from: 0, to: progress)
                .stroke(
                    palette.accent,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: remaining)

            Text("\(remaining)")
                .font(.system(size: fontSize, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(palette.textPrimary)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: remaining)
        }
        .frame(width: diameter, height: diameter)
    }
}

// MARK: - Height-Adaptive Accessibility Fallback Banner

private struct StudioAccessibilityFallbackBanner: View {
    let status: GlobalHotkeyMonitorStatus
    let availableHeight: CGFloat
    let palette: DantePalette
    let onGrantAccess: () -> Void
    let onDismiss: () -> Void

    private var message: String {
        switch status {
        case .localOnlyNeedsRelaunch:
            return "Relaunch Dante to activate global hotkeys"
        default:
            return "Background hotkeys off · Enable Access"
        }
    }

    private var ctaTitle: String {
        status == .localOnlyNeedsRelaunch ? "Settings" : "Grant Access"
    }

    var body: some View {
        if availableHeight >= 96 {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.statusWarning)

                Text(message)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Button(ctaTitle, action: onGrantAccess)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .buttonStyle(.plain)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss background hotkeys notice")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(palette.elevatedSurface.opacity(0.94))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(palette.statusWarning.opacity(0.35), lineWidth: 1)
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        } else if availableHeight >= 56 {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(palette.statusWarning)
                Text(status == .localOnlyNeedsRelaunch ? "Relaunch for global keys" : "Background keys off")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Button(ctaTitle, action: onGrantAccess)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.accent, in: Capsule())
                    .buttonStyle(.plain)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss background hotkeys notice")
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(palette.elevatedSurface.opacity(0.94)))
            .overlay(Capsule().strokeBorder(palette.statusWarning.opacity(0.4), lineWidth: 1))
            .padding(.bottom, 4)
        } else {
            Button(action: onGrantAccess) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.statusWarning)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(palette.elevatedSurface.opacity(0.94)))
                    .overlay(Circle().strokeBorder(palette.statusWarning.opacity(0.45), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(message)
            .accessibilityLabel(message)
            .padding(.trailing, 10)
            .padding(.bottom, 4)
        }
    }
}

// MARK: - Notch Blur View (for transparency mode)

struct NotchBlurView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.blendingMode = .behindWindow
        v.material = .hudWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.appearance = NSAppearance(named: .darkAqua)
    }
}

// MARK: - Dynamic Island Shape (concave top corners, convex bottom corners)

struct DynamicIslandShape: Shape {
    var topInset: CGFloat = 16
    var bottomRadius: CGFloat = 18

    // Enable smooth animation by providing animatable data
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topInset, bottomRadius) }
        set {
            topInset = newValue.first
            bottomRadius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let t = topInset
        let br = bottomRadius
        var p = Path()

        // Start at top-left corner
        p.move(to: CGPoint(x: 0, y: 0))

        // Top-left curve: from (0,0) curve down-right to (t, t)
        // Control at (t, 0) makes it bow DOWNWARD (like DynamicNotchKit)
        p.addQuadCurve(
            to: CGPoint(x: t, y: t),
            control: CGPoint(x: t, y: 0)
        )

        // Left edge down
        p.addLine(to: CGPoint(x: t, y: h - br))

        // Bottom-left convex corner
        p.addQuadCurve(
            to: CGPoint(x: t + br, y: h),
            control: CGPoint(x: t, y: h)
        )

        // Bottom edge
        p.addLine(to: CGPoint(x: w - t - br, y: h))

        // Bottom-right convex corner
        p.addQuadCurve(
            to: CGPoint(x: w - t, y: h - br),
            control: CGPoint(x: w - t, y: h)
        )

        // Right edge up
        p.addLine(to: CGPoint(x: w - t, y: t))

        // Top-right curve: from (w-t, t) curve up-right to (w, 0)
        // Control at (w-t, 0) makes it bow DOWNWARD
        p.addQuadCurve(
            to: CGPoint(x: w, y: 0),
            control: CGPoint(x: w - t, y: 0)
        )

        // Top edge back to start
        p.closeSubpath()
        return p
    }
}

// MARK: - Overlay SwiftUI View

struct NotchOverlayView: View {
    @Bindable var content: OverlayContent
    @Bindable var speechRecognizer: SpeechRecognizer
    let menuBarHeight: CGFloat
    var frameTracker: NotchFrameTracker
    let startExpanded: Bool
    let takeSession: TakeSessionController
    let takeHistoryStore: TakeHistoryStore
    var onSkipPreRoll: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    var onRequestAccessibilityAccess: (() -> Void)? = nil
    var onDismissAccessibilityBanner: (() -> Void)? = nil
    var onRequestInlineEdit: (() -> Void)? = nil
    var onSaveInlineEditPaused: ((String) -> Void)? = nil
    var onSaveInlineEditAndResume: ((String) -> Void)? = nil
    var onCancelInlineEdit: (() -> Void)? = nil
    var onPreviousCard: (() -> Void)? = nil
    var onNextCard: (() -> Void)? = nil
    var onRewindAction: (() -> Void)? = nil
    var onTogglePause: (() -> Void)? = nil
    var onToggleCameraPreview: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private let palette = DantePalette(colorScheme: .dark)

    private var words: [String] { content.words }
    private var totalCharCount: Int { content.totalCharCount }
    private var hasNextPage: Bool { content.hasNextPage }
    private var isTalkingPoints: Bool { NotchSettings.shared.displayMode == .talkingPoints }

    // Animation state - 0.0 = notch size, 1.0 = full size
    @State private var expansion: CGFloat
    @State private var contentVisible: Bool
    @State private var dragStartHeight: CGFloat = -1

    // Timer-based scroll for classic & silence-paused modes
    @State private var timerWordProgress: Double = 0
    @State private var isUserScrolling: Bool = false

    // Auto next page countdown & hover-pausable completion auto-dismiss
    @State private var countdownRemaining: Int = 0
    @State private var countdownTimer: Timer? = nil
    @State private var autoDismissTask: Task<Void, Never>? = nil
    @State private var isHoveringDoneSummary: Bool = false
    @State private var isMenuTracking: Bool = false
    @State private var lastHandledRestartRevision: Int = 0
    @State private var lastHandledInlineEditRevision: Int = 0
    @State private var lastHandledContentResetRevision: Int = 0
    @State private var suppressNextZeroOffsetTelemetry: Bool = false
    @State private var suppressedTelemetryOffset: Int? = nil
    @State private var showRetakeBadge: Bool = false
    @State private var prompterViewportSize: CGSize = CGSize(width: 316, height: 110)

    private let topInset: CGFloat = 16
    private let collapsedInset: CGFloat = 8
    private let compactControlTopSpacing: CGFloat = 8
    private let compactControlFadeHeight: CGFloat = 20

    // macOS notch dimensions (approximate)
    private let notchHeight: CGFloat = 37
    private let notchWidth: CGFloat = 200  // Hardware notch is ~200px wide

    init(
        content: OverlayContent,
        speechRecognizer: SpeechRecognizer,
        menuBarHeight: CGFloat,
        frameTracker: NotchFrameTracker,
        startExpanded: Bool = false,
        takeSession: TakeSessionController? = nil,
        takeHistoryStore: TakeHistoryStore? = nil,
        onSkipPreRoll: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil,
        onRequestAccessibilityAccess: (() -> Void)? = nil,
        onDismissAccessibilityBanner: (() -> Void)? = nil,
        onRequestInlineEdit: (() -> Void)? = nil,
        onSaveInlineEditPaused: ((String) -> Void)? = nil,
        onSaveInlineEditAndResume: ((String) -> Void)? = nil,
        onCancelInlineEdit: (() -> Void)? = nil,
        onPreviousCard: (() -> Void)? = nil,
        onNextCard: (() -> Void)? = nil,
        onRewindAction: (() -> Void)? = nil,
        onTogglePause: (() -> Void)? = nil,
        onToggleCameraPreview: (() -> Void)? = nil
    ) {
        self.content = content
        self.speechRecognizer = speechRecognizer
        self.menuBarHeight = menuBarHeight
        self.frameTracker = frameTracker
        self.startExpanded = startExpanded
        self.takeSession = takeSession ?? TakeSessionController()
        self.takeHistoryStore = takeHistoryStore ?? .shared
        self.onSkipPreRoll = onSkipPreRoll
        self.onDismiss = onDismiss
        self.onRequestAccessibilityAccess = onRequestAccessibilityAccess
        self.onDismissAccessibilityBanner = onDismissAccessibilityBanner
        self.onRequestInlineEdit = onRequestInlineEdit
        self.onSaveInlineEditPaused = onSaveInlineEditPaused
        self.onSaveInlineEditAndResume = onSaveInlineEditAndResume
        self.onCancelInlineEdit = onCancelInlineEdit
        self.onPreviousCard = onPreviousCard
        self.onNextCard = onNextCard
        self.onRewindAction = onRewindAction
        self.onTogglePause = onTogglePause
        self.onToggleCameraPreview = onToggleCameraPreview
        _expansion = State(initialValue: startExpanded ? 1 : 0)
        _contentVisible = State(initialValue: startExpanded)
    }

    private var listeningMode: ListeningMode {
        NotchSettings.shared.listeningMode
    }

    /// Convert fractional word index to char offset using actual word lengths
    private func charOffsetForWordProgress(_ progress: Double) -> Int {
        let wholeWord = Int(progress)
        let frac = progress - Double(wholeWord)
        var offset = 0
        for i in 0..<min(wholeWord, words.count) {
            offset += words[i].count + 1 // +1 for space
        }
        if wholeWord < words.count {
            offset += Int(Double(words[wholeWord].count) * frac)
        }
        return min(offset, totalCharCount)
    }

    /// Convert char offset back to fractional word index (for taps)
    private func wordProgressForCharOffset(_ charOffset: Int) -> Double {
        var offset = 0
        for (i, word) in words.enumerated() {
            let end = offset + word.count
            if charOffset <= end {
                let frac = Double(charOffset - offset) / Double(max(1, word.count))
                return Double(i) + frac
            }
            offset = end + 1
        }
        return Double(words.count)
    }

    private var effectiveCharCount: Int {
        switch listeningMode {
        case .wordTracking:
            return speechRecognizer.recognizedCharCount
        case .classic, .silencePaused:
            return charOffsetForWordProgress(timerWordProgress)
        }
    }

    private var effectivePromptCharOffset: Int {
        if listeningMode == .wordTracking {
            return speechRecognizer.recognizedCharCount
        }
        return PromptInlineEditor.promptOffset(
            fromDisplayOffset: effectiveCharCount,
            inDisplayWords: words,
            prompt: content.promptScript
        )
    }

    var isDone: Bool {
        guard !isTalkingPoints, !content.isInlineEditing else { return false }
        return totalCharCount > 0 && effectiveCharCount >= totalCharCount
    }

    private var hasTerminalSpeechError: Bool {
        guard let err = speechRecognizer.error, !err.isEmpty else { return false }
        return !speechRecognizer.isStarting
    }

    private var effectiveTextAreaHeight: CGFloat {
        let needsDoneFloor = isDone && (listeningMode == .wordTracking || hasNextPage)
        let floorHeight: CGFloat = content.isInlineEditing
            ? 190
            : (hasTerminalSpeechError ? 156 : (needsDoneFloor ? 144 : 0))
        return max(NotchSettings.shared.textAreaHeight, floorHeight)
    }

    private func continueInClassicMode() {
        timerWordProgress = wordProgressForCharOffset(speechRecognizer.recognizedCharCount)
        NotchSettings.shared.listeningMode = .classic
        speechRecognizer.stop()
        speechRecognizer.clearError()
        content.isClassicPaused = false
    }

    // Interpolated values based on expansion
    private var currentTopInset: CGFloat {
        collapsedInset + (topInset - collapsedInset) * expansion
    }

    private var currentBottomRadius: CGFloat {
        8 + (18 - 8) * expansion
    }

    private var classicScrollLoopActive: Bool {
        listeningMode != .wordTracking
            && !isTalkingPoints
            && !takeSession.isAwaitingOBSStart
            && !content.isClassicPaused
            && !content.isPreRollActive
            && !isDone
            && !content.isInlineEditing
    }

    private var notchStageView: some View {
        GeometryReader { geo in
            let targetHeight = menuBarHeight + effectiveTextAreaHeight
            let currentHeight = notchHeight + (targetHeight - notchHeight) * expansion
            let currentWidth = notchWidth + (geo.size.width - notchWidth) * expansion

            ZStack(alignment: .top) {
                notchShellBackground(width: currentWidth, height: currentHeight)

                // Content - appears after container expands
                if contentVisible {
                    VStack(spacing: 0) {
                        notchTopEarBar

                        if let badge = content.hookStageBadge, NotchSettings.shared.notchWidth >= 350 {
                            let isMainBody = badge == "MAIN BODY"
                            HStack {
                                Text(badge)
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .tracking(0.6)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(
                                        isMainBody ? Color.white.opacity(0.16) : palette.accent,
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(Color.white.opacity(0.2), lineWidth: 1)
                                    )
                                    .accessibilityLabel(content.hookStageAccessibilityBadge ?? badge)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.top, 2)
                        }

                        ZStack {
                            if content.showPagePicker {
                                pagePickerView
                            } else if isDone && !content.isHookStageAutoAdvance && (listeningMode == .wordTracking || hasNextPage) {
                                doneView
                            } else {
                                prompterView
                                    .opacity(content.isInlineEditing ? 0 : 1)
                                    .allowsHitTesting(!content.isInlineEditing)
                                    .accessibilityHidden(content.isInlineEditing)
                            }

                            if content.isInlineEditing, let editContext = content.inlineEditContext {
                                StudioInlineEditOverlay(
                                    context: editContext,
                                    errorMessage: content.inlineEditError,
                                    compact: true,
                                    onSavePaused: { onSaveInlineEditPaused?($0) },
                                    onSaveAndResume: { onSaveInlineEditAndResume?($0) },
                                    onCancel: { onCancelInlineEdit?() }
                                )
                            }
                        }
                    }
                    .padding(.horizontal, topInset)
                    .frame(width: currentWidth, height: targetHeight)
                    .clipped()
                    .transition(.opacity)
                }
            }
            .frame(width: currentWidth, height: currentHeight, alignment: .top)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        .onChange(of: effectiveTextAreaHeight, initial: true) { _, newHeight in
            frameTracker.visibleHeight = menuBarHeight + newHeight
        }
        .onChange(of: NotchSettings.shared.notchWidth) { _, newWidth in
            frameTracker.visibleWidth = newWidth
        }
        .onAppear {
            lastHandledInlineEditRevision = content.inlineEditRevision
            lastHandledContentResetRevision = content.contentResetRevision
            content.liveEffectiveCharCount = effectiveCharCount
            content.isEffectivelyListening = isEffectivelyListening
            guard !startExpanded else { return }
            // Phase 1: Expand container with smooth easing
            withAnimation(.easeOut(duration: 0.4)) {
                expansion = 1
            }
            // Phase 2: Show content after container expands
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard !speechRecognizer.shouldDismiss else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    contentVisible = true
                }
            }
        }
        .onChange(of: speechRecognizer.shouldDismiss) { _, shouldDismiss in
            if shouldDismiss {
                cancelAutoDismiss()
                // Reverse: hide content first, then shrink container
                withAnimation(.easeIn(duration: 0.15)) {
                    contentVisible = false
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    withAnimation(.easeIn(duration: 0.3)) {
                        expansion = 0
                    }
                }
            }
        }
        .animation(.easeInOut(duration: 0.5), value: isDone)
        .onChange(of: isDone) { _, done in
            if done {
                // In word tracking mode, stop listening when page is done
                if listeningMode == .wordTracking {
                    speechRecognizer.stop()
                }
                if content.isHookStageAutoAdvance {
                    if !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing {
                        takeSession.recordProgress(
                            characterOffset: content.promptScript.characterCount,
                            at: ProcessInfo.processInfo.systemUptime,
                            isRetake: false,
                            overlayContent: content
                        )
                    }
                    timerWordProgress = 0
                    TextreamService.shared.handleHookStageCompleted()
                    return
                }
                if !hasNextPage {
                    if let result = takeSession.finalizeAndPersist(
                        at: ProcessInfo.processInfo.systemUptime,
                        store: takeHistoryStore,
                        isCompletionFreeze: true,
                        roughCutOptions: NotchSettings.shared.roughCutOptions
                    ) {
                        TextreamService.shared.recordLastTake(result.record)
                    }
                    // Only auto-dismiss in word tracking mode.
                    // In classic/silence-paused modes the speaker may still be
                    // talking after the auto-scroll finishes, so keep the text
                    // visible and let them dismiss manually (X button or Esc).
                    if listeningMode == .wordTracking {
                        scheduleAutoDismiss()
                    }
                } else if NotchSettings.shared.autoNextPage {
                    startCountdown()
                }
            } else {
                cancelCountdown()
                cancelAutoDismiss()
            }
        }
        .onChange(of: content.isInlineEditing) { _, editing in
            if editing {
                cancelCountdown()
                cancelAutoDismiss()
            }
        }
    }

    private var notchPlaybackLifecycleView: some View {
        notchStageView
            // Classic and voice-activated scrolling tick every 50 ms, only while they
            // can move: word tracking, Talking Points, pre-roll, inline edit, and pause do not spin a 20 Hz timer.
            .task(id: classicScrollLoopActive) {
                guard classicScrollLoopActive else { return }
                var last = ContinuousClock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                    let now = ContinuousClock.now
                    let dt = Double((now - last).components.attoseconds) / 1e18 + Double((now - last).components.seconds)
                    last = now
                    guard !isDone, !isUserScrolling, classicScrollLoopActive else { continue }
                    let speed = NotchSettings.shared.scrollSpeed // words per second
                    switch listeningMode {
                    case .classic:
                        timerWordProgress += speed * dt
                    case .silencePaused:
                        if speechRecognizer.isListening && speechRecognizer.isSpeaking {
                            timerWordProgress += speed * dt
                        }
                    case .wordTracking:
                        break
                    }
                }
            }
            .onChange(of: content.contentResetRevision) { _, newRevision in
                lastHandledContentResetRevision = newRevision
                timerWordProgress = 0
                isUserScrolling = false
                cancelCountdown()
                cancelAutoDismiss()
            }
            .onChange(of: content.currentPageIndex) { _, _ in
                timerWordProgress = 0
                isUserScrolling = false
                cancelCountdown()
                cancelAutoDismiss()
            }
            .onChange(of: content.takeRestartRevision) { _, newRevision in
                cancelAutoDismiss()
                cancelCountdown()
                lastHandledRestartRevision = newRevision
                suppressNextZeroOffsetTelemetry = true
                timerWordProgress = 0
                content.isClassicPaused = false
                isUserScrolling = false
                showRetakeBadge = false
                content.livePaceWPM = 0
                content.livePaceDeltaSeconds = 0
                content.liveElapsedSeconds = 0
                content.liveEffectiveCharCount = 0
                content.isEffectivelyListening = isEffectivelyListening
            }
            .onChange(of: isEffectivelyListening) { _, listening in
                content.isEffectivelyListening = listening
            }
    }

    var body: some View {
        notchPlaybackLifecycleView
            // Register inlineEditRevision BEFORE effectiveCharCount so post-edit offset adjustments never log false retakes.
            .onChange(of: content.inlineEditRevision) { _, newRevision in
                lastHandledInlineEditRevision = newRevision
                let targetPromptOffset = content.inlineEditTargetCharOffset
                if listeningMode != .wordTracking {
                    timerWordProgress = PromptInlineEditor.displayWordProgress(
                        forPromptOffset: targetPromptOffset,
                        inDisplayWords: words,
                        prompt: content.promptScript
                    )
                }
                let postEditOffset = effectiveCharCount
                suppressedTelemetryOffset = postEditOffset
                content.liveEffectiveCharCount = postEditOffset
                content.isEffectivelyListening = isEffectivelyListening
            }
            .onChange(of: effectiveCharCount) { _, newOffset in
                content.liveEffectiveCharCount = newOffset
                if content.inlineEditRevision != lastHandledInlineEditRevision
                    || content.contentResetRevision != lastHandledContentResetRevision {
                    return
                }
                if let suppressed = suppressedTelemetryOffset {
                    suppressedTelemetryOffset = nil
                    if newOffset == suppressed { return }
                }
                if newOffset == 0 && (suppressNextZeroOffsetTelemetry || content.takeRestartRevision != lastHandledRestartRevision) {
                    suppressNextZeroOffsetTelemetry = false
                    return
                }
                if newOffset > 0 {
                    suppressNextZeroOffsetTelemetry = false
                }
                guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing else { return }
                takeSession.recordProgress(
                    characterOffset: effectivePromptCharOffset,
                    at: ProcessInfo.processInfo.systemUptime,
                    isRetake: false,
                    overlayContent: content
                )
                if !NotchSettings.shared.hasCompletedFirstSession,
                   StudioOnboardingProgressEvaluator.isMeaningfulPrompterProgress(
                       characterOffset: effectivePromptCharOffset,
                       totalCharacterCount: content.promptScript.characterCount
                   ) {
                    NotchSettings.shared.hasCompletedFirstSession = true
                }
            }
            .onChange(of: content.manualMarkerRevision) { _, _ in
                guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive else { return }
                takeSession.addManualMarker(
                    label: content.lastMarkerLabel,
                    at: ProcessInfo.processInfo.systemUptime
                )
            }
            .onDisappear {
                isMenuTracking = false
                cancelCountdown()
                cancelAutoDismiss()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                isMenuTracking = true
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                isMenuTracking = false
            }
            .onChange(of: speechRecognizer.rewindSentenceRevision) { _, _ in
                performSentenceRewind()
            }
            .onChange(of: speechRecognizer.retakeBannerRevision) { _, revision in
                guard revision > 0 else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    showRetakeBadge = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    if speechRecognizer.retakeBannerRevision == revision {
                        withAnimation(.easeIn(duration: 0.2)) {
                            showRetakeBadge = false
                        }
                    }
                }
            }
    }

    private func requestDismiss() {
        cancelAutoDismiss()
        if let onDismiss {
            onDismiss()
        } else {
            speechRecognizer.forceStop()
            speechRecognizer.shouldDismiss = true
        }
    }

    private func scheduleAutoDismiss() {
        cancelAutoDismiss()
        // Never auto-dismiss while VoiceOver is active so keyboard/screen-reader users can inspect and export.
        guard !NSWorkspace.shared.isVoiceOverEnabled else { return }
        let restartRev = content.takeRestartRevision
        let hasRoughCutActions = takeSession.finalizedSnapshot?.roughCutSummary?.isAvailable == true
        let initialDwellMs = hasRoughCutActions ? 4_500 : 1_500
        autoDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(initialDwellMs))
            while !Task.isCancelled
                    && (isHoveringDoneSummary
                        || isMenuTracking
                        || NSWorkspace.shared.isVoiceOverEnabled
                        || NSApp.windows.contains(where: {
                            $0.isVisible
                                && $0.level.rawValue >= NSWindow.Level.popUpMenu.rawValue
                                && !($0 is PrompterPanel)
                        })) {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled,
                  content.takeRestartRevision == restartRev,
                  !content.isInlineEditing,
                  !isTalkingPoints,
                  isDone,
                  !hasNextPage else { return }
            requestDismiss()
        }
    }

    private func cancelAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
    }

    private func performSentenceRewind() {
        guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing, !isTalkingPoints else { return }
        if listeningMode == .wordTracking {
            speechRecognizer.rewindSentence()
        } else {
            let targetOffset = content.promptScript.previousSentenceStartOffset(before: effectivePromptCharOffset)
            timerWordProgress = PromptInlineEditor.displayWordProgress(
                forPromptOffset: targetOffset,
                inDisplayWords: words,
                prompt: content.promptScript
            )
            speechRecognizer.retakeCount += 1
            speechRecognizer.retakeBannerRevision &+= 1
        }
    }

    @ViewBuilder
    private func notchShellBackground(width: CGFloat, height: CGFloat) -> some View {
        let isTransparent = NotchSettings.shared.overlayTransparency && !reduceTransparency
        let transparencyOpacity = min(
            NotchSettings.maxOverlayTransparencyOpacity,
            NotchSettings.shared.overlayTransparencyOpacity
        )
        let shape = DynamicIslandShape(
            topInset: currentTopInset,
            bottomRadius: currentBottomRadius
        )

        ZStack {
            if isTransparent {
                NotchBlurView()
                    .clipShape(shape)
                shape
                    .fill(palette.sidebarBackground.opacity(1.0 - transparencyOpacity))
            } else {
                shape
                    .fill(palette.sidebarBackground)
            }

            // Crisp 1px studio contour so the docked notch reads cleanly on both Light & Dark desktops.
            shape
                .stroke(Color.white.opacity(0.11), lineWidth: 1)
        }
        .frame(width: width, height: height)
    }

    private var notchLeftEarStatus: (dot: Color, label: String, textColor: Color) {
        let isCompactEar = NotchSettings.shared.notchWidth < 350
        if takeSession.isAwaitingOBSStart {
            return (palette.statusWarning, "OBS", palette.textSecondary)
        }
        if content.isPreRollActive {
            return (palette.accent, "\(content.preRollRemaining)s", palette.textSecondary)
        }
        if takeSession.isOBSAnchored {
            let text = NotchSettings.shared.notchWidth >= 420 ? "OBS REC" : "REC"
            return (palette.statusDanger, text, palette.textSecondary)
        }
        if speechRecognizer.isStarting {
            return (palette.accent.opacity(0.75), "START", palette.textTertiary)
        }
        return (
            isEffectivelyListening ? palette.accent : palette.textTertiary,
            isEffectivelyListening ? "LIVE" : (isCompactEar ? "HOLD" : "PAUSED"),
            isEffectivelyListening ? palette.textSecondary : palette.textTertiary
        )
    }

    private var notchTopEarBar: some View {
        let status = notchLeftEarStatus
        let isCompactEar = NotchSettings.shared.notchWidth < 350
        let outerPadding: CGFloat = isCompactEar ? 4 : 10
        return HStack(spacing: isCompactEar ? 4 : 6) {
            HStack(spacing: isCompactEar ? 3.5 : 5) {
                Circle()
                    .fill(status.dot)
                    .frame(width: isCompactEar ? 5 : 6, height: isCompactEar ? 5 : 6)
                Text(status.label)
                    .font(.system(size: isCompactEar ? 8.5 : 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(status.textColor)
                    .tracking(isCompactEar ? 0 : 0.6)
                    .monospacedDigit()
                    .lineLimit(1)
                if let compactBadge = content.hookStageCompactBadge, isCompactEar {
                    Text(compactBadge)
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            compactBadge == "BODY" ? Color.white.opacity(0.18) : palette.accent,
                            in: Capsule()
                        )
                        .accessibilityLabel(content.hookStageAccessibilityBadge ?? compactBadge)
                }
            }
            .padding(.leading, outerPadding)

            Spacer()

            if NotchSettings.shared.showElapsedTime {
                ElapsedTimeView(
                    fontSize: isCompactEar ? 9.5 : 11,
                    color: palette.textSecondary,
                    anchorDate: takeSession.timerAnchorDate,
                    isHolding: takeSession.isAwaitingOBSStart,
                    isRunning: !content.isPreRollActive && !content.isInlineEditing
                )
                .id(content.takeRestartRevision)
                .padding(.trailing, outerPadding)
            }
        }
        .frame(height: menuBarHeight)
    }

    private var isEffectivelyListening: Bool {
        guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing else { return false }
        switch listeningMode {
        case .wordTracking, .silencePaused:
            return speechRecognizer.isListening
        case .classic:
            return !content.isClassicPaused
        }
    }

    private var showsAccessibilityBanner: Bool {
        !takeSession.isAwaitingOBSStart
            && !content.isPreRollActive
            && !content.isInlineEditing
            && content.hotkeyMonitorStatus.needsUserAction
            && !content.isAccessibilityBannerDismissed
    }

    private var canShowPausedEditButton: Bool {
        onRequestInlineEdit != nil
            && !takeSession.isAwaitingOBSStart
            && !content.isPreRollActive
            && !content.isInlineEditing
            && !isEffectivelyListening
    }

    private var prompterView: some View {
        let settings = NotchSettings.shared
        return VStack(spacing: 0) {
            GeometryReader { geo in
                let textHeight = geo.size.height
                let fitResult: SmartTextFitResult? = (!isTalkingPoints && settings.smartTextFitEnabled)
                    ? SmartTextFitCache.resolve(
                        words: words,
                        paragraphBreakIndices: content.paragraphBreakBeforeWordIndices,
                        baseFontSize: settings.teleprompterFontSize,
                        viewport: geo.size,
                        configuration: settings.smartTextFitConfig,
                        bounds: .macOverlay
                    )
                    : nil
                let resolvedFont = fitResult.map {
                    settings.fontFamilyPreset.font(size: $0.fontSize)
                } ?? settings.font

                ZStack(alignment: textHeight < 56 ? .bottomTrailing : .bottom) {
                    if isTalkingPoints, let deck = content.talkingPointsDeck {
                        TalkingPointsCardView(
                            deck: deck,
                            activeCardIndex: content.activeCardIndex,
                            cardElapsedSeconds: content.cardElapsedSeconds,
                            fontSize: settings.teleprompterFontSize,
                            fontFamilyPreset: settings.fontFamilyPreset,
                            textColor: settings.fontColorPreset.color,
                            cueColor: settings.cueColorPreset.color,
                            showNextPreview: settings.talkingPointsShowNextPreview,
                            isInteractive: !takeSession.isAwaitingOBSStart && !content.isPreRollActive,
                            onPreviousCard: onPreviousCard,
                            onNextCard: onNextCard
                        )
                        .opacity(content.isPreRollActive ? 0.28 : 1.0)
                        .allowsHitTesting(!content.isPreRollActive)
                    } else {
                        ZStack(alignment: .topLeading) {
                            let scrollView = SpeechScrollView(
                                words: words,
                                highlightedCharCount: effectiveCharCount,
                                font: resolvedFont,
                                highlightColor: settings.fontColorPreset.color,
                                cueColor: settings.cueColorPreset.color,
                                cueUnreadOpacity: settings.cueBrightness.unreadOpacity,
                                cueReadOpacity: settings.cueBrightness.readOpacity,
                                onWordTap: { charOffset in
                                    guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing else { return }
                                    if listeningMode == .wordTracking {
                                        speechRecognizer.jumpTo(charOffset: charOffset)
                                    } else {
                                        timerWordProgress = wordProgressForCharOffset(charOffset)
                                    }
                                },
                                onManualScroll: { scrolling, newProgress in
                                    guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing else { return }
                                    isUserScrolling = scrolling
                                    if !scrolling {
                                        timerWordProgress = max(0, min(Double(words.count), newProgress))
                                    }
                                },
                                smoothScroll: listeningMode != .wordTracking,
                                smoothWordProgress: timerWordProgress,
                                isListening: isEffectivelyListening,
                                readingPosition: settings.readingPosition,
                                paragraphBreakBeforeWordIndices: (settings.showParagraphDividers || fitResult != nil)
                                    ? content.paragraphBreakBeforeWordIndices
                                    : [],
                                scrollPreservationRevision: content.inlineEditRevision,
                                isScrollWheelEnabled: !content.isInlineEditing,
                                promptScript: content.promptScript,
                                contentRevision: content.contentRevision,
                                lineSpacingMultiplier: settings.lineSpacingMultiplier,
                                horizontalMarginPercent: fitResult != nil ? 0 : settings.readingMarginPercent,
                                baseHorizontalInset: fitResult.map { max(6, $0.innerMargin) } ?? 12,
                                minTextColumnWidth: fitResult != nil ? 120 : 180,
                                eyeLineIndicatorStyle: settings.eyeLineIndicatorStyle,
                                emphasizedFont: settings.emphasizedFont(for: resolvedFont),
                                emphasisColor: settings.resolvedEmphasisColor(isDarkSurface: true),
                                isDarkSurface: true,
                                showParagraphDividerDots: settings.showParagraphDividers,
                                lineSpacingOverride: fitResult?.extraLineSpacing,
                                paragraphSpacingOverride: fitResult?.paragraphSpacing,
                                centeredLines: fitResult != nil && settings.smartTextFitCenterText,
                                phoneticHints: settings.showPhoneticHints ? content.phoneticHints : [:],
                                phoneticHintsRevision: settings.showPhoneticHints ? content.phoneticHintsRevision : 0,
                                isTranslucentSurface: settings.overlayTransparency
                            )
                            .id("\(content.currentPageIndex)-\(content.takeRestartRevision)")
                            .opacity(content.isPreRollActive ? 0.28 : 1.0)
                            .allowsHitTesting(!content.isPreRollActive && !content.isInlineEditing)

                            if let fitResult {
                                scrollView
                                    .frame(
                                        width: fitResult.safeZoneRect.width,
                                        height: fitResult.safeZoneRect.height
                                    )
                                    .clipped()
                                    .offset(x: fitResult.safeZoneRect.minX, y: fitResult.safeZoneRect.minY)
                                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: fitResult)
                            } else {
                                scrollView
                                    .padding(.top, 6)
                            }

                            if let fitResult, settings.smartTextFitShowGuide, !content.isPreRollActive {
                                CameraSafeZoneGuideOverlay(
                                    result: fitResult,
                                    preset: settings.smartTextFitLensPreset,
                                    accentColor: palette.accent,
                                    compact: true
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .mask {
                            VStack(spacing: 0) {
                                Color.white
                                if settings.eyeLineIndicatorStyle == .off {
                                    LinearGradient(
                                        colors: [.white, .clear],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                    .frame(height: compactControlFadeHeight)
                                }
                            }
                        }
                    }

                    if content.isPreRollActive {
                        StudioPreRollOverlayView(
                            remaining: content.preRollRemaining,
                            total: content.preRollTotal,
                            palette: palette,
                            showsControls: true,
                            announcesBeats: !content.isHookResetCueActive,
                            headlineOverride: content.preRollHeadlineOverride,
                            skipTitleOverride: content.preRollSkipTitleOverride,
                            onSkip: onSkipPreRoll,
                            onCancel: onDismiss
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if hasTerminalSpeechError, let error = speechRecognizer.error {
                        PrompterErrorBannerView(
                            headline: "Voice follow unavailable",
                            message: error,
                            showOpenSettings: speechRecognizer.permissionSettingsURL != nil,
                            availableWidth: geo.size.width,
                            palette: palette,
                            onOpenSettings: { speechRecognizer.openPermissionSettings() },
                            onContinueInClassic: { continueInClassicMode() }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    } else if showsAccessibilityBanner {
                        StudioAccessibilityFallbackBanner(
                            status: content.hotkeyMonitorStatus,
                            availableHeight: textHeight,
                            palette: palette,
                            onGrantAccess: { onRequestAccessibilityAccess?() },
                            onDismiss: { onDismissAccessibilityBanner?() }
                        )
                    }
                }
                .onAppear {
                    if geo.size.width > 1 && geo.size.height > 1 {
                        prompterViewportSize = geo.size
                    }
                }
                .onChange(of: geo.size) { _, newSize in
                    if newSize.width > 1 && newSize.height > 1 {
                        prompterViewportSize = newSize
                    }
                }
            }
            .transition(.move(edge: .top).combined(with: .opacity))

            notchBottomControlDock
                .transition(.opacity)
        }
    }

    private var notchBottomControlDock: some View {
        let notchWidth = NotchSettings.shared.notchWidth
        let isNarrow = notchWidth < 360
        let isMedium = notchWidth < 420
        let showingEdit = canShowPausedEditButton
        let hasPriorityStatus = hasTerminalSpeechError
            || !NotchSettings.shared.hideFromScreenShare
            || content.allowScreenShareForThisTake
        let showWaveform = !takeSession.isAwaitingOBSStart
            && !(isNarrow && (showingEdit || hasPriorityStatus))
        let waveformWidth: CGFloat = isNarrow
            ? 34
            : (isMedium ? ((showingEdit || hasPriorityStatus) ? 36 : 52) : (showingEdit ? 40 : 72))
        let waveformBars: Int = isNarrow
            ? 8
            : (isMedium ? ((showingEdit || hasPriorityStatus) ? 8 : 12) : (showingEdit ? 9 : 16))
        let buttonSpacing: CGFloat = isNarrow ? 3 : (isMedium ? 4 : 5)
        let dockProgress: Double = isTalkingPoints
            ? Double(content.activeCardIndex + 1) / Double(max(1, content.talkingPointsDeck?.cards.count ?? 1))
            : (totalCharCount > 0 ? Double(effectiveCharCount) / Double(totalCharCount) : 0)

        return VStack(spacing: 0) {
            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)
                .padding(.horizontal, 12)

            HStack(alignment: .center, spacing: isNarrow ? 4 : (isMedium ? 6 : 8)) {
                if showWaveform {
                    OverlayWaveformLeaf(
                        speechRecognizer: speechRecognizer,
                        progress: dockProgress,
                        activeColor: palette.accent,
                        inactiveColor: Color.white.opacity(0.16),
                        maxBars: waveformBars
                    )
                    .frame(width: waveformWidth, height: 24, alignment: .leading)
                }

                if NotchSettings.shared.showPacingCoach,
                   notchWidth >= 420,
                   !showingEdit,
                   !hasPriorityStatus,
                   !takeSession.isAwaitingOBSStart,
                   let snapshot = takeSession.paceSnapshot,
                   snapshot.rollingWPM > 0 {
                    StudioPaceBadge(snapshot: snapshot, compact: true, palette: palette)
                }

                notchStatusReadout

                HStack(spacing: buttonSpacing) {
                    notchControlButtons
                }
            }
            .frame(height: 24)
            .padding(.horizontal, 12)
            .padding(.top, compactControlTopSpacing - 1)
            .padding(.bottom, 2)

            // Keep the resize handle in the layout at all times to avoid hover-driven shifts.
            VStack(spacing: 0) {
                Spacer().frame(height: 2)
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(width: 32, height: 3)
                Spacer().frame(height: 5)
            }
            .frame(height: 10)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartHeight < 0 {
                            dragStartHeight = NotchSettings.shared.textAreaHeight
                        }
                        let newHeight = dragStartHeight + value.translation.height
                        NotchSettings.shared.textAreaHeight = max(
                            NotchSettings.minHeight,
                            min(NotchSettings.maxHeight, newHeight)
                        )
                    }
                    .onEnded { _ in
                        dragStartHeight = -1
                    }
            )
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeUpDown.push()
                } else {
                    NSCursor.pop()
                }
            }
        }
    }

    @ViewBuilder
    private var notchStatusReadout: some View {
        if hasTerminalSpeechError {
            Label("Voice follow paused", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.statusDanger)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if !NotchSettings.shared.hideFromScreenShare || content.allowScreenShareForThisTake {
            Label("Visible in screen share", systemImage: "eye.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.statusWarningText)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if takeSession.isAwaitingOBSStart {
            HStack(spacing: 5) {
                Circle()
                    .fill(palette.statusWarning)
                    .frame(width: 5, height: 5)
                Text("Starting OBS…")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let obsWarning = takeSession.obsSyncStatusMessage, !obsWarning.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.statusWarning)
                Text(obsWarning)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .help(obsWarning)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if showRetakeBadge {
            HStack(spacing: 5) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 9, weight: .semibold))
                Text("Retake · rewound")
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(palette.accent)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(palette.accentSubtle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(palette.accent.opacity(0.35), lineWidth: 1)
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.opacity)
        } else if listeningMode == .wordTracking,
                  NotchSettings.shared.showLastSpokenWords {
            Text(speechRecognizer.lastSpokenText.split(separator: " ").suffix(3).joined(separator: " "))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var notchControlButtons: some View {
        let armingLocked = takeSession.isAwaitingOBSStart
        let controlsLocked = armingLocked || content.isPreRollActive

        if !isTalkingPoints {
            Button {
                content.showSmartFitPopover.toggle()
            } label: {
                StudioOverlayIconButton(
                    systemImage: "viewfinder",
                    isActive: NotchSettings.shared.smartTextFitEnabled || content.showSmartFitPopover,
                    palette: palette
                )
            }
            .buttonStyle(.plain)
            .help("Smart Text Fit")
            .accessibilityLabel("Smart Text Fit")
            .popover(isPresented: $content.showSmartFitPopover, arrowEdge: .bottom) {
                SmartTextFitPopoverView(
                    settings: NotchSettings.shared,
                    words: words,
                    paragraphBreakIndices: content.paragraphBreakBeforeWordIndices,
                    baseFontSize: NotchSettings.shared.teleprompterFontSize,
                    viewportSize: prompterViewportSize,
                    bounds: .macOverlay,
                    palette: palette
                )
            }
        }

        Button {
            if let onRewindAction {
                onRewindAction()
            } else {
                performSentenceRewind()
            }
        } label: {
            StudioOverlayIconButton(
                systemImage: "arrow.counterclockwise",
                isActive: false,
                palette: palette
            )
        }
        .buttonStyle(.plain)
        .disabled(controlsLocked)
        .opacity(controlsLocked ? 0.35 : 1)
        .accessibilityLabel(isTalkingPoints ? "Restart card or go back" : "Rewind sentence")
        .help(isTalkingPoints ? "Restart card / Previous card (←)" : "Rewind sentence (←)")

        if isTalkingPoints, (content.talkingPointsDeck?.cards.count ?? 0) > 1 || content.pageCount > 1 {
            Button {
                onNextCard?()
            } label: {
                StudioOverlayIconButton(
                    systemImage: "forward.fill",
                    isActive: false,
                    palette: palette
                )
            }
            .buttonStyle(.plain)
            .disabled(controlsLocked)
            .opacity(controlsLocked ? 0.35 : 1)
            .accessibilityLabel("Next card")
            .help("Next card (→)")
        } else if content.pageCount > 1 {
            if hasNextPage {
                Button {
                    speechRecognizer.shouldAdvancePage = true
                } label: {
                    StudioOverlayIconButton(
                        systemImage: "forward.fill",
                        isActive: false,
                        palette: palette
                    )
                }
                .buttonStyle(.plain)
                .disabled(controlsLocked)
                .opacity(controlsLocked ? 0.35 : 1)
                .accessibilityLabel("Next page")
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.5)
                        .onEnded { _ in
                            guard !controlsLocked else { return }
                            content.showPagePicker = true
                        }
                )
            } else {
                Button {
                    content.jumpToPageIndex = 0
                } label: {
                    StudioOverlayIconButton(
                        systemImage: "backward.end.fill",
                        isActive: false,
                        palette: palette
                    )
                }
                .buttonStyle(.plain)
                .disabled(controlsLocked)
                .opacity(controlsLocked ? 0.35 : 1)
                .accessibilityLabel("Return to first page")
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.5)
                        .onEnded { _ in
                            guard !controlsLocked else { return }
                            content.showPagePicker = true
                        }
                )
            }
        }

        if canShowPausedEditButton {
            Button {
                onRequestInlineEdit?()
            } label: {
                StudioOverlayIconButton(
                    systemImage: "pencil.line",
                    isActive: false,
                    palette: palette
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isTalkingPoints ? "Edit current card" : "Edit current line")
            .help(isTalkingPoints ? "Edit current card (E / ⌘E)" : "Edit current line (E / ⌘E)")
        }

        if let onToggleCameraPreview {
            let cameraLocked = armingLocked || content.isInlineEditing
            Button {
                onToggleCameraPreview()
            } label: {
                StudioOverlayIconButton(
                    systemImage: content.isCameraPreviewVisible ? "video.fill" : "video",
                    isActive: content.isCameraPreviewVisible,
                    palette: palette
                )
            }
            .buttonStyle(.plain)
            .disabled(cameraLocked)
            .opacity(cameraLocked ? 0.35 : 1)
            .accessibilityLabel(content.isCameraPreviewVisible ? "Hide framing preview" : "Show framing preview")
            .help("Toggle framing preview (⌥⌘K)")
        }

        if content.isPreRollActive {
            Button {
                onSkipPreRoll?()
            } label: {
                StudioOverlayIconButton(
                    systemImage: "play.fill",
                    isActive: true,
                    palette: palette
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Start now")
            .help("Start now (Space)")
        } else if listeningMode == .classic {
            Button {
                if let onTogglePause {
                    onTogglePause()
                } else {
                    content.isClassicPaused.toggle()
                }
            } label: {
                StudioOverlayIconButton(
                    systemImage: content.isClassicPaused ? "play.fill" : "pause.fill",
                    isActive: !content.isClassicPaused && !armingLocked,
                    palette: palette
                )
            }
            .buttonStyle(.plain)
            .disabled(armingLocked)
            .opacity(armingLocked ? 0.35 : 1)
            .accessibilityLabel(content.isClassicPaused ? "Resume scrolling" : "Pause scrolling")
        } else {
            Button {
                if let onTogglePause {
                    onTogglePause()
                } else if speechRecognizer.isListening || speechRecognizer.isStarting {
                    speechRecognizer.stop()
                } else {
                    speechRecognizer.resume()
                }
            } label: {
                StudioOverlayIconButton(
                    systemImage: speechRecognizer.isListening ? "mic.fill" : "mic.slash.fill",
                    isActive: speechRecognizer.isListening,
                    isLoading: speechRecognizer.isStarting,
                    palette: palette
                )
            }
            .buttonStyle(.plain)
            .disabled(armingLocked)
            .opacity(armingLocked ? 0.35 : 1)
            .accessibilityLabel((speechRecognizer.isListening || speechRecognizer.isStarting) ? "Mute microphone" : "Unmute microphone")
        }

        Button {
            requestDismiss()
        } label: {
            StudioOverlayIconButton(
                systemImage: "xmark",
                isActive: false,
                palette: palette
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop prompter")
        .help("Stop prompter (Esc)")
    }

    private var pagePickerView: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 6) {
                Text("JUMP TO PAGE")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.textTertiary)
                    .tracking(0.6)
                    .padding(.bottom, 2)

                ForEach(0..<content.pageCount, id: \.self) { i in
                    let preview = i < content.pagePreviews.count ? content.pagePreviews[i] : ""
                    let chapterTitle = (i < content.pageTitles.count && !content.pageTitles[i].isEmpty)
                        ? content.pageTitles[i] : preview
                    let isCurrent = i == content.currentPageIndex
                    if !chapterTitle.isEmpty {
                        Button {
                            content.jumpToPageIndex = i
                            content.showPagePicker = false
                        } label: {
                            HStack(spacing: 8) {
                                Text("\(i + 1)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(isCurrent ? palette.accent : palette.textPrimary)
                                    .frame(width: 20)
                                Text(chapterTitle)
                                    .font(.system(size: 12, weight: isCurrent ? .medium : .regular))
                                    .foregroundStyle(isCurrent ? palette.textPrimary : palette.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer()
                            }
                            .padding(.vertical, 5)
                            .padding(.horizontal, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isCurrent ? palette.accentSubtle : palette.surface)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(
                                        isCurrent ? palette.accent.opacity(0.4) : palette.borderSubtle,
                                        lineWidth: 1
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Text("Tap a page to jump")
                    .font(.system(size: 10))
                    .foregroundStyle(palette.textTertiary)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .transition(.opacity)
    }

    private func startCountdown() {
        countdownTimer?.invalidate()
        countdownRemaining = NotchSettings.shared.autoNextPageDelay
        guard countdownRemaining > 0 else {
            countdownTimer = nil
            DispatchQueue.main.async {
                speechRecognizer.shouldAdvancePage = true
            }
            return
        }
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { timer in
            DispatchQueue.main.async {
                countdownRemaining -= 1
                if countdownRemaining <= 0 {
                    timer.invalidate()
                    countdownTimer = nil
                    speechRecognizer.shouldAdvancePage = true
                }
            }
        }
    }

    private func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownRemaining = 0
    }

    private var doneView: some View {
        VStack {
            Spacer()
            if hasNextPage {
                VStack(spacing: 8) {
                    if countdownRemaining > 0 {
                        Text("\(countdownRemaining)")
                            .font(.system(size: 22, weight: .bold, design: .monospaced))
                            .foregroundStyle(palette.textPrimary)
                            .contentTransition(.numericText())
                            .animation(.easeInOut(duration: 0.3), value: countdownRemaining)
                    }
                    Button {
                        cancelCountdown()
                        speechRecognizer.shouldAdvancePage = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Next Page")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(palette.accent)
                        )
                    }
                    .buttonStyle(.plain)
                }
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(palette.statusSuccess)
                        Text("Done")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Button {
                            requestDismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(palette.textTertiary)
                                .frame(width: 18, height: 18)
                                .background(palette.elevatedSurface, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close take summary")
                        .help("Close (Esc)")
                    }
                    if let snapshot = takeSession.finalizedSnapshot,
                       snapshot.summary.spokenWordsCompleted > 0 || !snapshot.record.markers.isEmpty {
                        StudioTakeSummaryView(
                            summary: snapshot.summary,
                            takeRecord: snapshot.record,
                            palette: palette,
                            isSavedToHistory: takeSession.didPersistLastTake,
                            onRequestExport: { format, record in
                                requestDismiss()
                                TextreamService.shared.exportLastTake(format: format, record: record)
                            },
                            roughCutSummary: snapshot.roughCutSummary,
                            compact: true
                        )
                    }
                }
                .onHover { hovering in
                    isHoveringDoneSummary = hovering
                }
            }
            Spacer()
        }
        .transition(.scale.combined(with: .opacity))
    }
}

// MARK: - Glass Effect View

struct GlassEffectView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.appearance = NSAppearance(named: .darkAqua)
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.appearance = NSAppearance(named: .darkAqua)
        nsView.material = .hudWindow
        nsView.blendingMode = .behindWindow
        nsView.state = .active
    }
}

// MARK: - Floating Overlay View

struct FloatingOverlayView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Bindable var content: OverlayContent
    @Bindable var speechRecognizer: SpeechRecognizer
    let baseHeight: CGFloat
    var followingCursor: Bool = false
    let startExpanded: Bool
    let takeSession: TakeSessionController
    let takeHistoryStore: TakeHistoryStore
    var onSkipPreRoll: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    var onRequestAccessibilityAccess: (() -> Void)? = nil
    var onDismissAccessibilityBanner: (() -> Void)? = nil
    var onRequestInlineEdit: (() -> Void)? = nil
    var onSaveInlineEditPaused: ((String) -> Void)? = nil
    var onSaveInlineEditAndResume: ((String) -> Void)? = nil
    var onCancelInlineEdit: (() -> Void)? = nil
    var onPreviousCard: (() -> Void)? = nil
    var onNextCard: (() -> Void)? = nil
    var onRewindAction: (() -> Void)? = nil
    var onTogglePause: (() -> Void)? = nil
    var onEnsureMinimumDoneHeight: ((CGFloat) -> Void)? = nil
    var onToggleCameraPreview: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var usesDarkGlassSurface: Bool {
        NotchSettings.shared.floatingGlassEffect && !reduceTransparency
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: usesDarkGlassSurface ? .dark : colorScheme)
    }

    private var words: [String] { content.words }
    private var totalCharCount: Int { content.totalCharCount }
    private var hasNextPage: Bool { content.hasNextPage }
    private var isTalkingPoints: Bool { NotchSettings.shared.displayMode == .talkingPoints }

    @State private var appeared: Bool

    // Auto-advance countdown for follow-cursor mode (where buttons can't be clicked)
    @State private var countdownRemaining: Int = 0
    @State private var countdownTimer: Timer? = nil
    @State private var autoDismissTask: Task<Void, Never>? = nil
    @State private var isHoveringDoneSummary: Bool = false
    @State private var isMenuTracking: Bool = false
    @State private var lastHandledRestartRevision: Int = 0
    @State private var lastHandledInlineEditRevision: Int = 0
    @State private var lastHandledContentResetRevision: Int = 0
    @State private var suppressNextZeroOffsetTelemetry: Bool = false
    @State private var suppressedTelemetryOffset: Int? = nil

    // Timer-based scroll for classic & silence-paused modes
    @State private var timerWordProgress: Double = 0
    @State private var isUserScrolling: Bool = false
    @State private var showRetakeBadge: Bool = false
    @State private var prompterViewportSize: CGSize = CGSize(width: 340, height: 140)

    init(
        content: OverlayContent,
        speechRecognizer: SpeechRecognizer,
        baseHeight: CGFloat,
        followingCursor: Bool = false,
        startExpanded: Bool = false,
        takeSession: TakeSessionController? = nil,
        takeHistoryStore: TakeHistoryStore? = nil,
        onSkipPreRoll: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil,
        onRequestAccessibilityAccess: (() -> Void)? = nil,
        onDismissAccessibilityBanner: (() -> Void)? = nil,
        onRequestInlineEdit: (() -> Void)? = nil,
        onSaveInlineEditPaused: ((String) -> Void)? = nil,
        onSaveInlineEditAndResume: ((String) -> Void)? = nil,
        onCancelInlineEdit: (() -> Void)? = nil,
        onPreviousCard: (() -> Void)? = nil,
        onNextCard: (() -> Void)? = nil,
        onRewindAction: (() -> Void)? = nil,
        onTogglePause: (() -> Void)? = nil,
        onEnsureMinimumDoneHeight: ((CGFloat) -> Void)? = nil,
        onToggleCameraPreview: (() -> Void)? = nil
    ) {
        self.content = content
        self.speechRecognizer = speechRecognizer
        self.baseHeight = baseHeight
        self.followingCursor = followingCursor
        self.startExpanded = startExpanded
        self.takeSession = takeSession ?? TakeSessionController()
        self.takeHistoryStore = takeHistoryStore ?? .shared
        self.onSkipPreRoll = onSkipPreRoll
        self.onDismiss = onDismiss
        self.onRequestAccessibilityAccess = onRequestAccessibilityAccess
        self.onDismissAccessibilityBanner = onDismissAccessibilityBanner
        self.onRequestInlineEdit = onRequestInlineEdit
        self.onSaveInlineEditPaused = onSaveInlineEditPaused
        self.onSaveInlineEditAndResume = onSaveInlineEditAndResume
        self.onCancelInlineEdit = onCancelInlineEdit
        self.onPreviousCard = onPreviousCard
        self.onNextCard = onNextCard
        self.onRewindAction = onRewindAction
        self.onTogglePause = onTogglePause
        self.onEnsureMinimumDoneHeight = onEnsureMinimumDoneHeight
        self.onToggleCameraPreview = onToggleCameraPreview
        _appeared = State(initialValue: startExpanded)
    }

    private var listeningMode: ListeningMode {
        NotchSettings.shared.listeningMode
    }

    private var adaptiveHighlightColor: Color {
        let preset = NotchSettings.shared.fontColorPreset
        if !usesDarkGlassSurface && colorScheme == .light && preset == .white {
            return palette.textPrimary
        }
        return preset.color
    }

    private var adaptiveCueColor: Color {
        let preset = NotchSettings.shared.cueColorPreset
        if !usesDarkGlassSurface && colorScheme == .light && preset == .white {
            return palette.accentText
        }
        return preset.color
    }

    /// Convert fractional word index to char offset using actual word lengths
    private func charOffsetForWordProgress(_ progress: Double) -> Int {
        let wholeWord = Int(progress)
        let frac = progress - Double(wholeWord)
        var offset = 0
        for i in 0..<min(wholeWord, words.count) {
            offset += words[i].count + 1
        }
        if wholeWord < words.count {
            offset += Int(Double(words[wholeWord].count) * frac)
        }
        return min(offset, totalCharCount)
    }

    /// Convert char offset back to fractional word index (for taps)
    private func wordProgressForCharOffset(_ charOffset: Int) -> Double {
        var offset = 0
        for (i, word) in words.enumerated() {
            let end = offset + word.count
            if charOffset <= end {
                let frac = Double(charOffset - offset) / Double(max(1, word.count))
                return Double(i) + frac
            }
            offset = end + 1
        }
        return Double(words.count)
    }

    private var effectiveCharCount: Int {
        switch listeningMode {
        case .wordTracking:
            return speechRecognizer.recognizedCharCount
        case .classic, .silencePaused:
            return charOffsetForWordProgress(timerWordProgress)
        }
    }

    private var effectivePromptCharOffset: Int {
        if listeningMode == .wordTracking {
            return speechRecognizer.recognizedCharCount
        }
        return PromptInlineEditor.promptOffset(
            fromDisplayOffset: effectiveCharCount,
            inDisplayWords: words,
            prompt: content.promptScript
        )
    }

    var isDone: Bool {
        guard !isTalkingPoints, !content.isInlineEditing else { return false }
        return totalCharCount > 0 && effectiveCharCount >= totalCharCount
    }

    private var isEffectivelyListening: Bool {
        guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing else { return false }
        switch listeningMode {
        case .wordTracking, .silencePaused:
            return speechRecognizer.isListening
        case .classic:
            return !content.isClassicPaused
        }
    }

    private var showsAccessibilityBanner: Bool {
        !followingCursor
            && !takeSession.isAwaitingOBSStart
            && !content.isPreRollActive
            && !content.isInlineEditing
            && content.hotkeyMonitorStatus.needsUserAction
            && !content.isAccessibilityBannerDismissed
    }

    private var canShowPausedEditButton: Bool {
        !followingCursor
            && onRequestInlineEdit != nil
            && !takeSession.isAwaitingOBSStart
            && !content.isPreRollActive
            && !content.isInlineEditing
            && !isEffectivelyListening
    }

    private var classicScrollLoopActive: Bool {
        listeningMode != .wordTracking
            && !isTalkingPoints
            && !takeSession.isAwaitingOBSStart
            && !content.isClassicPaused
            && !content.isPreRollActive
            && !isDone
            && !content.isInlineEditing
    }

    private var floatingStageView: some View {
        VStack(spacing: 0) {
            floatingHeaderBar

            ZStack {
                if content.showPagePicker {
                    floatingPagePickerView
                } else if isDone && !content.isHookStageAutoAdvance && (listeningMode == .wordTracking || hasNextPage) {
                    floatingDoneView
                } else {
                    floatingPrompterView
                        .opacity(content.isInlineEditing ? 0 : 1)
                        .allowsHitTesting(!content.isInlineEditing)
                        .accessibilityHidden(content.isInlineEditing)
                }

                if content.isInlineEditing, let editContext = content.inlineEditContext {
                    StudioInlineEditOverlay(
                        context: editContext,
                        errorMessage: content.inlineEditError,
                        compact: true,
                        onSavePaused: { onSaveInlineEditPaused?($0) },
                        onSaveAndResume: { onSaveInlineEditAndResume?($0) },
                        onCancel: { onCancelInlineEdit?() }
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(floatingShellBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .opacity(appeared ? 1 : 0)
        .scaleEffect(appeared ? 1 : 0.94)
        .onAppear {
            lastHandledInlineEditRevision = content.inlineEditRevision
            lastHandledContentResetRevision = content.contentResetRevision
            content.liveEffectiveCharCount = effectiveCharCount
            content.isEffectivelyListening = isEffectivelyListening
            guard !startExpanded else { return }
            withAnimation(.easeOut(duration: 0.3)) {
                appeared = true
            }
        }
        .onChange(of: speechRecognizer.shouldDismiss) { _, shouldDismiss in
            if shouldDismiss {
                cancelAutoDismiss()
                withAnimation(.easeIn(duration: 0.25)) {
                    appeared = false
                }
            }
        }
        .onChange(of: hasTerminalSpeechError, initial: true) { _, hasError in
            if hasError {
                onEnsureMinimumDoneHeight?(184)
            }
        }
        .animation(.easeInOut(duration: 0.5), value: isDone)
        .onChange(of: isDone) { _, done in
            if done {
                if listeningMode == .wordTracking {
                    speechRecognizer.stop()
                }
                if content.isHookStageAutoAdvance {
                    if !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing {
                        takeSession.recordProgress(
                            characterOffset: content.promptScript.characterCount,
                            at: ProcessInfo.processInfo.systemUptime,
                            isRetake: false,
                            overlayContent: content
                        )
                    }
                    timerWordProgress = 0
                    TextreamService.shared.handleHookStageCompleted()
                    return
                }
                if !hasNextPage {
                    if let result = takeSession.finalizeAndPersist(
                        at: ProcessInfo.processInfo.systemUptime,
                        store: takeHistoryStore,
                        isCompletionFreeze: true,
                        roughCutOptions: NotchSettings.shared.roughCutOptions
                    ) {
                        TextreamService.shared.recordLastTake(result.record)
                    }
                    if listeningMode == .wordTracking {
                        onEnsureMinimumDoneHeight?(176)
                        scheduleAutoDismiss()
                    }
                } else if followingCursor || NotchSettings.shared.autoNextPage {
                    startCountdown()
                }
            } else {
                cancelCountdown()
                cancelAutoDismiss()
            }
        }
        .onChange(of: content.isInlineEditing) { _, editing in
            if editing {
                cancelCountdown()
                cancelAutoDismiss()
            }
        }
    }

    private var floatingPlaybackLifecycleView: some View {
        floatingStageView
            // Classic and voice-activated scrolling tick every 50 ms, only while they
            // can move: word tracking, Talking Points, pre-roll, inline edit, and pause do not spin a 20 Hz timer.
            .task(id: classicScrollLoopActive) {
                guard classicScrollLoopActive else { return }
                var last = ContinuousClock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                    let now = ContinuousClock.now
                    let dt = Double((now - last).components.attoseconds) / 1e18 + Double((now - last).components.seconds)
                    last = now
                    guard !isDone, !isUserScrolling, classicScrollLoopActive else { continue }
                    let speed = NotchSettings.shared.scrollSpeed // words per second
                    switch listeningMode {
                    case .classic:
                        timerWordProgress += speed * dt
                    case .silencePaused:
                        if speechRecognizer.isListening && speechRecognizer.isSpeaking {
                            timerWordProgress += speed * dt
                        }
                    case .wordTracking:
                        break
                    }
                }
            }
            .onChange(of: content.contentResetRevision) { _, newRevision in
                lastHandledContentResetRevision = newRevision
                timerWordProgress = 0
                isUserScrolling = false
                cancelCountdown()
                cancelAutoDismiss()
            }
            .onChange(of: content.currentPageIndex) { _, _ in
                timerWordProgress = 0
                isUserScrolling = false
                cancelCountdown()
                cancelAutoDismiss()
            }
            .onChange(of: content.takeRestartRevision) { _, newRevision in
                cancelAutoDismiss()
                cancelCountdown()
                lastHandledRestartRevision = newRevision
                suppressNextZeroOffsetTelemetry = true
                timerWordProgress = 0
                content.isClassicPaused = false
                isUserScrolling = false
                showRetakeBadge = false
                content.livePaceWPM = 0
                content.livePaceDeltaSeconds = 0
                content.liveElapsedSeconds = 0
                content.liveEffectiveCharCount = 0
                content.isEffectivelyListening = isEffectivelyListening
            }
            .onChange(of: isEffectivelyListening) { _, listening in
                content.isEffectivelyListening = listening
            }
    }

    var body: some View {
        floatingPlaybackLifecycleView
            // Register inlineEditRevision BEFORE effectiveCharCount so post-edit offset adjustments never log false retakes.
            .onChange(of: content.inlineEditRevision) { _, newRevision in
                lastHandledInlineEditRevision = newRevision
                let targetPromptOffset = content.inlineEditTargetCharOffset
                if listeningMode != .wordTracking {
                    timerWordProgress = PromptInlineEditor.displayWordProgress(
                        forPromptOffset: targetPromptOffset,
                        inDisplayWords: words,
                        prompt: content.promptScript
                    )
                }
                let postEditOffset = effectiveCharCount
                suppressedTelemetryOffset = postEditOffset
                content.liveEffectiveCharCount = postEditOffset
                content.isEffectivelyListening = isEffectivelyListening
            }
            .onChange(of: effectiveCharCount) { _, newOffset in
                content.liveEffectiveCharCount = newOffset
                if content.inlineEditRevision != lastHandledInlineEditRevision
                    || content.contentResetRevision != lastHandledContentResetRevision {
                    return
                }
                if let suppressed = suppressedTelemetryOffset {
                    suppressedTelemetryOffset = nil
                    if newOffset == suppressed { return }
                }
                if newOffset == 0 && (suppressNextZeroOffsetTelemetry || content.takeRestartRevision != lastHandledRestartRevision) {
                    suppressNextZeroOffsetTelemetry = false
                    return
                }
                if newOffset > 0 {
                    suppressNextZeroOffsetTelemetry = false
                }
                guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing else { return }
                takeSession.recordProgress(
                    characterOffset: effectivePromptCharOffset,
                    at: ProcessInfo.processInfo.systemUptime,
                    isRetake: false,
                    overlayContent: content
                )
                if !NotchSettings.shared.hasCompletedFirstSession,
                   StudioOnboardingProgressEvaluator.isMeaningfulPrompterProgress(
                       characterOffset: effectivePromptCharOffset,
                       totalCharacterCount: content.promptScript.characterCount
                   ) {
                    NotchSettings.shared.hasCompletedFirstSession = true
                }
            }
            .onChange(of: content.manualMarkerRevision) { _, _ in
                guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive else { return }
                takeSession.addManualMarker(
                    label: content.lastMarkerLabel,
                    at: ProcessInfo.processInfo.systemUptime
                )
            }
            .onDisappear {
                isMenuTracking = false
                cancelCountdown()
                cancelAutoDismiss()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                isMenuTracking = true
            }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
                isMenuTracking = false
            }
            .onChange(of: speechRecognizer.rewindSentenceRevision) { _, _ in
                performSentenceRewind()
            }
            .onChange(of: speechRecognizer.retakeBannerRevision) { _, revision in
                guard revision > 0 else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    showRetakeBadge = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    if speechRecognizer.retakeBannerRevision == revision {
                        withAnimation(.easeIn(duration: 0.2)) {
                            showRetakeBadge = false
                        }
                    }
                }
            }
    }

    private func requestDismiss() {
        cancelAutoDismiss()
        if let onDismiss {
            onDismiss()
        } else {
            speechRecognizer.forceStop()
            speechRecognizer.shouldDismiss = true
        }
    }

    private func scheduleAutoDismiss() {
        cancelAutoDismiss()
        guard followingCursor || !NSWorkspace.shared.isVoiceOverEnabled else { return }
        let restartRev = content.takeRestartRevision
        let hasRoughCutActions = !followingCursor && takeSession.finalizedSnapshot?.roughCutSummary?.isAvailable == true
        let initialDwellMs = hasRoughCutActions ? 4_500 : 1_500
        autoDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(initialDwellMs))
            while !Task.isCancelled
                    && (isHoveringDoneSummary
                        || isMenuTracking
                        || (!followingCursor && NSWorkspace.shared.isVoiceOverEnabled)
                        || NSApp.windows.contains(where: {
                            $0.isVisible
                                && $0.level.rawValue >= NSWindow.Level.popUpMenu.rawValue
                                && !($0 is PrompterPanel)
                        })) {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled,
                  content.takeRestartRevision == restartRev,
                  !content.isInlineEditing,
                  !isTalkingPoints,
                  isDone,
                  !hasNextPage else { return }
            requestDismiss()
        }
    }

    private func cancelAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
    }

    private func performSentenceRewind() {
        guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing, !isTalkingPoints else { return }
        if listeningMode == .wordTracking {
            speechRecognizer.rewindSentence()
        } else {
            let targetOffset = content.promptScript.previousSentenceStartOffset(before: effectivePromptCharOffset)
            timerWordProgress = PromptInlineEditor.displayWordProgress(
                forPromptOffset: targetOffset,
                inDisplayWords: words,
                prompt: content.promptScript
            )
            speechRecognizer.retakeCount += 1
            speechRecognizer.retakeBannerRevision &+= 1
        }
    }

    private var hasTerminalSpeechError: Bool {
        guard let err = speechRecognizer.error, !err.isEmpty else { return false }
        return !speechRecognizer.isStarting
    }

    private func continueInClassicMode() {
        timerWordProgress = wordProgressForCharOffset(speechRecognizer.recognizedCharCount)
        NotchSettings.shared.listeningMode = .classic
        speechRecognizer.stop()
        speechRecognizer.clearError()
        content.isClassicPaused = false
    }

    @ViewBuilder
    private var floatingShellBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        if usesDarkGlassSurface {
            let safeOpacity = max(NotchSettings.minGlassScrimOpacity, NotchSettings.shared.glassOpacity)
            ZStack {
                GlassEffectView()
                shape
                    .fill(Color.black.opacity(safeOpacity))
            }
        } else {
            shape
                .fill(palette.canvasBackground)
        }
    }

    private var floatingHeaderStatus: (dot: Color, label: String, textColor: Color) {
        if takeSession.isAwaitingOBSStart {
            return (palette.statusWarning, "OBS…", palette.textSecondary)
        }
        if content.isPreRollActive {
            return (palette.accent, "GET READY", palette.textSecondary)
        }
        if takeSession.isOBSAnchored {
            return (palette.statusDanger, "OBS REC", palette.textSecondary)
        }
        if speechRecognizer.isStarting {
            return (palette.accent.opacity(0.75), "STARTING", palette.textTertiary)
        }
        return (
            isEffectivelyListening ? palette.accent : palette.textTertiary,
            isEffectivelyListening ? "LIVE" : "PAUSED",
            isEffectivelyListening ? palette.textSecondary : palette.textTertiary
        )
    }

    private var floatingHeaderBar: some View {
        let status = floatingHeaderStatus
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(status.dot)
                        .frame(width: 6, height: 6)
                    Text(status.label)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(status.textColor)
                        .tracking(0.6)
                        .lineLimit(1)
                }

                if let hookBadge = content.hookStageBadge {
                    let isMainBody = hookBadge == "MAIN BODY"
                    Text(hookBadge)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .tracking(0.5)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(isMainBody ? Color.black.opacity(0.62) : palette.accent)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.2), lineWidth: 1)
                        )
                        .accessibilityLabel(content.hookStageAccessibilityBadge ?? hookBadge)
                } else if content.pageCount > 1 {
                    let badgeTitle: String = {
                        if let title = content.currentPageTitle {
                            return "P\(content.currentPageIndex + 1)/\(content.pageCount) · \(title)"
                        }
                        return "Page \(content.currentPageIndex + 1) / \(content.pageCount)"
                    }()
                    Text(badgeTitle)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(palette.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                }

                if NotchSettings.shared.showPacingCoach,
                   let snapshot = takeSession.paceSnapshot,
                   snapshot.rollingWPM > 0 {
                    StudioPaceBadge(
                        snapshot: snapshot,
                        compact: NotchSettings.shared.notchWidth < 400,
                        palette: palette
                    )
                }

                Spacer()

                if NotchSettings.shared.showElapsedTime {
                    ElapsedTimeView(
                        fontSize: 11,
                        color: palette.textSecondary,
                        anchorDate: takeSession.timerAnchorDate,
                        isHolding: takeSession.isAwaitingOBSStart,
                        isRunning: !content.isPreRollActive && !content.isInlineEditing
                    )
                    .id(content.takeRestartRevision)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(palette.sidebarBackground.opacity(NotchSettings.shared.floatingGlassEffect ? 0.55 : 1.0))

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)
        }
    }

    private var floatingPrompterView: some View {
        let settings = NotchSettings.shared
        return VStack(spacing: 0) {
            GeometryReader { geo in
                let textHeight = geo.size.height
                let fitResult: SmartTextFitResult? = (!isTalkingPoints && settings.smartTextFitEnabled)
                    ? SmartTextFitCache.resolve(
                        words: words,
                        paragraphBreakIndices: content.paragraphBreakBeforeWordIndices,
                        baseFontSize: settings.teleprompterFontSize,
                        viewport: geo.size,
                        configuration: settings.smartTextFitConfig,
                        bounds: .macOverlay
                    )
                    : nil
                let resolvedFont = fitResult.map {
                    settings.fontFamilyPreset.font(size: $0.fontSize)
                } ?? settings.font

                ZStack(alignment: textHeight < 56 ? .bottomTrailing : .bottom) {
                    if isTalkingPoints, let deck = content.talkingPointsDeck {
                        TalkingPointsCardView(
                            deck: deck,
                            activeCardIndex: content.activeCardIndex,
                            cardElapsedSeconds: content.cardElapsedSeconds,
                            fontSize: settings.teleprompterFontSize,
                            fontFamilyPreset: settings.fontFamilyPreset,
                            textColor: adaptiveHighlightColor,
                            cueColor: adaptiveCueColor,
                            showNextPreview: settings.talkingPointsShowNextPreview,
                            isInteractive: !followingCursor && !takeSession.isAwaitingOBSStart && !content.isPreRollActive,
                            onPreviousCard: onPreviousCard,
                            onNextCard: onNextCard
                        )
                        .opacity(content.isPreRollActive ? 0.28 : 1.0)
                        .allowsHitTesting(!content.isPreRollActive && !followingCursor)
                    } else {
                        ZStack(alignment: .topLeading) {
                            let scrollView = SpeechScrollView(
                                words: words,
                                highlightedCharCount: effectiveCharCount,
                                font: resolvedFont,
                                highlightColor: adaptiveHighlightColor,
                                cueColor: adaptiveCueColor,
                                cueUnreadOpacity: settings.cueBrightness.unreadOpacity,
                                cueReadOpacity: settings.cueBrightness.readOpacity,
                                onWordTap: { charOffset in
                                    guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing else { return }
                                    if listeningMode == .wordTracking {
                                        speechRecognizer.jumpTo(charOffset: charOffset)
                                    } else {
                                        timerWordProgress = wordProgressForCharOffset(charOffset)
                                    }
                                },
                                onManualScroll: { scrolling, newProgress in
                                    guard !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing else { return }
                                    isUserScrolling = scrolling
                                    if !scrolling {
                                        timerWordProgress = max(0, min(Double(words.count), newProgress))
                                    }
                                },
                                smoothScroll: listeningMode != .wordTracking,
                                smoothWordProgress: timerWordProgress,
                                isListening: isEffectivelyListening,
                                readingPosition: settings.readingPosition,
                                paragraphBreakBeforeWordIndices: (settings.showParagraphDividers || fitResult != nil)
                                    ? content.paragraphBreakBeforeWordIndices
                                    : [],
                                scrollPreservationRevision: content.inlineEditRevision,
                                isScrollWheelEnabled: !content.isInlineEditing,
                                promptScript: content.promptScript,
                                contentRevision: content.contentRevision,
                                lineSpacingMultiplier: settings.lineSpacingMultiplier,
                                horizontalMarginPercent: fitResult != nil ? 0 : settings.readingMarginPercent,
                                baseHorizontalInset: fitResult.map { max(8, $0.innerMargin) } ?? 16,
                                minTextColumnWidth: fitResult != nil ? 120 : 180,
                                eyeLineIndicatorStyle: settings.eyeLineIndicatorStyle,
                                emphasizedFont: settings.emphasizedFont(for: resolvedFont),
                                emphasisColor: settings.resolvedEmphasisColor(
                                    isDarkSurface: palette.isDark,
                                    isTranslucentSurface: settings.floatingGlassEffect
                                ),
                                isDarkSurface: palette.isDark,
                                showParagraphDividerDots: settings.showParagraphDividers,
                                lineSpacingOverride: fitResult?.extraLineSpacing,
                                paragraphSpacingOverride: fitResult?.paragraphSpacing,
                                centeredLines: fitResult != nil && settings.smartTextFitCenterText,
                                phoneticHints: settings.showPhoneticHints ? content.phoneticHints : [:],
                                phoneticHintsRevision: settings.showPhoneticHints ? content.phoneticHintsRevision : 0,
                                isTranslucentSurface: settings.floatingGlassEffect
                            )
                            .id("\(content.currentPageIndex)-\(content.takeRestartRevision)")
                            .opacity(content.isPreRollActive ? 0.28 : 1.0)
                            .allowsHitTesting(!content.isPreRollActive && !content.isInlineEditing)

                            Group {
                                if let fitResult {
                                    scrollView
                                        .frame(
                                            width: fitResult.safeZoneRect.width,
                                            height: fitResult.safeZoneRect.height
                                        )
                                        .clipped()
                                        .mask {
                                            VStack(spacing: 0) {
                                                Color.white
                                                LinearGradient(
                                                    colors: [.white, .clear],
                                                    startPoint: .top,
                                                    endPoint: .bottom
                                                )
                                                .frame(height: 24)
                                            }
                                        }
                                        .offset(x: fitResult.safeZoneRect.minX, y: fitResult.safeZoneRect.minY)
                                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: fitResult)
                                } else {
                                    scrollView
                                        .padding(.top, 10)
                                        .mask {
                                            VStack(spacing: 0) {
                                                Color.white
                                                LinearGradient(
                                                    colors: [.white, .clear],
                                                    startPoint: .top,
                                                    endPoint: .bottom
                                                )
                                                .frame(height: 24)
                                            }
                                        }
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                            if let fitResult, settings.smartTextFitShowGuide, !content.isPreRollActive {
                                CameraSafeZoneGuideOverlay(
                                    result: fitResult,
                                    preset: settings.smartTextFitLensPreset,
                                    accentColor: palette.accent,
                                    compact: true
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }

                    if content.isPreRollActive {
                        StudioPreRollOverlayView(
                            remaining: content.preRollRemaining,
                            total: content.preRollTotal,
                            palette: palette,
                            showsControls: !followingCursor,
                            announcesBeats: !content.isHookResetCueActive,
                            headlineOverride: content.preRollHeadlineOverride,
                            skipTitleOverride: content.preRollSkipTitleOverride,
                            onSkip: onSkipPreRoll,
                            onCancel: onDismiss
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if hasTerminalSpeechError, let error = speechRecognizer.error {
                        PrompterErrorBannerView(
                            headline: "Voice follow unavailable",
                            message: error,
                            showOpenSettings: speechRecognizer.permissionSettingsURL != nil,
                            availableWidth: geo.size.width,
                            palette: palette,
                            onOpenSettings: { speechRecognizer.openPermissionSettings() },
                            onContinueInClassic: { continueInClassicMode() }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    } else if showsAccessibilityBanner {
                        StudioAccessibilityFallbackBanner(
                            status: content.hotkeyMonitorStatus,
                            availableHeight: textHeight,
                            palette: palette,
                            onGrantAccess: { onRequestAccessibilityAccess?() },
                            onDismiss: { onDismissAccessibilityBanner?() }
                        )
                    }
                }
                .onAppear {
                    if geo.size.width > 1 && geo.size.height > 1 {
                        prompterViewportSize = geo.size
                    }
                }
                .onChange(of: geo.size) { _, newSize in
                    if newSize.width > 1 && newSize.height > 1 {
                        prompterViewportSize = newSize
                    }
                }
            }

            floatingBottomControlDock
        }
    }

    private var floatingBottomControlDock: some View {
        let liveWidth = prompterViewportSize.width > 1
            ? prompterViewportSize.width
            : NotchSettings.shared.notchWidth
        let isVeryNarrow = liveWidth < 330
        let isNarrow = liveWidth < 380
        let isMedium = liveWidth < 420
        let showingEdit = canShowPausedEditButton
        let hasPriorityStatus = hasTerminalSpeechError
            || !NotchSettings.shared.hideFromScreenShare
            || content.allowScreenShareForThisTake
        let showWaveform = !takeSession.isAwaitingOBSStart
            && !(isVeryNarrow && (showingEdit || hasPriorityStatus))
        let waveformWidth: CGFloat = isVeryNarrow
            ? 32
            : (isMedium && (showingEdit || hasPriorityStatus) ? 36 : (isNarrow ? 64 : (showingEdit ? 68 : 112)))
        let waveformBars: Int = isVeryNarrow
            ? 7
            : (isMedium && (showingEdit || hasPriorityStatus) ? 8 : (isNarrow ? 14 : (showingEdit ? 14 : 24)))
        let buttonSpacing: CGFloat = isVeryNarrow ? 3 : 4
        let dockProgress: Double = isTalkingPoints
            ? Double(content.activeCardIndex + 1) / Double(max(1, content.talkingPointsDeck?.cards.count ?? 1))
            : (totalCharCount > 0 ? Double(effectiveCharCount) / Double(totalCharCount) : 0)

        return VStack(spacing: 0) {
            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            HStack(alignment: .center, spacing: isVeryNarrow ? 4 : (isNarrow ? 6 : 8)) {
                if showWaveform {
                    OverlayWaveformLeaf(
                        speechRecognizer: speechRecognizer,
                        progress: dockProgress,
                        activeColor: palette.accent,
                        inactiveColor: palette.borderStrong,
                        maxBars: waveformBars
                    )
                    .frame(width: waveformWidth, height: 24, alignment: .leading)
                }

                floatingStatusReadout

                HStack(spacing: buttonSpacing) {
                    floatingControlButtons
                }
            }
            .frame(height: 28)
            .padding(.horizontal, isVeryNarrow ? 10 : 14)
            .padding(.vertical, 8)
            .background(palette.surface.opacity(NotchSettings.shared.floatingGlassEffect && !reduceTransparency ? 0.72 : 1.0))
        }
    }

    @ViewBuilder
    private var floatingStatusReadout: some View {
        if hasTerminalSpeechError {
            Label("Voice follow paused", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.statusDanger)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if !NotchSettings.shared.hideFromScreenShare || content.allowScreenShareForThisTake {
            Label("Visible in screen share", systemImage: "eye.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.statusWarningText)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if takeSession.isAwaitingOBSStart {
            HStack(spacing: 5) {
                Circle()
                    .fill(palette.statusWarning)
                    .frame(width: 5, height: 5)
                Text("Starting OBS…")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let obsWarning = takeSession.obsSyncStatusMessage, !obsWarning.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.statusWarning)
                Text(obsWarning)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .help(obsWarning)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if showRetakeBadge {
            HStack(spacing: 5) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 9, weight: .semibold))
                Text("Retake · rewound")
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(palette.accent)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(palette.accentSubtle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(palette.accent.opacity(0.35), lineWidth: 1)
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.opacity)
        } else if listeningMode == .wordTracking,
                  NotchSettings.shared.showLastSpokenWords {
            Text(speechRecognizer.lastSpokenText.split(separator: " ").suffix(3).joined(separator: " "))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var floatingControlButtons: some View {
        let armingLocked = takeSession.isAwaitingOBSStart
        let controlsLocked = armingLocked || content.isPreRollActive || content.isInlineEditing

        if !followingCursor {
            if !isTalkingPoints {
                Button {
                    content.showSmartFitPopover.toggle()
                } label: {
                    StudioOverlayIconButton(
                        systemImage: "viewfinder",
                        isActive: NotchSettings.shared.smartTextFitEnabled || content.showSmartFitPopover,
                        palette: palette,
                        surfaceOverride: palette.elevatedSurface
                    )
                }
                .buttonStyle(.plain)
                .help("Smart Text Fit")
                .accessibilityLabel("Smart Text Fit")
                .popover(isPresented: $content.showSmartFitPopover, arrowEdge: .bottom) {
                    SmartTextFitPopoverView(
                        settings: NotchSettings.shared,
                        words: words,
                        paragraphBreakIndices: content.paragraphBreakBeforeWordIndices,
                        baseFontSize: NotchSettings.shared.teleprompterFontSize,
                        viewportSize: prompterViewportSize,
                        bounds: .macOverlay,
                        palette: palette
                    )
                }
            }

            Button {
                if let onRewindAction {
                    onRewindAction()
                } else {
                    performSentenceRewind()
                }
            } label: {
                StudioOverlayIconButton(
                    systemImage: "arrow.counterclockwise",
                    isActive: false,
                    palette: palette,
                    surfaceOverride: palette.elevatedSurface
                )
            }
            .buttonStyle(.plain)
            .disabled(controlsLocked)
            .opacity(controlsLocked ? 0.35 : 1)
            .accessibilityLabel(isTalkingPoints ? "Restart card or go back" : "Rewind sentence")
            .help(isTalkingPoints ? "Restart card / Previous card (←)" : "Rewind sentence (←)")
        }

        if !followingCursor {
            if isTalkingPoints, (content.talkingPointsDeck?.cards.count ?? 0) > 1 || content.pageCount > 1 {
                Button {
                    onNextCard?()
                } label: {
                    StudioOverlayIconButton(
                        systemImage: "forward.fill",
                        isActive: false,
                        palette: palette,
                        surfaceOverride: palette.elevatedSurface
                    )
                }
                .buttonStyle(.plain)
                .disabled(controlsLocked)
                .opacity(controlsLocked ? 0.35 : 1)
                .accessibilityLabel("Next card")
                .help("Next card (→)")
            } else if content.pageCount > 1 {
                if hasNextPage {
                    Button {
                        speechRecognizer.shouldAdvancePage = true
                    } label: {
                        StudioOverlayIconButton(
                            systemImage: "forward.fill",
                            isActive: false,
                            palette: palette,
                            surfaceOverride: palette.elevatedSurface
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(controlsLocked)
                    .opacity(controlsLocked ? 0.35 : 1)
                    .accessibilityLabel("Next page")
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.5)
                            .onEnded { _ in
                                guard !controlsLocked else { return }
                                content.showPagePicker = true
                            }
                    )
                } else {
                    Button {
                        content.jumpToPageIndex = 0
                    } label: {
                        StudioOverlayIconButton(
                            systemImage: "backward.end.fill",
                            isActive: false,
                            palette: palette,
                            surfaceOverride: palette.elevatedSurface
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(controlsLocked)
                    .opacity(controlsLocked ? 0.35 : 1)
                    .accessibilityLabel("Return to first page")
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.5)
                            .onEnded { _ in
                                guard !controlsLocked else { return }
                                content.showPagePicker = true
                            }
                    )
                }
            }
        }

        if canShowPausedEditButton {
            Button {
                onRequestInlineEdit?()
            } label: {
                StudioOverlayIconButton(
                    systemImage: "pencil.line",
                    isActive: false,
                    palette: palette,
                    surfaceOverride: palette.elevatedSurface
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isTalkingPoints ? "Edit current card" : "Edit current line")
            .help(isTalkingPoints ? "Edit current card (E / ⌘E)" : "Edit current line (E / ⌘E)")
        }

        if !followingCursor {
            if let onToggleCameraPreview {
                let cameraLocked = armingLocked || content.isInlineEditing
                Button {
                    onToggleCameraPreview()
                } label: {
                    StudioOverlayIconButton(
                        systemImage: content.isCameraPreviewVisible ? "video.fill" : "video",
                        isActive: content.isCameraPreviewVisible,
                        palette: palette,
                        surfaceOverride: palette.elevatedSurface
                    )
                }
                .buttonStyle(.plain)
                .disabled(cameraLocked)
                .opacity(cameraLocked ? 0.35 : 1)
                .accessibilityLabel(content.isCameraPreviewVisible ? "Hide framing preview" : "Show framing preview")
                .help("Toggle framing preview (⌥⌘K)")
            }

            if content.isPreRollActive {
                Button {
                    onSkipPreRoll?()
                } label: {
                    StudioOverlayIconButton(
                        systemImage: "play.fill",
                        isActive: true,
                        palette: palette,
                        surfaceOverride: palette.elevatedSurface
                    )
                }
                .buttonStyle(.plain)
                .help("Start now (Space)")
                .accessibilityLabel("Start now")
            } else if listeningMode == .classic {
                Button {
                    if let onTogglePause {
                        onTogglePause()
                    } else {
                        content.isClassicPaused.toggle()
                    }
                } label: {
                    StudioOverlayIconButton(
                        systemImage: content.isClassicPaused ? "play.fill" : "pause.fill",
                        isActive: !content.isClassicPaused && !armingLocked,
                        palette: palette,
                        surfaceOverride: palette.elevatedSurface
                    )
                }
                .buttonStyle(.plain)
                .disabled(armingLocked)
                .opacity(armingLocked ? 0.35 : 1)
                .accessibilityLabel(content.isClassicPaused ? "Resume scrolling" : "Pause scrolling")
            } else {
                Button {
                    if let onTogglePause {
                        onTogglePause()
                    } else if speechRecognizer.isListening || speechRecognizer.isStarting {
                        speechRecognizer.stop()
                    } else {
                        speechRecognizer.resume()
                    }
                } label: {
                    StudioOverlayIconButton(
                        systemImage: speechRecognizer.isListening ? "mic.fill" : "mic.slash.fill",
                        isActive: speechRecognizer.isListening,
                        isLoading: speechRecognizer.isStarting,
                        palette: palette,
                        surfaceOverride: palette.elevatedSurface
                    )
                }
                .buttonStyle(.plain)
                .disabled(armingLocked)
                .opacity(armingLocked ? 0.35 : 1)
                .accessibilityLabel((speechRecognizer.isListening || speechRecognizer.isStarting) ? "Mute microphone" : "Unmute microphone")
            }

            Button {
                requestDismiss()
            } label: {
                StudioOverlayIconButton(
                    systemImage: "xmark",
                    isActive: false,
                    palette: palette,
                    surfaceOverride: palette.elevatedSurface
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop prompter")
            .help("Stop prompter (Esc)")
        }
    }

    private func startCountdown() {
        countdownTimer?.invalidate()
        countdownRemaining = NotchSettings.shared.autoNextPageDelay
        guard countdownRemaining > 0 else {
            countdownTimer = nil
            DispatchQueue.main.async {
                speechRecognizer.shouldAdvancePage = true
            }
            return
        }
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { timer in
            DispatchQueue.main.async {
                countdownRemaining -= 1
                if countdownRemaining <= 0 {
                    timer.invalidate()
                    countdownTimer = nil
                    speechRecognizer.shouldAdvancePage = true
                }
            }
        }
    }

    private func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownRemaining = 0
    }

    private var floatingPagePickerView: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 6) {
                Text("JUMP TO PAGE")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.textTertiary)
                    .tracking(0.6)
                    .padding(.bottom, 2)

                ForEach(0..<content.pageCount, id: \.self) { i in
                    let preview = i < content.pagePreviews.count ? content.pagePreviews[i] : ""
                    let chapterTitle = (i < content.pageTitles.count && !content.pageTitles[i].isEmpty)
                        ? content.pageTitles[i] : preview
                    let isCurrent = i == content.currentPageIndex
                    if !chapterTitle.isEmpty {
                        Button {
                            content.jumpToPageIndex = i
                            content.showPagePicker = false
                        } label: {
                            HStack(spacing: 10) {
                                Text("\(i + 1)")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(isCurrent ? palette.accent : palette.textPrimary)
                                    .frame(width: 24)
                                Text(chapterTitle)
                                    .font(.system(size: 13, weight: isCurrent ? .medium : .regular))
                                    .foregroundStyle(isCurrent ? palette.textPrimary : palette.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer()
                            }
                            .padding(.vertical, 6)
                            .padding(.horizontal, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(isCurrent ? palette.accentSubtle : palette.surface)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(
                                        isCurrent ? palette.accent.opacity(0.4) : palette.borderSubtle,
                                        lineWidth: 1
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Text("Tap a page to jump")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textTertiary)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .transition(.opacity)
    }

    private var floatingDoneView: some View {
        VStack {
            Spacer()
            if hasNextPage {
                VStack(spacing: 8) {
                    if countdownRemaining > 0 {
                        Text("\(countdownRemaining)")
                            .font(.system(size: 26, weight: .bold, design: .monospaced))
                            .foregroundStyle(palette.textPrimary)
                            .contentTransition(.numericText())
                            .animation(.easeInOut(duration: 0.3), value: countdownRemaining)
                    }
                    if followingCursor {
                        Text("Next Page")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                    } else {
                        Button {
                            cancelCountdown()
                            speechRecognizer.shouldAdvancePage = true
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("Next Page")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(palette.accent)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(palette.statusSuccess)
                        Text("Done")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        if !followingCursor {
                            Button {
                                requestDismiss()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(palette.textTertiary)
                                    .frame(width: 18, height: 18)
                                    .background(palette.elevatedSurface, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Close take summary")
                            .help("Close (Esc)")
                        }
                    }
                    if let snapshot = takeSession.finalizedSnapshot,
                       snapshot.summary.spokenWordsCompleted > 0 || !snapshot.record.markers.isEmpty {
                        StudioTakeSummaryView(
                            summary: snapshot.summary,
                            takeRecord: snapshot.record,
                            palette: palette,
                            isSavedToHistory: takeSession.didPersistLastTake,
                            onRequestExport: { format, record in
                                requestDismiss()
                                TextreamService.shared.exportLastTake(format: format, record: record)
                            },
                            roughCutSummary: snapshot.roughCutSummary,
                            compact: true,
                            interactive: !followingCursor
                        )
                    }
                }
                .padding(.horizontal, 12)
                .onHover { hovering in
                    isHoveringDoneSummary = hovering
                }
            }
            Spacer()
        }
        .transition(.scale.combined(with: .opacity))
    }
}
