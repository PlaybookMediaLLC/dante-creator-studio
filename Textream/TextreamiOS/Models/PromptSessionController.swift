import CoreGraphics
import Foundation
import Observation

enum PromptScrollSpeedAdjustment {
    static let minimumSpeed = 0.5
    static let maximumSpeed = 8.0
    static let speedStep = 0.5

    static func isHorizontalSwipe(
        velocity: CGPoint,
        translation: CGPoint = .zero
    ) -> Bool {
        // Very slow drags can cross UIPanGestureRecognizer's movement
        // threshold while reporting almost no instantaneous velocity. Use
        // their accumulated translation only in that low-velocity case.
        let vector = max(abs(velocity.x), abs(velocity.y)) >= 24
            ? velocity
            : translation
        let horizontal = abs(vector.x)
        let vertical = abs(vector.y)
        return horizontal > vertical * 1.35
    }

    static func adjustedSpeed(
        startingSpeed: Double,
        horizontalTranslation: CGFloat,
        viewWidth: CGFloat
    ) -> Double {
        let effectiveWidth = max(160, Double(viewWidth))
        // A full-width swipe changes four words per second. The same gesture
        // therefore has a consistent feel in portrait and landscape.
        let delta = Double(horizontalTranslation) / effectiveWidth * 4
        let unsnapped = startingSpeed + delta
        let snapped = (unsnapped / speedStep).rounded() * speedStep
        return min(maximumSpeed, max(minimumSpeed, snapped))
    }
}

@MainActor
protocol PromptCaptureControlling: AnyObject {
    var recordingState: CaptureRecordingState { get }
    var isRecording: Bool { get }
    var isActivelyRecording: Bool { get }
    var isSaving: Bool { get }
    var isCameraAvailable: Bool { get }
    var isAudioAvailable: Bool { get }
    var isPhotosAccessReady: Bool { get }
    var isSwitchingCamera: Bool { get }
    var isConfiguringFormat: Bool { get }
    var isPausedForReview: Bool { get }
    var canRetrySave: Bool { get }
    var isInterrupted: Bool { get }
    var elapsedRecordingTime: TimeInterval { get }
    var errorMessage: String? { get }
    var onInterrupted: (() -> Void)? { get set }
    var stagedTakeHandler: (@MainActor (URL, TimeInterval) -> Void)? { get set }
    var stagedTakeFailureHandler: (@MainActor (URL, String?) -> Void)? { get set }

    func connectSpeechFollower(_ follower: SpeechFollower)
    @discardableResult
    func prepare(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        cameraRequired: Bool
    ) async -> Bool
    @discardableResult
    func prepare(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        audioMeteringEnabled: Bool,
        cameraRequired: Bool,
        preferredResolution: CaptureResolution,
        preferredFrameRate: CaptureFrameRate,
        preferredAudioInputUID: String?
    ) async -> Bool
    @discardableResult
    func preparePhotosAccessForRecording() async -> Bool
    @discardableResult
    func startRecording() async -> Bool
    @discardableResult
    func startStagedTakeRecording(to destinationURL: URL) async -> Bool
    func stopRecording()
    func retrySaving() async
    func discardPendingRecording()
    func switchCamera()
    func pauseSessionForReview()
    func resumeSessionAfterReview()
    func handleSceneDidBecomeActiveIfPendingReviewResume()
    func stopSession()
}

extension PromptCaptureControlling {
    var isConfiguringFormat: Bool { false }
    var isPausedForReview: Bool { false }

    @discardableResult
    func prepare(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        audioMeteringEnabled: Bool,
        cameraRequired: Bool,
        preferredResolution: CaptureResolution,
        preferredFrameRate: CaptureFrameRate,
        preferredAudioInputUID: String?
    ) async -> Bool {
        await prepare(
            cameraEnabled: cameraEnabled,
            audioEnabled: audioEnabled,
            audioAnalysisEnabled: audioAnalysisEnabled,
            cameraRequired: cameraRequired
        )
    }

    func handleSceneDidBecomeActiveIfPendingReviewResume() {}
}

@Observable
@MainActor
final class PromptSessionController {
    let configuration: PromptSessionConfiguration
    let pageTitles: [String]
    private(set) var currentPageIndex: Int
    let speechFollower: SpeechFollower
    let captureController: CaptureController
    let multiTakeStore: MultiTakeSessionStore

    private(set) var prompt: PromptScript {
        didSet {
            refreshPhoneticHints()
        }
    }
    private(set) var phoneticHints: [Int: String] = [:]
    private(set) var phoneticHintsRevision: Int = 0
    private(set) var sessionPages: [String]
    var pages: [String] { sessionPages }
    private(set) var talkingPointsDeck: TalkingPointsDeck
    private(set) var activeCardIndex: Int = 0
    private(set) var cardElapsedSeconds: TimeInterval = 0
    private(set) var isInlineEditing = false
    private(set) var inlineEditContext: PromptInlineEditContext?
    private(set) var inlineEditError: String?
    private(set) var isReviewingMultiTake = false
    private(set) var multiTakeSession: MultiTakeSession?
    private(set) var activeSceneIndex: Int = 0

    private(set) var isPrepared = false
    private(set) var isPromptRunning = false
    private(set) var showsCamera: Bool
    private(set) var timerWordProgress: Double = 0
    private(set) var preparationMessage = "Preparing…"
    private(set) var isUserScrolling = false
    private(set) var isSpeechReady = false
    private(set) var scrollSpeed: Double
    private(set) var isAdjustingScrollSpeed = false
    private(set) var paceSnapshot: PaceSnapshot?
    private(set) var preRollState: PreRollState = .idle
    private(set) var isLaunchingRecording = false
    private(set) var captureRigSettings: CaptureRigSettings
    private(set) var sessionHookVariants: [String]
    private(set) var currentStageIndex: Int = 0
    private(set) var isHookResetCueActive = false
    private(set) var hookResetCueHeadline: String?
    private(set) var isUsingClassicFallback = false

    var activeFollowMode: FollowMode {
        isUsingClassicFallback ? .classic : configuration.followMode
    }

    var isPreRollActive: Bool { preRollState.isActive }
    var preRollRemaining: Int { preRollState.remainingSeconds }
    var preRollTotal: Int { preRollState.totalSeconds }
    var isTalkingPoints: Bool { configuration.displayMode == .talkingPoints }
    var isMultiTakeActive: Bool {
        configuration.sessionMode == .record && configuration.multiTakeEnabled && multiTakeSession != nil
    }

    var currentHookStage: HookShootStage? {
        hookSessionPlan?.stage(at: currentStageIndex)
    }

    var hookStageBadge: String? {
        currentHookStage?.badgeLabel
    }

    var hookStageAccessibilityBadge: String? {
        currentHookStage?.accessibilityBadgeLabel
    }

    var isOnHookStage: Bool {
        currentHookStage?.isHook == true
    }

    var currentStageTitle: String? {
        if let stage = currentHookStage {
            return stage.markerLabel
        }
        return currentPageTitle
    }

    private var currentStageTimelineSlot: Int {
        currentHookStage?.timelineSlot ?? currentPageIndex
    }

    private var currentStageMarkerKind: TakeMarkerKind {
        currentHookStage?.markerKind ?? .chapter
    }

    var activeScene: RecordingScene? {
        guard let session = multiTakeSession,
              session.scenes.indices.contains(activeSceneIndex) else {
            return nil
        }
        return session.scenes[activeSceneIndex]
    }

    var activeCard: TalkingPointCard? {
        guard talkingPointsDeck.cards.indices.contains(activeCardIndex) else { return nil }
        return talkingPointsDeck.cards[activeCardIndex]
    }

    @ObservationIgnored var onPagesDidUpdate: (([String], UUID?) -> Void)?
    @ObservationIgnored var onHookVariantsDidUpdate: (([String], UUID?) -> Void)?
    @ObservationIgnored var onHookVariantDidUpdate: ((UUID?, Int, String, String) -> Void)?
    @ObservationIgnored var onRequestOpenInlineEdit: (() -> Void)?

    @ObservationIgnored private let captureBridge: any PromptCaptureControlling
    @ObservationIgnored private let preRollCoordinator: PreRollCountdownCoordinator
    @ObservationIgnored private let audioCuePlayer = PreRollAudioCuePlayer()
    @ObservationIgnored private let nowClock: @MainActor () -> TimeInterval
    @ObservationIgnored private let hookSessionPlan: HookVariantSessionPlan?
    @ObservationIgnored private var pendingTimelineStageSync: HookShootStage?
    @ObservationIgnored private var pacingEngine: PacingCoachEngine
    @ObservationIgnored private var timelineRecorder: TakeTimelineRecorder
    @ObservationIgnored private let hardwareBridge = HardwareControlBridge()
    @ObservationIgnored private var lastPacedCharacterOffset = 0
    @ObservationIgnored private var progressTimer: Timer?
    @ObservationIgnored private var lastTickTime: TimeInterval?
    @ObservationIgnored private var wasRunningBeforeManualScroll = false
    @ObservationIgnored private var wasRunningBeforeInlineEdit = false
    @ObservationIgnored private var wasRunningBeforeHookResetCue = false
    @ObservationIgnored private var inlineEditTargetPageIndex: Int = 0
    @ObservationIgnored private var inlineEditTargetHookVariantIndex: Int?
    @ObservationIgnored private var inlineEditSceneID: UUID?
    @ObservationIgnored private var inlineEditSourceRawText: String = ""
    @ObservationIgnored private var scrollSpeedAtGestureStart: Double
    @ObservationIgnored private var launchRecordingTask: Task<Void, Never>?
    @ObservationIgnored private var launchGeneration: UInt64 = 0
    @ObservationIgnored private var isShutDown = false
    @ObservationIgnored private var activeStagedTakeSceneID: UUID?
    @ObservationIgnored private var activeStagedTakeURL: URL?
    @ObservationIgnored private var activeStagedTakeID: UUID?
    @ObservationIgnored private var activeStagedTakeRelativeFilename: String?

