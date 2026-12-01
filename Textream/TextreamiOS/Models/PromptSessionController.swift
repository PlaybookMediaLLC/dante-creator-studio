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
    var canRetrySave: Bool { get }
    var isInterrupted: Bool { get }
    var elapsedRecordingTime: TimeInterval { get }
    var errorMessage: String? { get }
    var onInterrupted: (() -> Void)? { get set }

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
    func stopRecording()
    func retrySaving() async
    func discardPendingRecording()
    func switchCamera()
    func stopSession()
}

extension PromptCaptureControlling {
    var isConfiguringFormat: Bool { false }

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
}

@Observable
@MainActor
final class PromptSessionController {
    let configuration: PromptSessionConfiguration
    let pages: [String]
    let pageTitles: [String]
    private(set) var currentPageIndex: Int
    private(set) var prompt: PromptScript
    let speechFollower: SpeechFollower
    let captureController: CaptureController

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

    var isPreRollActive: Bool { preRollState.isActive }
    var preRollRemaining: Int { preRollState.remainingSeconds }
    var preRollTotal: Int { preRollState.totalSeconds }

    @ObservationIgnored private let captureBridge: any PromptCaptureControlling
    @ObservationIgnored private let preRollCoordinator: PreRollCountdownCoordinator
    @ObservationIgnored private let audioCuePlayer = PreRollAudioCuePlayer()
    @ObservationIgnored private var pacingEngine: PacingCoachEngine
    @ObservationIgnored private var timelineRecorder: TakeTimelineRecorder
    @ObservationIgnored private let hardwareBridge = HardwareControlBridge()
    @ObservationIgnored private var lastPacedCharacterOffset = 0
    @ObservationIgnored private var progressTimer: Timer?
    @ObservationIgnored private var lastTickTime: TimeInterval?
    @ObservationIgnored private var wasRunningBeforeManualScroll = false
    @ObservationIgnored private var scrollSpeedAtGestureStart: Double
    @ObservationIgnored private var launchRecordingTask: Task<Void, Never>?
    @ObservationIgnored private var launchGeneration: UInt64 = 0
    @ObservationIgnored private var isShutDown = false

    init(
        configuration: PromptSessionConfiguration,
        captureBridge: (any PromptCaptureControlling)? = nil,
        preRollCoordinator: PreRollCountdownCoordinator? = nil
    ) {
        self.configuration = configuration
        let resolvedPages = configuration.resolvedPages
        let initialIndex = max(0, min(configuration.initialPageIndex, max(0, resolvedPages.count - 1)))
        self.pages = resolvedPages
        self.pageTitles = configuration.pageTitles
        self.currentPageIndex = initialIndex
        self.captureRigSettings = configuration.captureRigSettings
        let builtPrompt = PromptScript(resolvedPages[initialIndex])
        prompt = builtPrompt
        pacingEngine = PacingCoachEngine(
            script: builtPrompt,
            targetWPM: configuration.targetWPM
        )
        let initialChapterTitle: String? = (initialIndex >= 0 && initialIndex < configuration.pageTitles.count)
            ? configuration.pageTitles[initialIndex]
            : nil
        timelineRecorder = TakeTimelineRecorder(
            script: builtPrompt,
            initialPageIndex: initialIndex,
            initialChapterTitle: initialChapterTitle
        )
        showsCamera = configuration.usesCamera
        let initialScrollSpeed = min(
            PromptScrollSpeedAdjustment.maximumSpeed,
            max(PromptScrollSpeedAdjustment.minimumSpeed, configuration.scrollSpeed)
        )
        scrollSpeed = initialScrollSpeed
        scrollSpeedAtGestureStart = initialScrollSpeed
        speechFollower = SpeechFollower()
        let liveCapture = CaptureController()
        captureController = liveCapture
        let activeBridge: any PromptCaptureControlling = captureBridge ?? liveCapture
        self.captureBridge = activeBridge
        self.preRollCoordinator = preRollCoordinator ?? PreRollCountdownCoordinator()
        activeBridge.connectSpeechFollower(speechFollower)
        activeBridge.onInterrupted = { [weak self] in
            self?.handleCaptureInterrupted()
        }
    }

    var pageCount: Int { pages.count }

    var hasPreviousPage: Bool { currentPageIndex > 0 }

    var hasNextPage: Bool { currentPageIndex + 1 < pages.count }

