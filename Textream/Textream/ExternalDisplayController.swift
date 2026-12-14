//
//  ExternalDisplayController.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import AppKit
import CoreGraphics
import SwiftUI
import Combine

class ExternalDisplayController {
    private var panel: NSPanel?
    private var cancellables = Set<AnyCancellable>()
    private var dismissWorkItem: DispatchWorkItem?
    private var screenChangeObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var isHiddenPendingReconnect: Bool = false
    let overlayContent = OverlayContent()

    deinit {
        removeDisplayLinkRecoveryObservers()
    }

    /// Find the target external screen based on saved screen ID, Elgato Prompter auto-recovery, or first non-main screen.
    func targetScreen() -> NSScreen? {
        let settings = NotchSettings.shared
        let cgMainID = CGMainDisplayID()
        let mainID = cgMainID != 0 ? cgMainID : (NSScreen.screens.first?.displayID ?? 0)
        let descriptors = NSScreen.screens.map { screen -> ExternalDisplayDescriptor in
            let displayID = screen.displayID
            let nativePixels: (width: Int, height: Int) = {
                if displayID != 0, let mode = CGDisplayCopyDisplayMode(displayID),
                   mode.pixelWidth > 0, mode.pixelHeight > 0 {
                    return (mode.pixelWidth, mode.pixelHeight)
                }
                return (
                    Int(screen.frame.width * screen.backingScaleFactor),
                    Int(screen.frame.height * screen.backingScaleFactor)
                )
            }()
            let vendor = displayID != 0 ? CGDisplayVendorNumber(displayID) : 0
            let model = displayID != 0 ? CGDisplayModelNumber(displayID) : 0
            return ExternalDisplayDescriptor(
                displayID: displayID,
                localizedName: screen.localizedName,
                pixelWidth: nativePixels.width,
                pixelHeight: nativePixels.height,
                isMainDisplay: displayID == mainID,
                vendorNumber: vendor != 0 ? vendor : nil,
                modelNumber: model != 0 ? model : nil
            )
        }
        guard let targetID = ElgatoPrompterDetector.resolveTargetDisplayID(
            savedDisplayID: settings.externalScreenID,
            preferElgatoAutoRecovery: settings.elgatoAutoRecoverDisplayLink,
            in: descriptors
        ) else {
            return nil
        }
        return NSScreen.screens.first(where: { $0.displayID == targetID })
    }