    init(
        configuration: PromptSessionConfiguration,
        captureBridge: (any PromptCaptureControlling)? = nil,
        preRollCoordinator: PreRollCountdownCoordinator? = nil,
        multiTakeStore: MultiTakeSessionStore? = nil,
        clock: (@MainActor () -> TimeInterval)? = nil
    ) {
        self.configuration = configuration
        self.nowClock = clock ?? { ProcessInfo.processInfo.systemUptime }
        let resolvedPages = configuration.resolvedPages
        let initialIndex = max(0, min(configuration.initialPageIndex, max(0, resolvedPages.count - 1)))
        self.pageTitles = configuration.pageTitles
        self.currentPageIndex = initialIndex
        self.captureRigSettings = configuration.captureRigSettings
        let store = multiTakeStore ?? MultiTakeSessionStore()
        self.multiTakeStore = store

        let normalizedPages = resolvedPages.map { PromptInlineEditor.normalizeLineEndings($0) }
        self.sessionPages = normalizedPages
        let normalizedHooks = configuration.hookVariants.map { PromptInlineEditor.normalizeLineEndings($0) }
        self.sessionHookVariants = normalizedHooks

        // Build multi-take scenes when Record + Multi-Take is active.
        var builtMultiTake: MultiTakeSession?
        if configuration.sessionMode == .record && configuration.multiTakeEnabled {
            let scenes = RecordingSceneBuilder.buildScenes(
                pages: normalizedPages,
                displayMode: configuration.displayMode,
                targetWPM: configuration.targetWPM,
                defaultCardSeconds: configuration.talkingPointsDefaultCardSeconds
            )
            if !scenes.isEmpty {
                let session = MultiTakeSession(
                    scriptTitle: configuration.scriptTitle,
                    scenes: scenes
                )
                builtMultiTake = session
                store.sweepExpiredSessions(excludingSessionID: session.id)
                _ = store.saveSession(session)
            }
        }
        self.multiTakeSession = builtMultiTake

        // Build Hook Variant session plan when hooks exist (Teleprompter single-take flow).
        var builtHookPlan: HookVariantSessionPlan?
        if builtMultiTake == nil && configuration.displayMode != .talkingPoints {
            let candidate = HookVariantSessionPlan.build(
                hookVariants: normalizedHooks,
                activeHookVariantIndex: configuration.activeHookVariantIndex,
                pages: normalizedPages,
                pageTitles: configuration.pageTitles,
                filmAllHookVariants: configuration.filmAllHookVariants,
                initialBodyPageIndex: initialIndex
            )
            if candidate.hasHooks {
                builtHookPlan = candidate
            }
        }
        self.hookSessionPlan = builtHookPlan

        // Derive initial deck & active PromptScript.
        let initialDeck: TalkingPointsDeck
        let builtPrompt: PromptScript
        let initialTimelineSlot: Int
        let initialChapterTitle: String?
        let initialMarkerKind: TakeMarkerKind
        if let firstScene = builtMultiTake?.scenes.first {
            if configuration.displayMode == .talkingPoints {
                initialDeck = Self.buildSingleSceneTalkingPointsDeck(
                    for: firstScene,
                    targetWPM: configuration.targetWPM,
                    defaultCardSeconds: configuration.talkingPointsDefaultCardSeconds
                )
                builtPrompt = initialDeck.spokenPromptScript
            } else {
                initialDeck = TalkingPointsDeck(
                    cards: [],
                    totalTargetSeconds: 0,
                    hasStructuredBullets: false,
                    spokenPromptScript: PromptScript("")
                )
                builtPrompt = PromptScript(firstScene.rawText)
            }
            initialTimelineSlot = initialIndex
            initialChapterTitle = (initialIndex >= 0 && initialIndex < configuration.pageTitles.count)
                ? configuration.pageTitles[initialIndex]
                : nil
            initialMarkerKind = .chapter
        } else if configuration.displayMode == .talkingPoints {
            initialDeck = TalkingPointsParser.parse(
                pages: normalizedPages,
                targetWPM: configuration.targetWPM,
                defaultCardSeconds: configuration.talkingPointsDefaultCardSeconds
            )
            builtPrompt = initialDeck.spokenPromptScript
            initialTimelineSlot = initialIndex
            initialChapterTitle = (initialIndex >= 0 && initialIndex < configuration.pageTitles.count)
                ? configuration.pageTitles[initialIndex]
                : nil
            initialMarkerKind = .chapter
        } else if let hookPlan = builtHookPlan, let stage0 = hookPlan.stage(at: 0) {
            initialDeck = TalkingPointsDeck(
                cards: [],
                totalTargetSeconds: 0,
                hasStructuredBullets: false,
                spokenPromptScript: PromptScript("")
            )
            let stageText = stage0.resolveText(hookVariants: normalizedHooks, pages: normalizedPages)
            builtPrompt = PromptScript(stageText)
            if let bodyIdx = stage0.bodyPageIndex {
                self.currentPageIndex = bodyIdx
            }
            initialTimelineSlot = stage0.timelineSlot
            initialChapterTitle = stage0.markerLabel
            initialMarkerKind = stage0.markerKind
        } else {
            initialDeck = TalkingPointsDeck(
                cards: [],
                totalTargetSeconds: 0,
                hasStructuredBullets: false,
                spokenPromptScript: PromptScript("")
            )
            let initialPageText = normalizedPages.indices.contains(initialIndex)
                ? normalizedPages[initialIndex]
                : (normalizedPages.first ?? configuration.script)
            builtPrompt = PromptScript(initialPageText)
            initialTimelineSlot = initialIndex
            initialChapterTitle = (initialIndex >= 0 && initialIndex < configuration.pageTitles.count)
                ? configuration.pageTitles[initialIndex]
                : nil
            initialMarkerKind = .chapter
        }

        self.talkingPointsDeck = initialDeck
        self.prompt = builtPrompt
        self.pacingEngine = PacingCoachEngine(
            script: builtPrompt,
            targetWPM: configuration.targetWPM
        )
        self.timelineRecorder = TakeTimelineRecorder(
            script: builtPrompt,
            initialPageIndex: initialTimelineSlot,
            initialChapterTitle: initialChapterTitle,
            initialMarkerKind: initialMarkerKind
        )
        self.showsCamera = configuration.usesCamera
        let initialScrollSpeed = min(
            PromptScrollSpeedAdjustment.maximumSpeed,
            max(PromptScrollSpeedAdjustment.minimumSpeed, configuration.scrollSpeed)
        )
        self.scrollSpeed = initialScrollSpeed
        self.scrollSpeedAtGestureStart = initialScrollSpeed
        self.speechFollower = SpeechFollower()
        let liveCapture = CaptureController()
        self.captureController = liveCapture
        let activeBridge: any PromptCaptureControlling = captureBridge ?? liveCapture
        self.captureBridge = activeBridge
        self.preRollCoordinator = preRollCoordinator ?? PreRollCountdownCoordinator()
        activeBridge.connectSpeechFollower(speechFollower)
        refreshPhoneticHints()
        activeBridge.onInterrupted = { [weak self] in
            self?.handleCaptureInterrupted()
        }
        activeBridge.stagedTakeHandler = { [weak self] url, duration in
            self?.handleStagedTakeCompleted(url: url, duration: duration)
        }
        activeBridge.stagedTakeFailureHandler = { [weak self] url, message in
            self?.handleStagedTakeFailed(url: url, message: message)
        }
    }

    var pageCount: Int { pages.count }

    var hasPreviousPage: Bool {
        if let plan = hookSessionPlan {
            return currentStageIndex > 0 && !plan.stages.isEmpty
        }
        return currentPageIndex > 0
    }

    var hasNextPage: Bool {
        if let plan = hookSessionPlan {
            return currentStageIndex + 1 < plan.stages.count
        }
        return currentPageIndex + 1 < pages.count
    }