    func titleForPage(at index: Int) -> String? {
        guard index >= 0, index < pageTitles.count else { return nil }
        let trimmed = pageTitles[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var currentPageTitle: String? {
        titleForPage(at: currentPageIndex)
    }

    var nextPageTitle: String? {
        guard hasNextPage else { return nil }
        return titleForPage(at: currentPageIndex + 1)
    }

    var takeSummary: TakeSummary {
        pacingEngine.makeSummary(at: ProcessInfo.processInfo.systemUptime)
    }

    var hasRecordedTimeline: Bool {
        timelineRecorder.hasRecordedContent
    }

    func makeTakeRecord() -> TakeTranscriptRecord {
        timelineRecorder.makeRecord(
            at: ProcessInfo.processInfo.systemUptime,
            scriptTitle: configuration.scriptTitle,
            targetWPM: configuration.targetWPM
        )
    }

    var effectiveCharacterCount: Int {
        switch configuration.followMode {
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
        switch configuration.followMode {
        case .classic, .voiceActivated:
            timerWordProgress
        case .wordTracking:
            nil
        }
    }

    var progress: Double {
        guard prompt.characterCount > 0 else { return 0 }
        return min(1, Double(effectiveCharacterCount) / Double(prompt.characterCount))
    }

    var isFinished: Bool {
        prompt.characterCount > 0 && effectiveCharacterCount >= prompt.characterCount
    }

    var canRecord: Bool {
        isPrepared
            && captureBridge.recordingState == .idle
            && captureBridge.isCameraAvailable
            && captureBridge.isAudioAvailable
            && captureBridge.isPhotosAccessReady
            && !captureBridge.isSwitchingCamera
            && !captureBridge.isConfiguringFormat
            && !captureBridge.canRetrySave
            && !captureBridge.isInterrupted
            && !isLaunchingRecording
            && canStartPrompt
    }

    var canSwitchCamera: Bool {
        showsCamera
            && captureBridge.isCameraAvailable
            && !captureBridge.isRecording
            && !captureBridge.isSaving
            && !captureBridge.isSwitchingCamera
            && !captureBridge.isConfiguringFormat
            && !isPreRollActive
            && !isLaunchingRecording
    }

    var canStartPrompt: Bool {
        isPrepared
            && (configuration.followMode != .wordTracking || isSpeechReady)
            && (!configuration.requiresAudioCapture || captureBridge.isAudioAvailable)
    }

    var canAdjustScrollSpeed: Bool {
        configuration.followMode == .classic || configuration.followMode == .voiceActivated
    }

    var errorMessage: String? {
        captureBridge.errorMessage ?? speechFollower.errorMessage
    }

    var statusText: String {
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
                return captureBridge.canRetrySave
                    ? "Recording pending"
                    : (canRecord ? "Ready to record" : "Recording unavailable")
            }
            return "Paused"
        }
        switch configuration.followMode {
        case .classic:
            return "Auto-scrolling"
        case .voiceActivated:
            return speechFollower.isSpeaking ? "Following your voice" : "Waiting for your voice"
        case .wordTracking:
            return speechFollower.isStarting ? "Starting speech recognition…" : "Following your words"
        }
    }

    func prepare() async {
        guard !isPrepared, !isShutDown else { return }
        preparationMessage = "Preparing speech…"
        let speechReady = await speechFollower.prepare(
            source: prompt,
            mode: configuration.followMode,
            localeIdentifier: configuration.speechLocaleIdentifier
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
        if configuration.sessionMode == .record, captureReady {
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

        if canStartPrompt && prompt.characterCount > 0 {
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
    }

    func restartScriptToTop() {
        guard !isPreRollActive, !isLaunchingRecording, !captureBridge.isRecording else { return }
        resetTakePositionToTop(resetPacingAndTimeline: true)
    }

    func toggleReadPause() {
        guard !isShutDown else { return }
        if isPreRollActive {
            skipPreRoll()
            return
        }
        if isPromptRunning {
            pausePrompt()
        } else if effectiveCharacterCount == 0 && configuration.preRollDuration.isEnabled {
            beginReadTakeWithOptionalPreRoll()
        } else {
            startPrompt()
        }
    }

    func goToPage(_ index: Int) {
        guard !isLaunchingRecording, pages.indices.contains(index), index != currentPageIndex else { return }
        cancelPreRoll()
        let now = ProcessInfo.processInfo.systemUptime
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
        speechFollower.updateSource(nextPrompt)
        lastTickTime = now
        if !isPromptRunning && configuration.sessionMode == .read && canStartPrompt {
            startPrompt()
        }
    }

    func goToNextPage() {
        guard hasNextPage else { return }
        goToPage(currentPageIndex + 1)
    }

    func goToPreviousPage() {
        guard hasPreviousPage else { return }
        goToPage(currentPageIndex - 1)
    }

    func toggleRecording() async {
        guard configuration.sessionMode == .record, !isShutDown else { return }

        // 1. Tap during active countdown cancels cleanly without starting a recording.
        if isPreRollActive {
            cancelPreRoll()
            return
        }

        // 2. Tap while recording stops cleanly.
        if captureBridge.isRecording {
            captureBridge.stopRecording()
            pausePrompt()
            return
        }

        // 3. Guard against duplicate launches, unavailable capture, or active interruption.
        guard !isLaunchingRecording, canRecord, !captureBridge.isInterrupted else { return }

        // 4. Multi-take ergonomics: auto-rewind a completed script before pre-roll begins.
        if isFinished {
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
                guard !self.isShutDown, !self.captureBridge.isInterrupted else { return }
                self.launchRecordingTask?.cancel()
                self.launchRecordingTask = Task { @MainActor [weak self] in
                    await self?.launchRecordingTake()
                }
            }
        )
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
              !isLaunchingRecording else { return }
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
        guard !isUserScrolling, !isPreRollActive, !isLaunchingRecording else { return }
        wasRunningBeforeManualScroll = isPromptRunning
        isUserScrolling = true
    }

    func finishManualScroll(at characterOffset: Int) {
        guard !isPreRollActive, !isLaunchingRecording else { return }
        let clamped = max(0, min(characterOffset, prompt.characterCount))
        switch configuration.followMode {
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
        guard !isPreRollActive, !isLaunchingRecording else { return }
        switch configuration.followMode {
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
        guard canAdjustScrollSpeed, !isPreRollActive, !isLaunchingRecording else { return }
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
                guard !self.isShutDown, self.canStartPrompt, !self.isFinished else { return }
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

        let started = await captureBridge.startRecording()
        if isShutDown || Task.isCancelled || launchGeneration != expectedGeneration || captureBridge.isInterrupted {
            if started {
                captureBridge.stopRecording()
            }
            return
        }

        if started {
            timelineRecorder.reset(
                script: prompt,
                initialPageIndex: currentPageIndex,
                initialChapterTitle: currentPageTitle
            )
            if effectiveCharacterCount == 0 {
                pacingEngine.reset(script: prompt, targetWPM: configuration.targetWPM)
                lastPacedCharacterOffset = 0
                manualRetakeCount = 0
                paceSnapshot = nil
            }
            timelineRecorder.markStart(
                at: ProcessInfo.processInfo.systemUptime,
                chapterTitle: currentPageTitle
            )
            startPrompt()
        }
    }

    private func resetTakePositionToTop(resetPacingAndTimeline: Bool) {
        speechFollower.jump(to: 0)
        timerWordProgress = 0
        if resetPacingAndTimeline {
            pacingEngine.reset(script: prompt, targetWPM: configuration.targetWPM)
            timelineRecorder.reset(
                script: prompt,
                initialPageIndex: currentPageIndex,
                initialChapterTitle: currentPageTitle
            )
            lastPacedCharacterOffset = 0
            manualRetakeCount = 0
            paceSnapshot = nil
        }
    }

    private func handleHardwareAction(_ action: StudioKeyAction) {
        guard !isShutDown, !isLaunchingRecording else { return }
        if isPreRollActive {
            if action == .togglePause {
                skipPreRoll()
            }
            return
        }

        switch action {
        case .togglePause:
            toggleReadPause()
        case .rewindSentence:
            rewindSentence()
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
                at: ProcessInfo.processInfo.systemUptime
            )
        case .nextPage:
            goToNextPage()
        case .previousPage:
            goToPreviousPage()
        case .stop:
            break
        }
    }

    private func startPrompt() {
        guard canStartPrompt, !isFinished else { return }
        let now = ProcessInfo.processInfo.systemUptime
        timelineRecorder.markStart(at: now, chapterTitle: currentPageTitle)
        isPromptRunning = true
        lastTickTime = now
        switch configuration.followMode {
        case .classic:
            break
        case .wordTracking, .voiceActivated:
            if speechFollower.isListening {
                speechFollower.resume()
            } else {
                speechFollower.start()
            }
        }
    }

    private func pausePrompt() {
        isPromptRunning = false
        lastTickTime = nil
        if configuration.followMode != .classic { speechFollower.pause() }
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        lastTickTime = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        progressTimer = timer
        // A scheduled timer uses the default run-loop mode and pauses while
        // UIKit is tracking touches. The prompter must continue advancing while
        // controls are held or the user is interacting with the camera UI.
        RunLoop.main.add(timer, forMode: .common)
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastTickTime = now }
        guard isPromptRunning, !isUserScrolling, !isFinished, !isPreRollActive else { return }
        let elapsed = min(0.25, max(0, now - (lastTickTime ?? now)))
        switch configuration.followMode {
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
    }

    static func durationString(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int(duration.rounded(.down)))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}