    func show(
        speechRecognizer: SpeechRecognizer,
        words: [String],
        totalCharCount: Int,
        paragraphBreakBeforeWordIndices: Set<Int> = [],
        hasNextPage: Bool = false,
        promptScript: PromptScript? = nil,
        takeSession: TakeSessionController? = nil,
        preRollSource: OverlayContent? = nil
    ) {
        let settings = NotchSettings.shared
        guard settings.externalDisplayMode != .off else { return }
        guard let screen = targetScreen() else { return }

        dismiss()

        overlayContent.words = words
        overlayContent.promptScript = promptScript ?? PromptScript(words.joined(separator: " "))
        overlayContent.paragraphBreakBeforeWordIndices = paragraphBreakBeforeWordIndices
        overlayContent.totalCharCount = totalCharCount
        overlayContent.hasNextPage = hasNextPage
        overlayContent.contentRevision = OverlayContent.allocateContentRevision()
        if let preRollSource {
            overlayContent.copyPronunciationHints(from: preRollSource)
        } else {
            overlayContent.phoneticHints = [:]
            overlayContent.phoneticHintsRevision = 0
        }
        overlayContent.sessionRevision &+= 1
        overlayContent.isClassicPaused = preRollSource?.isClassicPaused ?? false
        overlayContent.contentResetRevision &+= 1

        let mirrorAxis = settings.externalDisplayMode == .mirror ? settings.mirrorAxis : nil
        let screenFrame = screen.frame

        let content = ExternalDisplayView(
            content: overlayContent,
            speechRecognizer: speechRecognizer,
            mirrorAxis: mirrorAxis,
            handlesAutoNextPage: false,
            takeSession: takeSession,
            preRollSource: preRollSource
        )
        .preferredColorScheme(.dark)

        let hostingView = NSHostingView(rootView: content)
        hostingView.appearance = NSAppearance(named: .darkAqua)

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
        panel.hidesOnDeactivate = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hostingView
        panel.setFrame(screenFrame, display: true)
        panel.orderFront(nil)
        self.panel = panel
        self.isHiddenPendingReconnect = false
        installDisplayLinkRecoveryObservers()
        benchAttachProbe(to: panel, label: "external") { [weak speechRecognizer] in
            speechRecognizer?.recognizedCharCount ?? 0
        }

        // Poll for dismiss signal
        Timer.publish(every: 0.1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, speechRecognizer.shouldDismiss, self.dismissWorkItem == nil else { return }
                let workItem = DispatchWorkItem { [weak self] in
                    self?.dismiss()
                }
                self.dismissWorkItem = workItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: workItem)
            }
            .store(in: &cancellables)
    }

    /// Updates external display content in place after a mid-take inline edit or live Director edit
    /// without resetting scroll position.
    func applyInlineEdit(
        words: [String],
        promptScript: PromptScript,
        paragraphBreakBeforeWordIndices: Set<Int>,
        totalCharCount: Int,
        talkingPointsDeck: TalkingPointsDeck?,
        targetPromptOffset: Int
    ) {
        guard isShowing else { return }
        overlayContent.words = words
        overlayContent.promptScript = promptScript
        overlayContent.paragraphBreakBeforeWordIndices = paragraphBreakBeforeWordIndices
        overlayContent.totalCharCount = totalCharCount
        overlayContent.contentRevision = OverlayContent.allocateContentRevision()
        if let talkingPointsDeck {
            overlayContent.talkingPointsDeck = talkingPointsDeck
            overlayContent.talkingPointsDeckRevision &+= 1
        }
        overlayContent.inlineEditTargetCharOffset = targetPromptOffset
        overlayContent.inlineEditRevision &+= 1
    }

    var isShowing: Bool {
        panel != nil
    }

    func cancelPendingDismiss() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
    }

    private func installDisplayLinkRecoveryObservers() {
        removeDisplayLinkRecoveryObservers()
        guard panel != nil else { return }

        // Always observe screen parameter changes while `panel != nil` so hot-unplugging
        // the external display ALWAYS calls `panel.orderOut(nil)` instead of stranding
        // a `.screenSaver`-level panel on the primary Mac desktop. Automatic reconnect
        // and re-show remain gated on `elgatoAutoRecoverDisplayLink`.
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reattachPanelIfNeeded()
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.reattachPanelIfNeeded()
            }
        }
    }

    private func removeDisplayLinkRecoveryObservers() {
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
            self.screenChangeObserver = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    /// Re-seats the external prompter panel seamlessly when DisplayLink USB drops/reconnects
    /// or macOS wakes from sleep (preserving active scroll position and speech tracking state).
    /// If the external screen disconnected entirely, ALWAYS hides the `.screenSaver`-level panel
    /// so it never covers the primary display.
    private func reattachPanelIfNeeded() {
        guard let panel, NotchSettings.shared.externalDisplayMode != .off else { return }
        guard let screen = targetScreen() else {
            panel.orderOut(nil)
            isHiddenPendingReconnect = true
            return
        }
        if isHiddenPendingReconnect && !NotchSettings.shared.elgatoAutoRecoverDisplayLink {
            return
        }
        isHiddenPendingReconnect = false
        let targetFrame = screen.frame
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: true)
        }
        panel.orderFront(nil)
    }

    func dismiss() {
        cancelPendingDismiss()
        removeDisplayLinkRecoveryObservers()
        isHiddenPendingReconnect = false
        panel?.orderOut(nil)
        panel = nil
        cancellables.removeAll()
        overlayContent.resetTransientHookAndPreRollState()
        overlayContent.isClassicPaused = false
        overlayContent.isInlineEditing = false
        overlayContent.inlineEditContext = nil
        overlayContent.inlineEditError = nil
        overlayContent.showSmartFitPopover = false
    }
}

// MARK: - NSScreen extension to get display ID

extension NSScreen {
    var displayID: UInt32 {
        guard let screenNumber = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return 0
        }
        return screenNumber.uint32Value
    }

    var displayName: String {
        return localizedName
    }
}

// MARK: - External Display SwiftUI View