    func titleForPage(at index: Int) -> String? {
        guard index >= 0, index < pageTitles.count else { return nil }
        let trimmed = pageTitles[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var currentPageTitle: String? {
        titleForPage(at: currentPageIndex)
    }

    var nextPageTitle: String? {
        if let plan = hookSessionPlan, let nextStage = plan.stage(at: currentStageIndex + 1) {
            return nextStage.markerLabel
        }
        guard hasNextPage else { return nil }
        return titleForPage(at: currentPageIndex + 1)
    }

    var takeSummary: TakeSummary {
        pacingEngine.makeSummary(at: nowClock())
    }

    var hasRecordedTimeline: Bool {
        timelineRecorder.hasRecordedContent
    }

    func makeTakeRecord() -> TakeTranscriptRecord {
        timelineRecorder.makeRecord(
            at: nowClock(),
            scriptTitle: activeScene?.title ?? configuration.scriptTitle,
            targetWPM: configuration.targetWPM,
            scriptID: configuration.scriptID,
            localeIdentifier: configuration.speechLocaleIdentifier
        )
    }

    var effectiveCharacterCount: Int {
        switch activeFollowMode {
        case .wordTracking:
            speechFollower.recognizedCharacterCount
        case .classic, .voiceActivated:
            prompt.characterOffset(forWordProgress: timerWordProgress)
        }
    }

    /// The fractional word position used by the two timer-driven modes.
    /// Keeping this value fractional is important: a character offset only
    /// changes in integer steps and cannot drive a genuinely smooth scroll.
    var continuousWordProgress: Double? {
        guard !isTalkingPoints else { return nil }
        switch activeFollowMode {
        case .classic, .voiceActivated:
            return timerWordProgress
        case .wordTracking:
            return nil
        }
    }

    var progress: Double {
        if isTalkingPoints {
            let count = talkingPointsDeck.cards.count
            guard count > 0 else { return 0 }
            return min(1, Double(activeCardIndex + 1) / Double(count))
        }
        guard prompt.characterCount > 0 else { return 0 }
        return min(1, Double(effectiveCharacterCount) / Double(prompt.characterCount))
    }

    private var isCurrentStageTextComplete: Bool {
        guard !isTalkingPoints else { return false }
        return prompt.characterCount > 0 && effectiveCharacterCount >= prompt.characterCount
    }

    var isFinished: Bool {
        guard isCurrentStageTextComplete else { return false }
        if let plan = hookSessionPlan {
            return currentStageIndex >= plan.stages.count - 1
        }
        return true
    }

    var canRecord: Bool {
        let singleTakeReady = isMultiTakeActive
            || (captureBridge.isPhotosAccessReady && !captureBridge.canRetrySave)
        return isPrepared
            && captureBridge.recordingState == .idle
            && captureBridge.isCameraAvailable
            && captureBridge.isAudioAvailable
            && singleTakeReady
            && !captureBridge.isSwitchingCamera
            && !captureBridge.isConfiguringFormat
            && !captureBridge.isPausedForReview
            && !captureBridge.isInterrupted
            && !isLaunchingRecording
            && !isInlineEditing
            && !isReviewingMultiTake
            && canStartPrompt
    }

    var canSwitchCamera: Bool {
        showsCamera
            && captureBridge.isCameraAvailable
            && !captureBridge.isRecording
            && !captureBridge.isSaving
            && !captureBridge.isSwitchingCamera
            && !captureBridge.isConfiguringFormat
            && !captureBridge.isPausedForReview
            && !isPreRollActive
            && !isLaunchingRecording
            && !isInlineEditing
            && !isReviewingMultiTake
    }

    var canEditInline: Bool {
        isPrepared
            && !isPreRollActive
            && !isLaunchingRecording
            && !captureBridge.isRecording
            && !captureBridge.isSaving
            && !isInlineEditing
            && !isReviewingMultiTake
            && !isShutDown
    }

    var canSwitchScene: Bool {
        isMultiTakeActive
            && !isPreRollActive
            && !isLaunchingRecording
            && !captureBridge.isRecording
            && !captureBridge.isSaving
            && !isInlineEditing
            && !isReviewingMultiTake
    }

    var canStartPrompt: Bool {
        if isUsingClassicFallback {
            return !isShutDown
        }
        return isPrepared
            && (activeFollowMode != .wordTracking || isSpeechReady)
            && (!configuration.requiresAudioCapture || captureBridge.isAudioAvailable)
    }

    var canAdjustScrollSpeed: Bool {
        !isTalkingPoints
            && (activeFollowMode == .classic || activeFollowMode == .voiceActivated)
    }

    var errorMessage: String? {
        let captureError: String? = (isUsingClassicFallback && configuration.sessionMode == .read)
            ? nil
            : captureBridge.errorMessage
        let speechError = isUsingClassicFallback ? nil : speechFollower.errorMessage
        return captureError ?? speechError ?? multiTakeStore.lastPersistenceError
    }

    /// Switches the active session to Classic Auto-Scroll when microphone or speech recognition
    /// is unavailable, preserving the creator's current reading position without dismissing the session.
    func switchToClassicFallback() {
        guard !isShutDown else { return }
        let preservedOffset = effectiveCharacterCount
        timerWordProgress = prompt.wordProgress(forCharacterOffset: preservedOffset)
        speechFollower.stop(resetProgress: false)
        speechFollower.clearError()
        isUsingClassicFallback = true
        isPrepared = true
        if progressTimer == nil {
            startProgressTimer()
        }
        let shouldAutoStart = configuration.sessionMode == .read || captureBridge.isRecording
        if shouldAutoStart && !isPromptRunning && !isFinished && !isPreRollActive && !isInlineEditing {
            startPrompt()
        }
    }

    var statusText: String {
        if isInlineEditing { return "Editing script" }
        if isReviewingMultiTake { return "Reviewing takes" }
        if captureBridge.isSaving { return "Saving to Photos…" }
        if captureBridge.recordingState == .starting || isLaunchingRecording { return "Preparing recording…" }
        if captureBridge.recordingState == .stopping { return "Finishing recording…" }
        if captureBridge.isActivelyRecording {
            return Self.durationString(captureBridge.elapsedRecordingTime)
        }
        if !isPrepared { return preparationMessage }
        if isPreRollActive { return "Starting in \(preRollRemaining)…" }
        if isFinished { return "Script complete" }
        if !isPromptRunning {
            if configuration.sessionMode == .record {
                if !isMultiTakeActive && captureBridge.canRetrySave {
                    return "Recording pending"
                }
                if isMultiTakeActive, let session = multiTakeSession {
                    return canRecord
                        ? "Scene \(activeSceneIndex + 1)/\(session.scenes.count)"
                        : "Recording unavailable"
                }
                return canRecord ? "Ready to record" : "Recording unavailable"
            }
            return "Paused"
        }
        if isTalkingPoints {
            let count = max(1, talkingPointsDeck.cards.count)
            return "Card \(min(activeCardIndex + 1, count)) of \(count)"
        }
        switch activeFollowMode {
        case .classic:
            return isUsingClassicFallback ? "Classic Auto-Scroll" : "Auto-scrolling"
        case .voiceActivated:
            return speechFollower.isSpeaking ? "Following your voice" : "Waiting for your voice"
        case .wordTracking:
            return speechFollower.isStarting ? "Starting speech recognition…" : "Following your words"
        }
    }

    private var resolvedSpeechAliases: [String: [String]] {
        configuration.pronunciationDictionary.asrAliasMap(
            for: configuration.scriptID,
            localeIdentifier: configuration.speechLocaleIdentifier
        )
    }

    private func resolvedContextualTerms(for script: PromptScript) -> [String] {
        configuration.pronunciationDictionary.contextualStrings(
            for: script,
            scriptID: configuration.scriptID,
            localeIdentifier: configuration.speechLocaleIdentifier,
            limit: 50
        )
    }

    private func refreshPhoneticHints() {
        let resolved = configuration.pronunciationDictionary.phoneticHints(
            for: prompt,
            scriptID: configuration.scriptID,
            localeIdentifier: configuration.speechLocaleIdentifier
        )
        if resolved != phoneticHints {
            phoneticHints = resolved
            phoneticHintsRevision &+= 1
            if phoneticHintsRevision == 0 {
                phoneticHintsRevision = 1
            }
        }
    }

    func prepare() async {
        guard !isPrepared, !isShutDown else { return }
        preparationMessage = "Preparing speech…"
        let speechReady = await speechFollower.prepare(
            source: prompt,
            mode: configuration.followMode,
            localeIdentifier: configuration.speechLocaleIdentifier,
            fallbackGlobalLocale: configuration.fallbackSpeechLocaleIdentifier,
            smartRetakeEnabled: !isTalkingPoints,
            speechAliases: resolvedSpeechAliases,
            contextualTerms: resolvedContextualTerms(for: prompt)
        )

        preparationMessage = showsCamera ? "Preparing camera…" : "Preparing microphone…"
        let captureReady = await captureBridge.prepare(
            cameraEnabled: showsCamera,
            audioEnabled: configuration.requiresAudioCapture,
            audioAnalysisEnabled: configuration.audioAnalysisEnabled,
            audioMeteringEnabled: configuration.audioMeteringEnabled,
            cameraRequired: configuration.sessionMode == .record,
            preferredResolution: captureRigSettings.resolution,
            preferredFrameRate: captureRigSettings.frameRate,
            preferredAudioInputUID: captureRigSettings.preferredAudioInputUID
        )
        // Multi-take stages clips privately in Application Support; defer Photos permission until export!
        if configuration.sessionMode == .record, !isMultiTakeActive, captureReady {
            preparationMessage = "Preparing Photos…"
            _ = await captureBridge.preparePhotosAccessForRecording()
        }
        guard !Task.isCancelled, !isShutDown else { return }
        isSpeechReady = speechReady
        isPrepared = true
        hardwareBridge.onAction = { [weak self] action in
            self?.handleHardwareAction(action)
        }
        hardwareBridge.start()
        startProgressTimer()

        guard configuration.sessionMode == .read else {
            isPromptRunning = false
            return
        }

        if canStartPrompt && (prompt.characterCount > 0 || (isTalkingPoints && !talkingPointsDeck.cards.isEmpty)) {
            beginReadTakeWithOptionalPreRoll()
        } else {
            isPromptRunning = false
        }
    }

    func skipPreRoll() {
        guard isPreRollActive, !isShutDown else { return }
        preRollCoordinator.skip()
    }

    func cancelPreRoll() {
        preRollCoordinator.cancel()
        preRollState = .idle
        isHookResetCueActive = false
        hookResetCueHeadline = nil
        wasRunningBeforeHookResetCue = false
    }

    /// Cancels an initial pre-roll cleanly, or stops an active recording if the user taps Cancel
    /// during a mid-take 2-second inter-hook reset cue so the camera never keeps rolling paused.
    func cancelPreRollOrStopRecording() {
        if isHookResetCueActive && captureBridge.isRecording {
            cancelPreRoll()
            captureBridge.stopRecording()
            pausePrompt()
            return
        }
        cancelPreRoll()
    }

    func restartScriptToTop() {
        guard !isPreRollActive, !isLaunchingRecording, !captureBridge.isRecording, !isInlineEditing else { return }
        resetTakePositionToTop(resetPacingAndTimeline: true)
    }

    func toggleReadPause() {
        guard !isShutDown, !isInlineEditing, !isReviewingMultiTake else { return }
        if isPreRollActive {
            skipPreRoll()
            return
        }
        if isPromptRunning {
            pausePrompt()
        } else {
            let atVeryBeginning = isTalkingPoints
                ? (effectiveCharacterCount == 0 && activeCardIndex == 0 && cardElapsedSeconds == 0)
                : (effectiveCharacterCount == 0 && currentStageIndex == 0)
            if atVeryBeginning && configuration.preRollDuration.isEnabled {
                beginReadTakeWithOptionalPreRoll()
            } else {
                startPrompt()
            }
        }
    }

    func goToPage(_ index: Int) {
        guard !isPreRollActive,
              !isLaunchingRecording,
              !isInlineEditing,
              !isMultiTakeActive,
              !isTalkingPoints,
              pages.indices.contains(index) else { return }
        if let plan = hookSessionPlan {
            guard let targetStage = plan.stageIndex(forBodyPageIndex: index),
                  targetStage != currentStageIndex else { return }
            transitionToStage(
                targetStage,
                at: nowClock(),
                autoResumeIfRunning: isPromptRunning || captureBridge.isRecording || (configuration.sessionMode == .read && canStartPrompt)
            )
            return
        }
        guard index != currentPageIndex else { return }
        cancelPreRoll()
        let now = nowClock()
        let nextPrompt = PromptScript(pages[index])
        currentPageIndex = index
        prompt = nextPrompt
        timerWordProgress = 0
        lastPacedCharacterOffset = 0
        pacingEngine = PacingCoachEngine(
            script: nextPrompt,
            targetWPM: configuration.targetWPM
        )
        timelineRecorder.switchPage(
            to: nextPrompt,
            pageIndex: index,
            chapterTitle: currentPageTitle,
            at: now
        )
        speechFollower.updateSource(
            nextPrompt,
            contextualTerms: resolvedContextualTerms(for: nextPrompt)
        )
        lastTickTime = now
        if !isPromptRunning && (captureBridge.isRecording || (configuration.sessionMode == .read && canStartPrompt)) {
            startPrompt()
        }
    }

    func goToNextPage() {
        if isHookResetCueActive {
            skipPreRoll()
            return
        }
        guard !isPreRollActive, hasNextPage else { return }
        if hookSessionPlan != nil {
            transitionToStage(
                currentStageIndex + 1,
                at: nowClock(),
                autoResumeIfRunning: isPromptRunning || captureBridge.isRecording || (configuration.sessionMode == .read && canStartPrompt)
            )
            return
        }
        goToPage(currentPageIndex + 1)
    }

    func goToPreviousPage() {
        guard !isPreRollActive, hasPreviousPage else { return }
        if hookSessionPlan != nil {
            transitionToStage(
                currentStageIndex - 1,
                at: nowClock(),
                autoResumeIfRunning: isPromptRunning || captureBridge.isRecording || (configuration.sessionMode == .read && canStartPrompt)
            )
            return
        }
        goToPage(currentPageIndex - 1)
    }

    func toggleRecording() async {
        guard configuration.sessionMode == .record, !isShutDown, !isInlineEditing, !isReviewingMultiTake else { return }

        // 1. Tap while recording stops cleanly (including during a mid-take inter-hook reset cue).
        if captureBridge.isRecording {
            cancelPreRoll()
            captureBridge.stopRecording()
            pausePrompt()
            return
        }

        // 2. Tap during pre-recording countdown cancels cleanly without starting a recording.
        if isPreRollActive {
            cancelPreRoll()
            return
        }

        // 3. Guard against duplicate launches, unavailable capture, or active interruption.
        guard !isLaunchingRecording, canRecord, !captureBridge.isInterrupted else { return }

        // 4. Multi-take ergonomics: auto-rewind completed scripts or fresh scene takes before pre-roll begins.
        if isFinished || isMultiTakeActive {
            resetTakePositionToTop(resetPacingAndTimeline: true)
        }

        // 5. Run optional pre-roll before launching AVCaptureMovieFileOutput recording.
        guard configuration.preRollDuration.isEnabled else {
            await launchRecordingTake()
            return
        }

        isUserScrolling = false
        audioCuePlayer.prepareHaptics(audioEnabled: configuration.preRollAudioCueEnabled)
        preRollCoordinator.start(
            duration: configuration.preRollDuration,
            initialRevealDelay: .zero,
            onStateChange: { [weak self] state in
                self?.preRollState = state
            },
            onTick: { [weak self] remaining in
                guard let self else { return }
                self.audioCuePlayer.playBeat(
                    remaining: remaining,
                    audioEnabled: self.configuration.preRollAudioCueEnabled
                )
            },
            onComplete: { [weak self] didCountDown in
                guard let self else { return }
                if didCountDown {
                    self.audioCuePlayer.playGoHaptic()
                }
                guard !self.isShutDown, !self.captureBridge.isInterrupted, !self.isInlineEditing else { return }
                self.launchRecordingTask?.cancel()
                self.launchRecordingTask = Task { @MainActor [weak self] in
                    await self?.launchRecordingTake()
                }
            }
        )
    }

    // MARK: - Pillar 1: Mid-Take Inline Quick Edit

    @discardableResult
    func beginInlineEdit() -> PromptInlineEditContext? {
        guard canEditInline else { return nil }
        wasRunningBeforeInlineEdit = isPromptRunning
        if isPromptRunning {
            pausePrompt()
        }
        inlineEditError = nil

        if isMultiTakeActive, let scene = activeScene {
            inlineEditTargetPageIndex = scene.sourcePageIndex
            inlineEditSceneID = scene.id
            let normalizedScene = PromptInlineEditor.normalizeLineEndings(scene.rawText)
            inlineEditSourceRawText = normalizedScene

            let ctx: PromptInlineEditContext?
            if isTalkingPoints {
                ctx = PromptInlineEditor.extractContext(
                    from: normalizedScene,
                    at: effectiveCharacterCount,
                    scope: .talkingPointCard(index: 0),
                    talkingPointsDeck: talkingPointsDeck
                ) ?? PromptInlineEditContext(
                    rawSegmentStartOffset: 0,
                    rawSegmentEndOffset: normalizedScene.count,
                    segmentText: normalizedScene,
                    leadingContextPreview: "",
                    trailingContextPreview: "",
                    segmentStartPromptOffset: 0,
                    originalPromptOffset: effectiveCharacterCount,
                    scope: .talkingPointCard(index: 0)
                )
            } else {
                ctx = PromptInlineEditor.extractContext(
                    from: normalizedScene,
                    at: effectiveCharacterCount,
                    scope: .sentence,
                    talkingPointsDeck: nil
                )
            }
            guard let ctx else { return nil }
            inlineEditContext = ctx
            isInlineEditing = true
            return ctx
        }

        inlineEditSceneID = nil
        if isTalkingPoints, let card = activeCard, sessionPages.indices.contains(card.sourcePageIndex) {
            inlineEditTargetPageIndex = card.sourcePageIndex
            let pageRaw = PromptInlineEditor.normalizeLineEndings(sessionPages[card.sourcePageIndex])
            inlineEditSourceRawText = pageRaw
            let ctx = PromptInlineEditor.extractContext(
                from: pageRaw,
                at: effectiveCharacterCount,
                scope: .talkingPointCard(index: activeCardIndex),
                talkingPointsDeck: talkingPointsDeck
            )
            guard let ctx else { return nil }
            inlineEditContext = ctx
            isInlineEditing = true
            return ctx
        }

        if let plan = hookSessionPlan,
           case .hookVariant(let hookIdx) = plan.inlineEditTarget(at: currentStageIndex),
           sessionHookVariants.indices.contains(hookIdx) {
            inlineEditTargetHookVariantIndex = hookIdx
            inlineEditSceneID = nil
            let hookRaw = PromptInlineEditor.normalizeLineEndings(sessionHookVariants[hookIdx])
            inlineEditSourceRawText = hookRaw
            guard let ctx = PromptInlineEditor.extractContext(
                from: hookRaw,
                at: effectiveCharacterCount,
                scope: .sentence,
                talkingPointsDeck: nil
            ) else {
                inlineEditTargetHookVariantIndex = nil
                return nil
            }
            inlineEditContext = ctx
            isInlineEditing = true
            return ctx
        }

        inlineEditTargetHookVariantIndex = nil
        let targetPageIdx = max(0, min(currentPageIndex, max(0, sessionPages.count - 1)))
        inlineEditTargetPageIndex = targetPageIdx
        let pageRaw = PromptInlineEditor.normalizeLineEndings(
            sessionPages.indices.contains(targetPageIdx) ? sessionPages[targetPageIdx] : ""
        )
        inlineEditSourceRawText = pageRaw
        guard let ctx = PromptInlineEditor.extractContext(
            from: pageRaw,
            at: effectiveCharacterCount,
            scope: .sentence,
            talkingPointsDeck: nil
        ) else {
            return nil
        }
        inlineEditContext = ctx
        isInlineEditing = true
        return ctx
    }

    @discardableResult
    func commitInlineEdit(editedText: String, resumeAfterSave: Bool) -> Bool {
        guard isInlineEditing, let ctx = inlineEditContext else { return false }
        let trimmed = editedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            inlineEditError = "Line cannot be empty."
            return false
        }

        let editResult: PromptInlineEditResult
        do {
            editResult = try PromptInlineEditor.apply(
                editedSegment: editedText,
                to: inlineEditSourceRawText,
                context: ctx
            )
        } catch PromptInlineEditError.emptyScriptNotAllowed {
            inlineEditError = "Script cannot be empty."
            return false
        } catch {
            inlineEditError = "Could not apply edit to this section."
            return false
        }
        let now = nowClock()

        if let hookIdx = inlineEditTargetHookVariantIndex,
           sessionHookVariants.indices.contains(hookIdx) {
            let originalHookText = sessionHookVariants[hookIdx]
            sessionHookVariants[hookIdx] = editResult.updatedRawText
            prompt = editResult.updatedPromptScript
            let targetOffset = max(0, min(editResult.preservedPromptOffset, prompt.characterCount))
            applyPostEditTrackingState(targetOffset: targetOffset, at: now)
            onHookVariantDidUpdate?(configuration.scriptID, hookIdx, originalHookText, editResult.updatedRawText)
            onHookVariantsDidUpdate?(sessionHookVariants, configuration.scriptID)
            inlineEditTargetHookVariantIndex = nil
        } else if isMultiTakeActive,
           var session = multiTakeSession,
           let sceneID = inlineEditSceneID,
           let sceneIdx = session.scenes.firstIndex(where: { $0.id == sceneID }) {
            let oldScene = session.scenes[sceneIdx]
            let updatedSceneRaw = editResult.updatedRawText
            let pageIdx = oldScene.sourcePageIndex

            // Splice the edited scene back into its exact provenance range in sessionPages[pageIdx].
            if sessionPages.indices.contains(pageIdx) {
                let normalizedPage = PromptInlineEditor.normalizeLineEndings(sessionPages[pageIdx])
                let sOffset = max(0, min(oldScene.sourceRangeInPage.lowerBound, normalizedPage.count))
                let eOffset = max(sOffset, min(oldScene.sourceRangeInPage.upperBound, normalizedPage.count))
                let sIdx = normalizedPage.index(normalizedPage.startIndex, offsetBy: sOffset)
                let eIdx = normalizedPage.index(normalizedPage.startIndex, offsetBy: eOffset)
                var updatedPage = normalizedPage
                updatedPage.replaceSubrange(sIdx..<eIdx, with: updatedSceneRaw)
                sessionPages[pageIdx] = updatedPage

                let delta = updatedSceneRaw.count - (eOffset - sOffset)
                let newRange = sOffset..<(sOffset + updatedSceneRaw.count)
                let updatedSpoken: String
                let updatedTitle: String
                if isTalkingPoints {
                    let rebuiltDeck = Self.buildSingleSceneTalkingPointsDeck(
                        for: RecordingScene(
                            id: oldScene.id,
                            index: oldScene.index,
                            title: oldScene.title,
                            rawText: updatedSceneRaw,
                            spokenText: oldScene.spokenText,
                            targetDurationSeconds: oldScene.targetDurationSeconds,
                            sourcePageIndex: pageIdx,
                            sourceRangeInPage: newRange
                        ),
                        targetWPM: configuration.targetWPM,
                        defaultCardSeconds: configuration.talkingPointsDefaultCardSeconds
                    )
                    talkingPointsDeck = rebuiltDeck
                    prompt = rebuiltDeck.spokenPromptScript
                    updatedSpoken = rebuiltDeck.spokenPromptScript.text
                    let rebuiltHeadline = rebuiltDeck.cards.first?.headline.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    updatedTitle = rebuiltHeadline.isEmpty ? oldScene.title : String(rebuiltHeadline.prefix(64))
                } else {
                    prompt = editResult.updatedPromptScript
                    updatedSpoken = TalkingPointsParser.sanitizeForSpeech(updatedSceneRaw)
                    updatedTitle = oldScene.title
                }

                let updatedScene = RecordingScene(
                    id: oldScene.id,
                    index: oldScene.index,
                    title: updatedTitle,
                    rawText: updatedSceneRaw,
                    spokenText: updatedSpoken.isEmpty ? prompt.text : updatedSpoken,
                    targetDurationSeconds: isTalkingPoints ? talkingPointsDeck.cards.first?.targetDurationSeconds : oldScene.targetDurationSeconds,
                    sourcePageIndex: pageIdx,
                    sourceRangeInPage: newRange
                )
                session.scenes[sceneIdx] = updatedScene

                // Shift subsequent scenes on the same page by delta so their provenance stays exact.
                if delta != 0 {
                    for nextIdx in (sceneIdx + 1)..<session.scenes.count {
                        let s = session.scenes[nextIdx]
                        guard s.sourcePageIndex == pageIdx else { continue }
                        let shiftedStart = max(0, s.sourceRangeInPage.lowerBound + delta)
                        let shiftedEnd = max(shiftedStart, s.sourceRangeInPage.upperBound + delta)
                        session.scenes[nextIdx] = RecordingScene(
                            id: s.id,
                            index: s.index,
                            title: s.title,
                            rawText: s.rawText,
                            spokenText: s.spokenText,
                            targetDurationSeconds: s.targetDurationSeconds,
                            sourcePageIndex: s.sourcePageIndex,
                            sourceRangeInPage: shiftedStart..<shiftedEnd
                        )
                    }
                }
                multiTakeSession = session
                _ = multiTakeStore.saveSession(session)
            }

            let targetOffset = isTalkingPoints
                ? 0
                : max(0, min(editResult.preservedPromptOffset, prompt.characterCount))
            applyPostEditTrackingState(targetOffset: targetOffset, at: now)
            onPagesDidUpdate?(sessionPages, configuration.scriptID)
        } else if isTalkingPoints {
            if sessionPages.indices.contains(inlineEditTargetPageIndex) {
                sessionPages[inlineEditTargetPageIndex] = editResult.updatedRawText
            }
            let rebuiltDeck = TalkingPointsParser.parse(
                pages: sessionPages,
                targetWPM: configuration.targetWPM,
                defaultCardSeconds: configuration.talkingPointsDefaultCardSeconds
            )
            talkingPointsDeck = rebuiltDeck
            if !rebuiltDeck.cards.isEmpty {
                activeCardIndex = max(0, min(activeCardIndex, rebuiltDeck.cards.count - 1))
            } else {
                activeCardIndex = 0
            }
            prompt = rebuiltDeck.spokenPromptScript
            let targetOffset = rebuiltDeck.cards.indices.contains(activeCardIndex)
                ? rebuiltDeck.cards[activeCardIndex].promptCharacterRange.lowerBound
                : 0
            applyPostEditTrackingState(targetOffset: targetOffset, at: now)
            onPagesDidUpdate?(sessionPages, configuration.scriptID)
        } else {
            if sessionPages.indices.contains(inlineEditTargetPageIndex) {
                sessionPages[inlineEditTargetPageIndex] = editResult.updatedRawText
            }
            prompt = editResult.updatedPromptScript
            let targetOffset = max(0, min(editResult.preservedPromptOffset, prompt.characterCount))
            applyPostEditTrackingState(targetOffset: targetOffset, at: now)
            onPagesDidUpdate?(sessionPages, configuration.scriptID)
        }

        isInlineEditing = false
        inlineEditContext = nil
        inlineEditError = nil

        if resumeAfterSave && (configuration.sessionMode == .read || wasRunningBeforeInlineEdit) {
            startPrompt()
        }
        return true
    }

    func cancelInlineEdit() {
        guard isInlineEditing else { return }
        // Cancel always leaves the prompter paused so the creator is never surprised.
        isInlineEditing = false
        inlineEditContext = nil
        inlineEditError = nil
        inlineEditTargetHookVariantIndex = nil
    }

    private func applyPostEditTrackingState(targetOffset: Int, at timestamp: TimeInterval) {
        speechFollower.updateSource(
            prompt,
            preservingCharacterCount: targetOffset,
            smartRetakeEnabled: !isTalkingPoints,
            contextualTerms: resolvedContextualTerms(for: prompt)
        )
        timerWordProgress = prompt.wordProgress(forCharacterOffset: targetOffset)
        lastPacedCharacterOffset = targetOffset
        pacingEngine.updateScript(prompt, preservingCharacterOffset: targetOffset, at: timestamp)
        timelineRecorder.updateScript(prompt, preservingCharacterOffset: targetOffset, at: timestamp)
    }

    // MARK: - Pillar 2: Talking Points Card Navigation

    func advanceCard() {
        guard isTalkingPoints, !isPreRollActive, !isInlineEditing else { return }
        if isMultiTakeActive {
            selectScene(at: activeSceneIndex + 1)
            return
        }
        guard activeCardIndex + 1 < talkingPointsDeck.cards.count else { return }
        selectCard(at: activeCardIndex + 1)
    }

    func rewindCard() {
        guard isTalkingPoints, !isPreRollActive, !isInlineEditing else { return }
        if isMultiTakeActive {
            selectScene(at: activeSceneIndex - 1)
            return
        }
        guard activeCardIndex > 0 else {
            cardElapsedSeconds = 0
            if let card = activeCard {
                speechFollower.jump(to: card.promptCharacterRange.lowerBound, forceRestart: true)
            }
            return
        }
        selectCard(at: activeCardIndex - 1)
    }

    func restartOrPreviousCard() {
        guard isTalkingPoints, !isPreRollActive, !isInlineEditing else { return }
        if cardElapsedSeconds > 3.0 {
            cardElapsedSeconds = 0
            if let card = activeCard {
                let startOffset = card.promptCharacterRange.lowerBound
                speechFollower.jump(to: startOffset, forceRestart: true)
                lastPacedCharacterOffset = startOffset
            }
        } else {
            rewindCard()
        }
    }

    func selectCard(at index: Int) {
        guard isTalkingPoints,
              talkingPointsDeck.cards.indices.contains(index) else { return }
        activeCardIndex = index
        cardElapsedSeconds = 0
        let startOffset = talkingPointsDeck.cards[index].promptCharacterRange.lowerBound
        speechFollower.jump(to: startOffset, forceRestart: true)
        timerWordProgress = prompt.wordProgress(forCharacterOffset: startOffset)
        lastPacedCharacterOffset = startOffset
    }

    // MARK: - Pillar 3: Multi-Take Scene Selection, Keeper Management & Review

    func selectScene(at index: Int) {
        guard canSwitchScene,
              let session = multiTakeSession,
              session.scenes.indices.contains(index) else { return }
        guard index != activeSceneIndex else { return }
        activeSceneIndex = index
        let scene = session.scenes[index]
        if isTalkingPoints {
            talkingPointsDeck = Self.buildSingleSceneTalkingPointsDeck(
                for: scene,
                targetWPM: configuration.targetWPM,
                defaultCardSeconds: configuration.talkingPointsDefaultCardSeconds
            )
            activeCardIndex = 0
            cardElapsedSeconds = 0
            prompt = talkingPointsDeck.spokenPromptScript
        } else {
            prompt = PromptScript(scene.rawText)
        }
        timerWordProgress = 0
        lastPacedCharacterOffset = 0
        speechFollower.updateSource(
            prompt,
            preservingCharacterCount: 0,
            smartRetakeEnabled: !isTalkingPoints,
            contextualTerms: resolvedContextualTerms(for: prompt)
        )
        pacingEngine.reset(script: prompt, targetWPM: configuration.targetWPM)
        timelineRecorder.reset(script: prompt)
        paceSnapshot = nil
    }

    private static func buildSingleSceneTalkingPointsDeck(
        for scene: RecordingScene,
        targetWPM: Int,
        defaultCardSeconds: Int
    ) -> TalkingPointsDeck {
        let parsed = TalkingPointsParser.parse(
            scene.rawText,
            targetWPM: targetWPM,
            defaultCardSeconds: defaultCardSeconds
        )
        guard let budgeted = scene.targetDurationSeconds,
              budgeted > 0,
              parsed.cards.count == 1,
              parsed.cards[0].explicitDurationSeconds == nil else {
            return parsed
        }
        let c = parsed.cards[0]
        let adjustedCard = TalkingPointCard(
            id: c.id,
            index: c.index,
            sourcePageIndex: c.sourcePageIndex,
            sectionTitle: c.sectionTitle,
            headline: c.headline,
            subBullets: c.subBullets,
            stageCues: c.stageCues,
            explicitDurationSeconds: c.explicitDurationSeconds,
            targetDurationSeconds: budgeted,
            spokenWordCount: c.spokenWordCount,
            rawSourceStartOffset: c.rawSourceStartOffset,
            rawSourceEndOffset: c.rawSourceEndOffset,
            promptCharacterRange: c.promptCharacterRange,
            completionCharacterOffset: c.completionCharacterOffset,
            isFallbackProse: c.isFallbackProse,
            spokenText: c.spokenText
        )
        return TalkingPointsDeck(
            cards: [adjustedCard],
            totalTargetSeconds: budgeted,
            hasStructuredBullets: parsed.hasStructuredBullets,
            spokenPromptScript: parsed.spokenPromptScript
        )
    }

    func selectKeeperTake(sceneID: UUID, takeID: UUID) {
        guard var session = multiTakeSession,
              var takes = session.takesBySceneID[sceneID],
              takes.contains(where: { $0.id == takeID }) else { return }
        for idx in takes.indices {
            takes[idx].isKeeper = (takes[idx].id == takeID)
        }
        session.takesBySceneID[sceneID] = takes
        multiTakeSession = session
        _ = multiTakeStore.saveSession(session)
    }

    func deleteTake(sceneID: UUID, takeID: UUID) {
        guard var session = multiTakeSession else { return }
        if multiTakeStore.deleteTake(in: &session, sceneID: sceneID, takeID: takeID) {
            multiTakeSession = session
        }
    }

    func beginMultiTakeReview() {
        guard isMultiTakeActive,
              !captureBridge.isRecording,
              !captureBridge.isSaving,
              !isPreRollActive,
              !isLaunchingRecording else { return }
        if isPromptRunning {
            pausePrompt()
        }
        isReviewingMultiTake = true
        captureBridge.pauseSessionForReview()
    }

    func endMultiTakeReview() {
        guard isReviewingMultiTake else { return }
        isReviewingMultiTake = false
        captureBridge.resumeSessionAfterReview()
    }

    func handleSceneDidBecomeActive() {
        captureBridge.handleSceneDidBecomeActiveIfPendingReviewResume()
    }

    private func handleStagedTakeCompleted(url: URL, duration: TimeInterval) {
        defer {
            activeStagedTakeSceneID = nil
            activeStagedTakeURL = nil
            activeStagedTakeID = nil
            activeStagedTakeRelativeFilename = nil
        }
        guard var session = multiTakeSession,
              let sceneID = activeStagedTakeSceneID,
              let takeID = activeStagedTakeID,
              let relativeFilename = activeStagedTakeRelativeFilename,
              activeStagedTakeURL?.standardizedFileURL == url.standardizedFileURL else {
            return
        }

        let record: TakeTranscriptRecord? = timelineRecorder.hasRecordedContent ? makeTakeRecord() : nil
        var existing = session.takesBySceneID[sceneID] ?? []
        let nextNumber = (existing.map(\.takeNumber).max() ?? 0) + 1
        for idx in existing.indices {
            existing[idx].isKeeper = false
        }
        if let newTake = try? RecordedSceneTake(
            id: takeID,
            sceneID: sceneID,
            takeNumber: nextNumber,
            relativeFilename: relativeFilename,
            recordedAt: Date(),
            durationSeconds: duration,
            transcriptRecord: record,
            isKeeper: true
        ) {
            existing.append(newTake)
            session.takesBySceneID[sceneID] = existing
            multiTakeSession = session
            _ = multiTakeStore.saveSession(session)
            multiTakeStore.sweepOrphanedTakes(in: session.id, activeRecordingURL: nil)
        }
        if isPromptRunning {
            pausePrompt()
        }
    }

    private func handleStagedTakeFailed(url: URL, message: String?) {
        _ = message
        if activeStagedTakeURL?.standardizedFileURL == url.standardizedFileURL {
            activeStagedTakeSceneID = nil
            activeStagedTakeURL = nil
            activeStagedTakeID = nil
            activeStagedTakeRelativeFilename = nil
        }
        if isPromptRunning {
            pausePrompt()
        }
    }

    func retrySaving() async {
        await captureBridge.retrySaving()
    }

    func discardPendingRecording() {
        captureBridge.discardPendingRecording()
    }

    func switchCamera() {
        guard canSwitchCamera else { return }
        captureBridge.switchCamera()
    }

    func toggleCameraVisibility() async {
        guard configuration.sessionMode == .read,
              !captureBridge.isRecording,
              !isPreRollActive,
              !isLaunchingRecording,
              !isInlineEditing else { return }
        showsCamera.toggle()
        _ = await captureBridge.prepare(
            cameraEnabled: showsCamera,
            audioEnabled: configuration.requiresAudioCapture,
            audioAnalysisEnabled: configuration.audioAnalysisEnabled,
            audioMeteringEnabled: configuration.audioMeteringEnabled,
            cameraRequired: false,
            preferredResolution: captureRigSettings.resolution,
            preferredFrameRate: captureRigSettings.frameRate,
            preferredAudioInputUID: captureRigSettings.preferredAudioInputUID
        )
    }

    // MARK: - Pro Camera & Audio Rig Controls

    func setCaptureResolution(_ resolution: CaptureResolution) {
        guard !isPreRollActive, !isLaunchingRecording else { return }
        guard captureController.setResolution(resolution) else { return }
        captureRigSettings.resolution = resolution
    }

    func setCaptureFrameRate(_ frameRate: CaptureFrameRate) {
        guard !isPreRollActive, !isLaunchingRecording else { return }
        guard captureController.setFrameRate(frameRate) else { return }
        captureRigSettings.frameRate = frameRate
    }

    func selectZoomPreset(_ preset: CameraZoomPreset) {
        guard !isPreRollActive, !isLaunchingRecording else { return }
        captureController.selectZoomPreset(preset)
    }

    func focusAndExpose(atDevicePoint point: CGPoint, lock: Bool) {
        guard !isPreRollActive, !isLaunchingRecording else { return }
        captureController.focusAndExpose(atDevicePoint: point, lock: lock)
    }

    func toggleFocusExposureLock() {
        guard !isPreRollActive, !isLaunchingRecording else { return }
        captureController.toggleFocusExposureLock()
    }

    func setExposureBias(_ ev: Float) {
        guard !isPreRollActive, !isLaunchingRecording else { return }
        captureController.setExposureBias(ev)
    }

    func selectAudioInput(uid: String?) {
        guard !isPreRollActive, !isLaunchingRecording else { return }
        guard captureController.selectAudioInput(uid: uid) else { return }
        captureRigSettings.preferredAudioInputUID = uid
    }

    func resetAudioMeterClipLatch() {
        captureController.resetAudioMeterClipLatch()
    }

    func setShowSocialSafeZones(_ enabled: Bool) {
        captureRigSettings.showSocialSafeZones = enabled
    }

    func setShowRuleOfThirdsGrid(_ enabled: Bool) {
        captureRigSettings.showRuleOfThirdsGrid = enabled
    }

    #if DEBUG
    func applyCameraRigPreviewFixture() {
        isPrepared = true
        isSpeechReady = true
        captureController.applyPreviewFixture()
    }
    #endif

    func beginManualScroll() {
        guard !isUserScrolling, !isPreRollActive, !isLaunchingRecording, !isInlineEditing else { return }
        wasRunningBeforeManualScroll = isPromptRunning
        isUserScrolling = true
    }

    func finishManualScroll(at characterOffset: Int) {
        guard !isPreRollActive, !isLaunchingRecording, !isInlineEditing else { return }
        let clamped = max(0, min(characterOffset, prompt.characterCount))
        switch activeFollowMode {
        case .wordTracking:
            speechFollower.jump(to: clamped)
        case .classic, .voiceActivated:
            timerWordProgress = prompt.wordProgress(forCharacterOffset: clamped)
        }
        isUserScrolling = false
        if wasRunningBeforeManualScroll { lastTickTime = ProcessInfo.processInfo.systemUptime }
    }

    func jump(to characterOffset: Int) {
        finishManualScroll(at: characterOffset)
    }

    private(set) var manualRetakeCount = 0
    private(set) var manualRetakeBannerRevision = 0

    var retakeCount: Int {
        speechFollower.retakeCount + manualRetakeCount
    }

    var retakeBannerRevision: Int {
        speechFollower.retakeBannerRevision &+ manualRetakeBannerRevision
    }

    func rewindSentence() {
        guard !isPreRollActive, !isLaunchingRecording, !isInlineEditing else { return }
        if isTalkingPoints {
            restartOrPreviousCard()
            return
        }
        switch activeFollowMode {
        case .wordTracking:
            speechFollower.rewindSentence()
        case .classic, .voiceActivated:
            let previous = effectiveCharacterCount
            let target = prompt.previousSentenceStartOffset(before: previous)
            timerWordProgress = prompt.wordProgress(forCharacterOffset: target)
            if target < previous {
                manualRetakeCount += 1
                manualRetakeBannerRevision &+= 1
            }
            if isPromptRunning {
                lastTickTime = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    func beginScrollSpeedAdjustment() {
        guard canAdjustScrollSpeed, !isPreRollActive, !isLaunchingRecording, !isInlineEditing else { return }
        scrollSpeedAtGestureStart = scrollSpeed
        isAdjustingScrollSpeed = true
    }

    func updateScrollSpeedAdjustment(horizontalTranslation: CGFloat, viewWidth: CGFloat) {
        guard isAdjustingScrollSpeed, canAdjustScrollSpeed else { return }
        scrollSpeed = PromptScrollSpeedAdjustment.adjustedSpeed(
            startingSpeed: scrollSpeedAtGestureStart,
            horizontalTranslation: horizontalTranslation,
            viewWidth: viewWidth
        )
    }

    func setScrollSpeed(_ speed: Double) {
        scrollSpeed = min(
            PromptScrollSpeedAdjustment.maximumSpeed,
            max(PromptScrollSpeedAdjustment.minimumSpeed, speed)
        )
        scrollSpeedAtGestureStart = scrollSpeed
    }

    func finishScrollSpeedAdjustment() {
        isAdjustingScrollSpeed = false
    }

    func handleCaptureInterrupted() {
        cancelPreRoll()
        launchGeneration &+= 1
        launchRecordingTask?.cancel()
        launchRecordingTask = nil
        isLaunchingRecording = false
        if isPromptRunning {
            pausePrompt()
        }
    }

    func handleSceneBecameInactive() {
        cancelPreRoll()
        launchGeneration &+= 1
        launchRecordingTask?.cancel()
        launchRecordingTask = nil
        isLaunchingRecording = false
        if captureBridge.isRecording { captureBridge.stopRecording() }
        finishScrollSpeedAdjustment()
        pausePrompt()
    }

    func finish() async {
        cancelPreRoll()
        launchGeneration &+= 1
        launchRecordingTask?.cancel()
        launchRecordingTask = nil
        isLaunchingRecording = false
        if captureBridge.isRecording { captureBridge.stopRecording() }
        let deadline = Date().addingTimeInterval(12)
        while (captureBridge.isRecording || captureBridge.isSaving), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        shutdown()
    }

    func shutdown() {
        isShutDown = true
        cancelPreRoll()
        launchGeneration &+= 1
        launchRecordingTask?.cancel()
        launchRecordingTask = nil
        isLaunchingRecording = false
        progressTimer?.invalidate()
        progressTimer = nil
        hardwareBridge.stop()
        speechFollower.stop()
        captureBridge.stopSession()
        isAdjustingScrollSpeed = false
        isPromptRunning = false
        isInlineEditing = false
        isReviewingMultiTake = false
    }

    private func beginReadTakeWithOptionalPreRoll() {
        guard canStartPrompt, !isFinished, !isShutDown else { return }
        guard configuration.preRollDuration.isEnabled else {
            startPrompt()
            return
        }

        isUserScrolling = false
        audioCuePlayer.prepareHaptics(audioEnabled: configuration.preRollAudioCueEnabled)
        preRollCoordinator.start(
            duration: configuration.preRollDuration,
            initialRevealDelay: .zero,
            onStateChange: { [weak self] state in
                self?.preRollState = state
            },
            onTick: { [weak self] remaining in
                guard let self else { return }
                self.audioCuePlayer.playBeat(
                    remaining: remaining,
                    audioEnabled: self.configuration.preRollAudioCueEnabled
                )
            },
            onComplete: { [weak self] didCountDown in
                guard let self else { return }
                if didCountDown {
                    self.audioCuePlayer.playGoHaptic()
                }
                guard !self.isShutDown, self.canStartPrompt, !self.isFinished, !self.isInlineEditing else { return }
                self.startPrompt()
            }
        )
    }

    private func launchRecordingTake() async {
        guard !isLaunchingRecording,
              !isShutDown,
              !Task.isCancelled,
              canRecord,
              !captureBridge.isInterrupted else { return }

        launchGeneration &+= 1
        let expectedGeneration = launchGeneration
        isLaunchingRecording = true
        defer {
            if launchGeneration == expectedGeneration {
                isLaunchingRecording = false
                launchRecordingTask = nil
            }
        }

        let started: Bool
        if isMultiTakeActive, let session = multiTakeSession, let scene = activeScene {
            let takeID = UUID()
            guard let target = try? multiTakeStore.makeTakeURL(sessionID: session.id, takeID: takeID) else {
                return
            }
            // Pin staged take identity & reset timeline BEFORE awaiting capture start.
            activeStagedTakeSceneID = scene.id
            activeStagedTakeURL = target.url
            activeStagedTakeID = takeID
            activeStagedTakeRelativeFilename = target.relativeFilename
            timelineRecorder.reset(script: prompt)

            started = await captureBridge.startStagedTakeRecording(to: target.url)
            if !started {
                activeStagedTakeSceneID = nil
                activeStagedTakeURL = nil
                activeStagedTakeID = nil
                activeStagedTakeRelativeFilename = nil
            }
        } else {
            started = await captureBridge.startRecording()
        }

        if isShutDown || Task.isCancelled || launchGeneration != expectedGeneration || captureBridge.isInterrupted {
            if started {
                captureBridge.stopRecording()
            }
            return
        }

        if started {
            let now = nowClock()
            pendingTimelineStageSync = nil
            if !isMultiTakeActive {
                timelineRecorder.reset(
                    script: prompt,
                    initialPageIndex: currentStageTimelineSlot,
                    initialChapterTitle: currentStageTitle,
                    initialMarkerKind: currentStageMarkerKind
                )
            }
            if effectiveCharacterCount == 0 {
                pacingEngine.reset(script: prompt, targetWPM: configuration.targetWPM)
                lastPacedCharacterOffset = 0
                manualRetakeCount = 0
                paceSnapshot = nil
            }
            timelineRecorder.markStart(
                at: now,
                chapterTitle: currentStageTitle,
                markerKind: currentStageMarkerKind
            )
            startPrompt()
        }
    }

    private func resetTakePositionToTop(resetPacingAndTimeline: Bool) {
        pendingTimelineStageSync = nil
        if isTalkingPoints {
            activeCardIndex = 0
            cardElapsedSeconds = 0
            let startOffset = talkingPointsDeck.cards.first?.promptCharacterRange.lowerBound ?? 0
            speechFollower.jump(to: startOffset, forceRestart: true)
            timerWordProgress = prompt.wordProgress(forCharacterOffset: startOffset)
        } else if let plan = hookSessionPlan, let stage0 = plan.stage(at: 0) {
            currentStageIndex = 0
            if let bodyIdx = stage0.bodyPageIndex {
                currentPageIndex = bodyIdx
            }
            let stage0Prompt = PromptScript(stage0.resolveText(hookVariants: sessionHookVariants, pages: sessionPages))
            prompt = stage0Prompt
            speechFollower.updateSource(stage0Prompt)
            speechFollower.jump(to: 0, forceRestart: true)
            timerWordProgress = 0
        } else {
            speechFollower.jump(to: 0, forceRestart: true)
            timerWordProgress = 0
        }
        if resetPacingAndTimeline {
            pacingEngine.reset(script: prompt, targetWPM: configuration.targetWPM)
            timelineRecorder.reset(
                script: prompt,
                initialPageIndex: currentStageTimelineSlot,
                initialChapterTitle: currentStageTitle,
                initialMarkerKind: currentStageMarkerKind
            )
            lastPacedCharacterOffset = 0
            manualRetakeCount = 0
            paceSnapshot = nil
        }
    }

    func handleHardwareAction(_ action: StudioKeyAction) {
        guard !isShutDown,
              !isLaunchingRecording,
              !isInlineEditing,
              !isReviewingMultiTake,
              !captureBridge.isPausedForReview else { return }
        if isPreRollActive {
            if action == .togglePause || (isHookResetCueActive && action == .nextPage) {
                skipPreRoll()
            }
            return
        }

        switch action {
        case .togglePause:
            if configuration.sessionMode == .record {
                Task { @MainActor [weak self] in
                    await self?.toggleRecording()
                }
            } else {
                toggleReadPause()
            }
        case .rewindSentence:
            rewindSentence()
        case .nextPage:
            if isTalkingPoints {
                advanceCard()
            } else if isMultiTakeActive {
                selectScene(at: activeSceneIndex + 1)
            } else {
                goToNextPage()
            }
        case .previousPage:
            if isTalkingPoints {
                rewindCard()
            } else if isMultiTakeActive {
                selectScene(at: activeSceneIndex - 1)
            } else {
                goToPreviousPage()
            }
        case .editCurrentLine:
            if canEditInline {
                onRequestOpenInlineEdit?()
            }
        case .speedUp:
            if canAdjustScrollSpeed {
                scrollSpeed = min(PromptScrollSpeedAdjustment.maximumSpeed, scrollSpeed + PromptScrollSpeedAdjustment.speedStep)
            }
        case .speedDown:
            if canAdjustScrollSpeed {
                scrollSpeed = max(PromptScrollSpeedAdjustment.minimumSpeed, scrollSpeed - PromptScrollSpeedAdjustment.speedStep)
            }
        case .dropMarker:
            timelineRecorder.addManualMarker(
                label: "Hardware Marker",
                at: nowClock()
            )
        case .stop:
            break
        }
    }

    private func startPrompt() {
        guard canStartPrompt, !isFinished, !isInlineEditing else { return }
        let now = nowClock()
        if let pendingStage = pendingTimelineStageSync {
            pendingTimelineStageSync = nil
            timelineRecorder.switchPage(
                to: prompt,
                pageIndex: pendingStage.timelineSlot,
                chapterTitle: pendingStage.markerLabel,
                markerKind: pendingStage.markerKind,
                at: now
            )
        }
        timelineRecorder.markStart(
            at: now,
            chapterTitle: currentStageTitle,
            markerKind: currentStageMarkerKind
        )
        isPromptRunning = true
        lastTickTime = now
        switch activeFollowMode {
        case .classic:
            break
        case .wordTracking, .voiceActivated:
            if speechFollower.isListening {
                speechFollower.resume(preservingOffset: isTalkingPoints)
            } else {
                speechFollower.start()
            }
        }
    }

    private func pausePrompt() {
        isPromptRunning = false
        lastTickTime = nil
        if activeFollowMode != .classic { speechFollower.pause() }
    }

    private func transitionToStage(
        _ targetStageIndex: Int,
        at timestamp: TimeInterval,
        autoResumeIfRunning: Bool
    ) {
        guard let plan = hookSessionPlan,
              let stage = plan.stage(at: targetStageIndex) else { return }
        cancelPreRoll()
        pendingTimelineStageSync = nil
        let nextPrompt = PromptScript(stage.resolveText(hookVariants: sessionHookVariants, pages: sessionPages))
        currentStageIndex = targetStageIndex
        if let bodyIdx = stage.bodyPageIndex {
            currentPageIndex = bodyIdx
        }
        prompt = nextPrompt
        timerWordProgress = 0
        lastPacedCharacterOffset = 0
        pacingEngine = PacingCoachEngine(
            script: nextPrompt,
            targetWPM: configuration.targetWPM
        )
        timelineRecorder.switchPage(
            to: nextPrompt,
            pageIndex: stage.timelineSlot,
            chapterTitle: stage.markerLabel,
            markerKind: stage.markerKind,
            at: timestamp
        )
        speechFollower.updateSource(nextPrompt)
        lastTickTime = timestamp
        if autoResumeIfRunning && !isPromptRunning && canStartPrompt && !isFinished {
            startPrompt()
        }
    }

    private func advanceAfterHookStageCompleted(at timestamp: TimeInterval) {
        guard let plan = hookSessionPlan,
              let currentStage = plan.stage(at: currentStageIndex) else { return }
        let nextIndex = currentStageIndex + 1
        guard let nextStage = plan.stage(at: nextIndex) else { return }

        if currentStage.resetCueSecondsAfter > 0 {
            let wasRunning = isPromptRunning
            wasRunningBeforeHookResetCue = wasRunning
            pausePrompt()

            // Preload next hook text immediately behind the 2s reset cue while keeping any live recording rolling.
            let nextPrompt = PromptScript(nextStage.resolveText(hookVariants: sessionHookVariants, pages: sessionPages))
            currentStageIndex = nextIndex
            if let bodyIdx = nextStage.bodyPageIndex {
                currentPageIndex = bodyIdx
            }
            prompt = nextPrompt
            timerWordProgress = 0
            lastPacedCharacterOffset = 0
            pacingEngine = PacingCoachEngine(
                script: nextPrompt,
                targetWPM: configuration.targetWPM
            )
            speechFollower.updateSource(nextPrompt)
            pendingTimelineStageSync = nextStage

            isHookResetCueActive = true
            hookResetCueHeadline = plan.nextStageResetCueLabel(after: currentStageIndex - 1)
                ?? "Up Next: \(nextStage.markerLabel)"
            isUserScrolling = false
            let playAudioBeat = !captureBridge.isRecording && configuration.preRollAudioCueEnabled
            audioCuePlayer.prepareHaptics(audioEnabled: playAudioBeat)
            preRollCoordinator.start(
                seconds: currentStage.resetCueSecondsAfter,
                initialRevealDelay: .zero,
                onStateChange: { [weak self] state in
                    self?.preRollState = state
                },
                onTick: { [weak self] remaining in
                    guard let self else { return }
                    let audioAllowed = !self.captureBridge.isRecording && self.configuration.preRollAudioCueEnabled
                    self.audioCuePlayer.playBeat(
                        remaining: remaining,
                        audioEnabled: audioAllowed
                    )
                },
                onComplete: { [weak self] didCountDown in
                    guard let self else { return }
                    let shouldResume = self.wasRunningBeforeHookResetCue || self.captureBridge.isRecording
                    self.isHookResetCueActive = false
                    self.hookResetCueHeadline = nil
                    self.wasRunningBeforeHookResetCue = false
                    if didCountDown {
                        self.audioCuePlayer.playGoHaptic()
                    }
                    guard !self.isShutDown, !self.captureBridge.isInterrupted, !self.isInlineEditing else { return }
                    let liveStart = self.nowClock()
                    // Emit the next Hook Variant marker on the exact live start frame after the 2s reset cue.
                    self.pendingTimelineStageSync = nil
                    self.timelineRecorder.switchPage(
                        to: self.prompt,
                        pageIndex: nextStage.timelineSlot,
                        chapterTitle: nextStage.markerLabel,
                        markerKind: nextStage.markerKind,
                        at: liveStart
                    )
                    self.lastTickTime = liveStart
                    if shouldResume && self.canStartPrompt {
                        self.startPrompt()
                    }
                }
            )
        } else {
            // Final Hook -> Main Body: seamless 0-second transition into body pages.
            transitionToStage(
                nextIndex,
                at: timestamp,
                autoResumeIfRunning: isPromptRunning || captureBridge.isRecording
            )
        }
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        lastTickTime = nowClock()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        progressTimer = timer
        // A scheduled timer uses the default run-loop mode and pauses while
        // UIKit is tracking touches. The prompter must continue advancing while
        // controls are held or the user is interacting with the camera UI.
        RunLoop.main.add(timer, forMode: .common)
    }

    func tick() {
        let now = nowClock()
        defer { lastTickTime = now }
        guard isPromptRunning, !isUserScrolling, !isFinished, !isPreRollActive, !isInlineEditing, !isReviewingMultiTake else { return }
        let elapsed = min(0.25, max(0, now - (lastTickTime ?? now)))

        if isTalkingPoints {
            // Card timer runs independently of VAD breath pauses and never mutates timerWordProgress.
            if !talkingPointsDeck.cards.isEmpty {
                cardElapsedSeconds += elapsed
            }
            // Auto-advance card on voice completion (disabled during multi-take scene recording).
            if activeFollowMode == .wordTracking,
               !isMultiTakeActive,
               !talkingPointsDeck.cards.isEmpty {
                let nextIdx = talkingPointsDeck.nextCardIndex(
                    from: activeCardIndex,
                    recognizedCharacterCount: speechFollower.recognizedCharacterCount
                )
                if nextIdx > activeCardIndex && talkingPointsDeck.cards.indices.contains(nextIdx) {
                    activeCardIndex = nextIdx
                    cardElapsedSeconds = 0
                }
            }
        } else {
            switch activeFollowMode {
            case .classic:
                timerWordProgress = min(
                    Double(prompt.words.count),
                    timerWordProgress + scrollSpeed * elapsed
                )
            case .voiceActivated:
                if speechFollower.isListening && speechFollower.isSpeaking {
                    timerWordProgress = min(
                        Double(prompt.words.count),
                        timerWordProgress + scrollSpeed * elapsed
                    )
                }
            case .wordTracking:
                break
            }
        }

        // Always flush pacing and timeline progress BEFORE checking hook stage completion
        // so the final word of each hook is committed before transitioning.
        let currentOffset = effectiveCharacterCount
        if currentOffset != lastPacedCharacterOffset {
            let isRetake = currentOffset < lastPacedCharacterOffset
            lastPacedCharacterOffset = currentOffset
            paceSnapshot = pacingEngine.recordProgress(
                characterOffset: currentOffset,
                at: now,
                isRetake: isRetake
            )
            timelineRecorder.recordProgress(
                characterOffset: currentOffset,
                at: now,
                isRetake: isRetake
            )
        }

        if isCurrentStageTextComplete,
           let plan = hookSessionPlan,
           plan.shouldAutoAdvanceAfterHook(at: currentStageIndex) {
            advanceAfterHookStageCompleted(at: now)
        }
    }

    static func durationString(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int(duration.rounded(.down)))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}