struct ExternalDisplayView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var content: OverlayContent
    @Bindable var speechRecognizer: SpeechRecognizer
    let mirrorAxis: MirrorAxis?
    let handlesAutoNextPage: Bool
    var takeSession: TakeSessionController? = nil
    var takeHistoryStore: TakeHistoryStore? = nil
    var preRollSource: OverlayContent? = nil
    var onSkipPreRoll: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    var onRequestInlineEdit: (() -> Void)? = nil
    var onSaveInlineEditPaused: ((String) -> Void)? = nil
    var onSaveInlineEditAndResume: ((String) -> Void)? = nil
    var onCancelInlineEdit: (() -> Void)? = nil
    var onPreviousCard: (() -> Void)? = nil
    var onNextCard: (() -> Void)? = nil
    var onTogglePause: (() -> Void)? = nil
    var onToggleCameraPreview: (() -> Void)? = nil

    private var activeStateSource: OverlayContent {
        preRollSource ?? content
    }

    private var isPreRollActive: Bool {
        activeStateSource.isPreRollActive
    }

    private var isClassicPaused: Bool {
        activeStateSource.isClassicPaused
    }

    private var isInlineEditingHere: Bool {
        handlesAutoNextPage && content.isInlineEditing
    }

    private var isTalkingPoints: Bool {
        NotchSettings.shared.displayMode == .talkingPoints
    }

    private var words: [String] { content.words }
    private var totalCharCount: Int { content.totalCharCount }
    private var hasNextPage: Bool { content.hasNextPage }

    // Timer-based scroll for classic & silence-paused modes
    @State private var timerWordProgress: Double = 0
    @State private var isUserScrolling: Bool = false
    @State private var countdownRemaining: Int = 0
    @State private var countdownTimer: Timer? = nil
    @State private var lastHandledInlineEditRevision: Int = 0
    @State private var lastHandledContentResetRevision: Int = 0
    @State private var suppressedTelemetryOffset: Int? = nil
    @State private var stageViewportSize: CGSize = CGSize(width: 1280, height: 720)

    private var isAwaitingOBSStart: Bool {
        takeSession?.isAwaitingOBSStart ?? false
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
        guard !isTalkingPoints, !activeStateSource.isInlineEditing else { return false }
        return totalCharCount > 0 && effectiveCharCount >= totalCharCount
    }

    private var isEffectivelyListening: Bool {
        guard !isAwaitingOBSStart, !isPreRollActive, !activeStateSource.isInlineEditing else { return false }
        switch listeningMode {
        case .wordTracking, .silencePaused:
            return speechRecognizer.isListening
        case .classic:
            return !isClassicPaused
        }
    }

    private var canShowEditButton: Bool {
        handlesAutoNextPage
            && onRequestInlineEdit != nil
            && !isAwaitingOBSStart
            && !isPreRollActive
            && !isInlineEditingHere
            && !isEffectivelyListening
    }

    var body: some View {
        ZStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if isDone && !activeStateSource.isHookStageAutoAdvance && (listeningMode == .wordTracking || hasNextPage) {
                    doneView
                        .colorMultiply(
                            (mirrorAxis != nil && NotchSettings.shared.elgatoAntiBlueFlareEnabled)
                                ? Color(
                                    red: ElgatoPrompterOpticalProfile.antiBlueFlareRed,
                                    green: ElgatoPrompterOpticalProfile.antiBlueFlareGreen,
                                    blue: ElgatoPrompterOpticalProfile.antiBlueFlareBlue
                                )
                                : .white
                        )
                        .opacity(
                            (mirrorAxis != nil && NotchSettings.shared.elgatoAntiBlueFlareEnabled)
                                ? ElgatoPrompterOpticalProfile.antiBlueFlareLuminanceCap
                                : 1
                        )
                } else {
                    prompterView
                        .colorMultiply(
                            (mirrorAxis != nil && NotchSettings.shared.elgatoAntiBlueFlareEnabled)
                                ? Color(
                                    red: ElgatoPrompterOpticalProfile.antiBlueFlareRed,
                                    green: ElgatoPrompterOpticalProfile.antiBlueFlareGreen,
                                    blue: ElgatoPrompterOpticalProfile.antiBlueFlareBlue
                                )
                                : .white
                        )
                        .opacity(
                            isInlineEditingHere
                                ? 0
                                : ((mirrorAxis != nil && NotchSettings.shared.elgatoAntiBlueFlareEnabled)
                                    ? ElgatoPrompterOpticalProfile.antiBlueFlareLuminanceCap
                                    : 1)
                        )
                        .allowsHitTesting(!isInlineEditingHere)
                        .accessibilityHidden(isInlineEditingHere)
                }

                if isInlineEditingHere, let editContext = content.inlineEditContext {
                    StudioInlineEditOverlay(
                        context: editContext,
                        errorMessage: content.inlineEditError,
                        compact: false,
                        onSavePaused: { onSaveInlineEditPaused?($0) },
                        onSaveAndResume: { onSaveInlineEditAndResume?($0) },
                        onCancel: { onCancelInlineEdit?() }
                    )
                    .frame(maxWidth: 720, maxHeight: 360)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.6), radius: 24, y: 8)
                }

                if isPreRollActive {
                    StudioPreRollOverlayView(
                        remaining: activeStateSource.preRollRemaining,
                        total: activeStateSource.preRollTotal,
                        palette: DantePalette(colorScheme: .dark),
                        showsControls: onSkipPreRoll != nil,
                        announcesBeats: preRollSource == nil && !activeStateSource.isHookResetCueActive,
                        headlineOverride: activeStateSource.preRollHeadlineOverride,
                        skipTitleOverride: activeStateSource.preRollSkipTitleOverride,
                        onSkip: onSkipPreRoll,
                        onCancel: onDismiss
                    )
                }
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 10) {
                    if handlesAutoNextPage {
                        fullscreenOBSStatusPill
                    }
                    if let badge = activeStateSource.hookStageBadge {
                        let isMainBody = badge == "MAIN BODY"
                        Text(badge)
                            .font(.system(size: 16, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                isMainBody ? Color.white.opacity(0.18) : DantePalette(colorScheme: .dark).accent,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
                            )
                            .accessibilityLabel(activeStateSource.hookStageAccessibilityBadge ?? badge)
                    }
                }
                .padding(.top, 20)
                .padding(.leading, 40)
            }
            .overlay(alignment: .topTrailing) {
                if NotchSettings.shared.showElapsedTime {
                    ElapsedTimeView(
                        fontSize: 24,
                        anchorDate: takeSession?.timerAnchorDate,
                        isHolding: isAwaitingOBSStart,
                        isRunning: !isPreRollActive && !activeStateSource.isInlineEditing
                    )
                    .id(content.takeRestartRevision)
                    .padding(.top, 20)
                    .padding(.trailing, 40)
                }
            }
            .scaleEffect(x: mirrorAxis?.scaleX ?? 1, y: mirrorAxis?.scaleY ?? 1)

            // Un-mirrored quick Smart Text Fit controls centered at the top between
            // fullscreenOBSStatusPill and ElapsedTimeView. Strictly gated on
            // `handlesAutoNextPage && mirrorAxis == nil` so non-mirrored bright-blue
            // controls never cause lens flare on Elgato beamsplitter glass.
            if handlesAutoNextPage
                && mirrorAxis == nil
                && !(isDone && !activeStateSource.isHookStageAutoAdvance && (listeningMode == .wordTracking || hasNextPage))
                && !isPreRollActive
                && !isInlineEditingHere
                && !isTalkingPoints {
                VStack {
                    HStack {
                        Spacer()
                        fullscreenSmartFitBar
                        Spacer()
                    }
                    .padding(.top, 16)
                    .padding(.horizontal, 24)
                    Spacer()
                }
            }
        }
        .preferredColorScheme(.dark)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.5), value: isDone)
        .onChange(of: isDone) { _, done in
            if done {
                if handlesAutoNextPage {
                    if listeningMode == .wordTracking {
                        speechRecognizer.stop()
                    }
                    if content.isHookStageAutoAdvance {
                        if let takeSession, !takeSession.isAwaitingOBSStart, !content.isPreRollActive, !content.isInlineEditing {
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
                    if hasNextPage {
                        if NotchSettings.shared.autoNextPage {
                            startCountdown()
                        }
                    } else if let result = takeSession?.finalizeAndPersist(
                        at: ProcessInfo.processInfo.systemUptime,
                        store: takeHistoryStore ?? .shared,
                        isCompletionFreeze: true,
                        roughCutOptions: NotchSettings.shared.roughCutOptions
                    ) {
                        TextreamService.shared.recordLastTake(result.record)
                    }
                }
            } else {
                cancelCountdown()
            }
        }
        .onChange(of: content.isInlineEditing) { _, editing in
            if editing {
                cancelCountdown()
            }
        }
        .onDisappear { cancelCountdown() }
        // Classic and voice-activated scrolling tick every 50 ms, only while they
        // can move: word tracking, Talking Points, pre-roll, reset cue, done, inline edit, and pause do not spin a timer.
        .task(id: listeningMode != .wordTracking && !isTalkingPoints && !isAwaitingOBSStart && !isPreRollActive && !isDone && !isClassicPaused && !activeStateSource.isInlineEditing) {
            guard listeningMode != .wordTracking && !isTalkingPoints && !isAwaitingOBSStart && !isPreRollActive && !isDone && !isClassicPaused && !activeStateSource.isInlineEditing else { return }
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                let now = ContinuousClock.now
                let dt = Double((now - last).components.attoseconds) / 1e18 + Double((now - last).components.seconds)
                last = now
                guard !isDone, !isUserScrolling, !isTalkingPoints, !isAwaitingOBSStart, !isPreRollActive, !isClassicPaused, !activeStateSource.isInlineEditing else { continue }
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
        .onAppear {
            lastHandledInlineEditRevision = content.inlineEditRevision
            lastHandledContentResetRevision = content.contentResetRevision
            if handlesAutoNextPage {
                content.liveEffectiveCharCount = effectiveCharCount
                content.isEffectivelyListening = isEffectivelyListening
            }
        }
        .onChange(of: isEffectivelyListening) { _, listening in
            if handlesAutoNextPage {
                content.isEffectivelyListening = listening
            }
        }
        .onChange(of: content.contentResetRevision) { _, newRevision in
            lastHandledContentResetRevision = newRevision
            timerWordProgress = 0
            isUserScrolling = false
            cancelCountdown()
            if handlesAutoNextPage {
                content.liveEffectiveCharCount = 0
                content.isEffectivelyListening = isEffectivelyListening
            }
        }
        .onChange(of: content.takeRestartRevision) { _, _ in
            timerWordProgress = 0
            isUserScrolling = false
            cancelCountdown()
            if handlesAutoNextPage {
                content.liveEffectiveCharCount = 0
                content.isEffectivelyListening = isEffectivelyListening
            }
        }
        .onChange(of: content.sessionRevision) { _, _ in
            timerWordProgress = 0
            isUserScrolling = false
        }
        .onChange(of: content.currentPageIndex) { _, _ in
            timerWordProgress = 0
            isUserScrolling = false
            cancelCountdown()
        }
        // Register inlineEditRevision BEFORE effectiveCharCount to prevent same-transaction false retakes.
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
            if handlesAutoNextPage {
                let postEditOffset = effectiveCharCount
                suppressedTelemetryOffset = postEditOffset
                content.liveEffectiveCharCount = postEditOffset
                content.isEffectivelyListening = isEffectivelyListening
            }
        }
        .onChange(of: effectiveCharCount) { _, newOffset in
            guard handlesAutoNextPage else { return }
            content.liveEffectiveCharCount = newOffset
            content.isEffectivelyListening = isEffectivelyListening
            if content.inlineEditRevision != lastHandledInlineEditRevision
                || content.contentResetRevision != lastHandledContentResetRevision {
                return
            }
            if let suppressed = suppressedTelemetryOffset {
                suppressedTelemetryOffset = nil
                if newOffset == suppressed { return }
            }
            guard !isAwaitingOBSStart, !isPreRollActive, !content.isInlineEditing else { return }
            takeSession?.recordProgress(
                characterOffset: effectivePromptCharOffset,
                at: ProcessInfo.processInfo.systemUptime,
                isRetake: false,
                overlayContent: content
            )
        }
        .onChange(of: content.manualMarkerRevision) { _, _ in
            guard handlesAutoNextPage, !isAwaitingOBSStart, !isPreRollActive else { return }
            takeSession?.addManualMarker(
                label: content.lastMarkerLabel,
                at: ProcessInfo.processInfo.systemUptime
            )
        }
        .onChange(of: speechRecognizer.rewindSentenceRevision) { _, _ in
            guard !isAwaitingOBSStart, !isPreRollActive, !isTalkingPoints, !content.isInlineEditing else { return }
            if listeningMode == .wordTracking {
                if handlesAutoNextPage {
                    speechRecognizer.rewindSentence()
                }
            } else {
                let targetOffset = content.promptScript.previousSentenceStartOffset(before: effectivePromptCharOffset)
                timerWordProgress = PromptInlineEditor.displayWordProgress(
                    forPromptOffset: targetOffset,
                    inDisplayWords: words,
                    prompt: content.promptScript
                )
                if handlesAutoNextPage {
                    speechRecognizer.retakeCount += 1
                    speechRecognizer.retakeBannerRevision &+= 1
                }
            }
        }
    }

    @ViewBuilder
    private var fullscreenOBSStatusPill: some View {
        if isAwaitingOBSStart {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 9, height: 9)
                Text("Starting OBS…")
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.12), in: Capsule())
        } else if takeSession?.isOBSAnchored == true {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 9, height: 9)
                Text("OBS REC")
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.12), in: Capsule())
        } else if let warning = takeSession?.obsSyncStatusMessage, !warning.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(warning)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.1), in: Capsule())
        }
    }

    private var fullscreenSmartFitBar: some View {
        let settings = NotchSettings.shared
        let baseSize = settings.externalDisplayFont(forWidth: stageViewportSize.width).pointSize
        let activeFontPt: Int = {
            guard settings.smartTextFitEnabled else { return Int(baseSize.rounded()) }
            let result = SmartTextFitCache.resolve(
                words: words,
                paragraphBreakIndices: content.paragraphBreakBeforeWordIndices,
                baseFontSize: baseSize,
                viewport: stageViewportSize,
                configuration: settings.smartTextFitConfig,
                bounds: .fullscreenDisplay
            )
            return Int(result.fontSize.rounded())
        }()
        let layoutAnim: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.2)

        return HStack(spacing: 6) {
            Button {
                withAnimation(layoutAnim) {
                    settings.applySmartFitForViewport(
                        words: words,
                        paragraphBreakIndices: content.paragraphBreakBeforeWordIndices,
                        baseFontSize: baseSize,
                        viewport: stageViewportSize,
                        bounds: .fullscreenDisplay
                    )
                }
            } label: {
                Label("Fit Text", systemImage: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(DantePalette(colorScheme: .dark).accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Fit Text to camera viewing area")

            Button {
                withAnimation(layoutAnim) {
                    settings.stepCompressSmartTextFit()
                }
            } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 28, height: 28)
                    .background(.white.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Compress text footprint")
            .accessibilityLabel("Compress text footprint")

            Button {
                withAnimation(layoutAnim) {
                    settings.stepExpandSmartTextFit()
                }
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 28, height: 28)
                    .background(.white.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Expand text footprint")
            .accessibilityLabel("Expand text footprint")

            Button {
                content.showSmartFitPopover.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 11, weight: .semibold))
                    Text("\(activeFontPt)pt")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                }
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    (settings.smartTextFitEnabled || content.showSmartFitPopover)
                        ? DantePalette(colorScheme: .dark).accent.opacity(0.35)
                        : Color.white.opacity(0.12),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help("Smart Text Fit settings")
            .accessibilityLabel("Smart Text Fit settings, \(activeFontPt) points")
            .popover(isPresented: $content.showSmartFitPopover, arrowEdge: .bottom) {
                SmartTextFitPopoverView(
                    settings: settings,
                    words: words,
                    paragraphBreakIndices: content.paragraphBreakBeforeWordIndices,
                    baseFontSize: baseSize,
                    viewportSize: stageViewportSize,
                    bounds: .fullscreenDisplay
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.black.opacity(0.55), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
    }

    private var prompterView: some View {
        let settings = NotchSettings.shared
        return GeometryReader { outerGeo in
            let defaultPad = max(40, outerGeo.size.width * 0.08)

            VStack(spacing: 0) {
                Spacer().frame(height: 20)

                if isTalkingPoints, let deck = activeStateSource.talkingPointsDeck {
                    let externalFont = settings.externalDisplayFont(forWidth: outerGeo.size.width)
                    TalkingPointsCardView(
                        deck: deck,
                        activeCardIndex: activeStateSource.activeCardIndex,
                        cardElapsedSeconds: activeStateSource.cardElapsedSeconds,
                        fontSize: externalFont.pointSize,
                        fontFamilyPreset: settings.fontFamilyPreset,
                        textColor: settings.fontColorPreset.color,
                        cueColor: settings.cueColorPreset.color,
                        showNextPreview: settings.talkingPointsShowNextPreview,
                        isInteractive: handlesAutoNextPage && !isPreRollActive && !isAwaitingOBSStart,
                        onPreviousCard: handlesAutoNextPage ? onPreviousCard : nil,
                        onNextCard: handlesAutoNextPage ? onNextCard : nil
                    )
                    .opacity(isPreRollActive ? 0.28 : 1.0)
                    .allowsHitTesting(handlesAutoNextPage && !isPreRollActive)
                    .padding(.horizontal, defaultPad)
                } else {
                    GeometryReader { stageGeo in
                        let baseFont = settings.externalDisplayFont(forWidth: stageGeo.size.width)
                        let fitResult: SmartTextFitResult? = settings.smartTextFitEnabled
                            ? SmartTextFitCache.resolve(
                                words: words,
                                paragraphBreakIndices: content.paragraphBreakBeforeWordIndices,
                                baseFontSize: baseFont.pointSize,
                                viewport: stageGeo.size,
                                configuration: settings.smartTextFitConfig,
                                bounds: .fullscreenDisplay
                            )
                            : nil
                        let effectiveFont = fitResult.map {
                            settings.fontFamilyPreset.font(size: $0.fontSize, weight: .semibold)
                        } ?? baseFont

                        ZStack(alignment: .topLeading) {
                            let scrollView = SpeechScrollView(
                                words: words,
                                highlightedCharCount: effectiveCharCount,
                                font: effectiveFont,
                                highlightColor: settings.fontColorPreset.color,
                                cueColor: settings.cueColorPreset.color,
                                cueUnreadOpacity: settings.cueBrightness.unreadOpacity,
                                cueReadOpacity: settings.cueBrightness.readOpacity,
                                onWordTap: { charOffset in
                                    guard !isAwaitingOBSStart, !isPreRollActive, !isInlineEditingHere else { return }
                                    if listeningMode == .wordTracking {
                                        speechRecognizer.jumpTo(charOffset: charOffset)
                                    } else {
                                        timerWordProgress = wordProgressForCharOffset(charOffset)
                                    }
                                },
                                onManualScroll: { scrolling, newProgress in
                                    guard !isAwaitingOBSStart, !isPreRollActive, !isInlineEditingHere else { return }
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
                                isScrollWheelEnabled: !isInlineEditingHere,
                                promptScript: content.promptScript,
                                contentRevision: content.contentRevision,
                                lineSpacingMultiplier: settings.lineSpacingMultiplier,
                                horizontalMarginPercent: fitResult != nil ? 0 : settings.readingMarginPercent,
                                baseHorizontalInset: fitResult.map { max(12, $0.innerMargin) } ?? defaultPad,
                                minTextColumnWidth: fitResult != nil ? 120 : 260,
                                eyeLineIndicatorStyle: settings.eyeLineIndicatorStyle,
                                emphasizedFont: settings.emphasizedFont(for: effectiveFont),
                                emphasisColor: settings.resolvedEmphasisColor(isDarkSurface: true),
                                isDarkSurface: true,
                                showParagraphDividerDots: settings.showParagraphDividers,
                                lineSpacingOverride: fitResult?.extraLineSpacing,
                                paragraphSpacingOverride: fitResult?.paragraphSpacing,
                                centeredLines: fitResult != nil && settings.smartTextFitCenterText,
                                phoneticHints: settings.showPhoneticHints ? content.phoneticHints : [:],
                                phoneticHintsRevision: settings.showPhoneticHints ? content.phoneticHintsRevision : 0
                            )
                            .id("\(content.currentPageIndex)-\(content.takeRestartRevision)")
                            .opacity(isPreRollActive ? 0.28 : 1.0)
                            .allowsHitTesting(!isPreRollActive && !isInlineEditingHere)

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
                            }

                            if let fitResult, settings.smartTextFitShowGuide, !isPreRollActive {
                                CameraSafeZoneGuideOverlay(
                                    result: fitResult,
                                    preset: settings.smartTextFitLensPreset,
                                    accentColor: DantePalette(colorScheme: .dark).accent,
                                    compact: false
                                )
                            }
                        }
                        .onAppear {
                            if stageGeo.size.width > 1 && stageGeo.size.height > 1 {
                                stageViewportSize = stageGeo.size
                            }
                        }
                        .onChange(of: stageGeo.size) { _, newSize in
                            if newSize.width > 1 && newSize.height > 1 {
                                stageViewportSize = newSize
                            }
                        }
                    }
                }

                Spacer().frame(height: 20)

                HStack(alignment: .center, spacing: 16) {
                    OverlayWaveformLeaf(
                        speechRecognizer: speechRecognizer,
                        progress: isTalkingPoints
                            ? Double(activeStateSource.activeCardIndex + 1) / Double(max(1, activeStateSource.talkingPointsDeck?.cards.count ?? 1))
                            : (totalCharCount > 0 ? Double(effectiveCharCount) / Double(totalCharCount) : 0),
                        activeColor: DantePalette(colorScheme: .dark).accent,
                        inactiveColor: .white.opacity(0.16),
                        maxBars: 30
                    )
                    .frame(width: 240, height: 32)

                    if listeningMode == .wordTracking,
                       settings.showLastSpokenWords {
                        Text(speechRecognizer.lastSpokenText.split(separator: " ").suffix(5).joined(separator: " "))
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.white.opacity(0.5))
                            .lineLimit(1)
                            .truncationMode(.head)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Spacer()
                    }

                    if canShowEditButton {
                        Button {
                            onRequestInlineEdit?()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "pencil.line")
                                    .font(.system(size: 14, weight: .semibold))
                                Text("Edit")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 40)
                            .background(.white.opacity(0.16), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit current line")
                        .help("Edit current line (E / ⌘E)")
                    }

                    if handlesAutoNextPage, let onToggleCameraPreview {
                        let cameraDisabled = isAwaitingOBSStart || isInlineEditingHere
                        Button(action: onToggleCameraPreview) {
                            Image(systemName: content.isCameraPreviewVisible ? "video.fill" : "video")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(content.isCameraPreviewVisible ? .yellow.opacity(0.9) : .white.opacity(0.75))
                                .frame(width: 40, height: 40)
                                .background(content.isCameraPreviewVisible ? .white.opacity(0.24) : .white.opacity(0.15))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(cameraDisabled)
                        .opacity(cameraDisabled ? 0.35 : 1)
                        .accessibilityLabel(content.isCameraPreviewVisible ? "Hide framing preview" : "Show framing preview")
                        .help(content.isCameraPreviewVisible ? "Hide framing preview (⌥⌘K)" : "Show framing preview (⌥⌘K)")
                    }

                    if handlesAutoNextPage || listeningMode != .classic {
                        let isButtonDisabled = isAwaitingOBSStart || (isPreRollActive && onSkipPreRoll == nil)
                        Button {
                            guard !isButtonDisabled else { return }
                            if isPreRollActive {
                                onSkipPreRoll?()
                            } else if let onTogglePause {
                                onTogglePause()
                            } else if listeningMode == .classic {
                                content.isClassicPaused.toggle()
                            } else if speechRecognizer.isListening {
                                speechRecognizer.stop()
                            } else {
                                speechRecognizer.resume()
                            }
                        } label: {
                            let iconName: String = {
                                if isPreRollActive { return "play.fill" }
                                if listeningMode == .classic {
                                    return isClassicPaused ? "play.fill" : "pause.fill"
                                }
                                return speechRecognizer.isListening ? "mic.fill" : "mic.slash.fill"
                            }()
                            let isActive = isPreRollActive || isEffectivelyListening
                            Image(systemName: iconName)
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(isActive ? .yellow.opacity(0.8) : .white.opacity(0.4))
                                .frame(width: 40, height: 40)
                                .background(.white.opacity(0.15))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isButtonDisabled)
                        .opacity(isButtonDisabled ? 0.35 : 1)
                        .accessibilityLabel(
                            isPreRollActive
                                ? "Start now"
                                : (isEffectivelyListening ? "Pause prompter" : "Resume prompter")
                        )
                    }
                }
                .padding(.horizontal, defaultPad)
                .padding(.bottom, 40)
            }
        }
    }

    private var doneView: some View {
        VStack(spacing: 12) {
            if hasNextPage {
                if countdownRemaining > 0 {
                    Text("\(countdownRemaining)")
                        .font(.system(size: 40, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .contentTransition(.numericText())
                        .animation(.easeInOut(duration: 0.3), value: countdownRemaining)
                }
                Button {
                    cancelCountdown()
                    speechRecognizer.shouldAdvancePage = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 28, weight: .bold))
                        Text("Next Page")
                            .font(.system(size: 28, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 16)
                    .background(Color.accentColor)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 60))
                    .foregroundStyle(.green)
                Text("Done!")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .transition(.scale.combined(with: .opacity))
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
}
