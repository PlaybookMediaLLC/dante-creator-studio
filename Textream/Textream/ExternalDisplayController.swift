//
//  ExternalDisplayController.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import AppKit
import SwiftUI
import Combine

class ExternalDisplayController {
    private var panel: NSPanel?
    private var cancellables = Set<AnyCancellable>()
    private var dismissWorkItem: DispatchWorkItem?
    let overlayContent = OverlayContent()

    /// Find the target external screen based on saved screen ID, or first non-main screen
    func targetScreen() -> NSScreen? {
        let settings = NotchSettings.shared
        let screens = NSScreen.screens.filter { $0 != NSScreen.main }
        guard !screens.isEmpty else { return nil }

        // Try to find saved screen
        if settings.externalScreenID != 0 {
            if let match = screens.first(where: { $0.displayID == settings.externalScreenID }) {
                return match
            }
        }
        return screens.first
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
        overlayContent.sessionRevision &+= 1
        overlayContent.isClassicPaused = preRollSource?.isClassicPaused ?? false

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

    var isShowing: Bool {
        panel != nil
    }

    func cancelPendingDismiss() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
    }

    func dismiss() {
        cancelPendingDismiss()
        panel?.orderOut(nil)
        panel = nil
        cancellables.removeAll()
        overlayContent.preRollRemaining = 0
        overlayContent.preRollTotal = 0
        overlayContent.isClassicPaused = false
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
    @Bindable var content: OverlayContent
    @Bindable var speechRecognizer: SpeechRecognizer
    let mirrorAxis: MirrorAxis?
    let handlesAutoNextPage: Bool
    var takeSession: TakeSessionController? = nil
    var takeHistoryStore: TakeHistoryStore? = nil
    var preRollSource: OverlayContent? = nil
    var onSkipPreRoll: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    private var activeStateSource: OverlayContent {
        preRollSource ?? content
    }

    private var isPreRollActive: Bool {
        activeStateSource.isPreRollActive
    }

    private var isClassicPaused: Bool {
        activeStateSource.isClassicPaused
    }

    private var words: [String] { content.words }
    private var totalCharCount: Int { content.totalCharCount }
    private var hasNextPage: Bool { content.hasNextPage }

    // Timer-based scroll for classic & silence-paused modes
    @State private var timerWordProgress: Double = 0
    @State private var isUserScrolling: Bool = false
    @State private var countdownRemaining: Int = 0
    @State private var countdownTimer: Timer? = nil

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

    var isDone: Bool {
        totalCharCount > 0 && effectiveCharCount >= totalCharCount
    }

    private var isEffectivelyListening: Bool {
        guard !isAwaitingOBSStart, !isPreRollActive else { return false }
        switch listeningMode {
        case .wordTracking, .silencePaused:
            return speechRecognizer.isListening
        case .classic:
            return !isClassicPaused
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if isDone && (listeningMode == .wordTracking || hasNextPage) {
                doneView
            } else {
                prompterView
            }

            if isPreRollActive {
                StudioPreRollOverlayView(
                    remaining: activeStateSource.preRollRemaining,
                    total: activeStateSource.preRollTotal,
                    palette: DantePalette(colorScheme: .dark),
                    showsControls: onSkipPreRoll != nil,
                    announcesBeats: preRollSource == nil,
                    onSkip: onSkipPreRoll,
                    onCancel: onDismiss
                )
            }
        }
        .overlay(alignment: .topLeading) {
            if handlesAutoNextPage {
                fullscreenOBSStatusPill
                    .padding(.top, 20)
                    .padding(.leading, 40)
            }
        }
        .overlay(alignment: .topTrailing) {
            if NotchSettings.shared.showElapsedTime {
                ElapsedTimeView(
                    fontSize: 24,
                    anchorDate: takeSession?.timerAnchorDate,
                    isHolding: isAwaitingOBSStart,
                    isRunning: !isPreRollActive
                )
                .id(content.takeRestartRevision)
                .padding(.top, 20)
                .padding(.trailing, 40)
            }
        }
        .scaleEffect(x: mirrorAxis?.scaleX ?? 1, y: mirrorAxis?.scaleY ?? 1)
        .animation(.easeInOut(duration: 0.5), value: isDone)
        .onChange(of: isDone) { _, done in
            if done {
                if listeningMode == .wordTracking {
                    speechRecognizer.stop()
                }
                if handlesAutoNextPage {
                    if hasNextPage {
                        if NotchSettings.shared.autoNextPage {
                            startCountdown()
                        }
                    } else if let result = takeSession?.finalizeAndPersist(
                        at: ProcessInfo.processInfo.systemUptime,
                        store: takeHistoryStore ?? .shared,
                        isCompletionFreeze: true
                    ) {
                        TextreamService.shared.recordLastTake(result.record)
                    }
                }
            } else {
                cancelCountdown()
            }
        }
        .onDisappear {
            cancelCountdown()
        }
        // Classic and voice-activated scrolling tick every 50 ms, only while they
        // can move: word tracking, pre-roll, and pause do not spin a timer
        // (benchmarks/PLAN.md #5). Advances by the real elapsed time.
        .task(id: listeningMode != .wordTracking && !isAwaitingOBSStart && !isPreRollActive && !isClassicPaused) {
            guard listeningMode != .wordTracking && !isAwaitingOBSStart && !isPreRollActive && !isClassicPaused else { return }
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                let now = ContinuousClock.now
                let dt = Double((now - last).components.attoseconds) / 1e18 + Double((now - last).components.seconds)
                last = now
                guard !isDone, !isUserScrolling, !isAwaitingOBSStart, !isPreRollActive, !isClassicPaused else { continue }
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
        .onChange(of: effectiveCharCount) { _, newOffset in
            guard handlesAutoNextPage else { return }
            content.liveEffectiveCharCount = newOffset
            content.isEffectivelyListening = isEffectivelyListening
            guard !isAwaitingOBSStart, !isPreRollActive else { return }
            takeSession?.recordProgress(
                characterOffset: newOffset,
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
            guard !isAwaitingOBSStart, !isPreRollActive else { return }
            if listeningMode == .wordTracking {
                if handlesAutoNextPage {
                    speechRecognizer.rewindSentence()
                }
            } else {
                let targetOffset = content.promptScript.previousSentenceStartOffset(before: effectiveCharCount)
                timerWordProgress = wordProgressForCharOffset(targetOffset)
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

    private var prompterView: some View {
        GeometryReader { geo in
            let settings = NotchSettings.shared
            let externalFont = settings.externalDisplayFont(forWidth: geo.size.width)
            let hPad = max(40, geo.size.width * 0.08)

            VStack(spacing: 0) {
                Spacer().frame(height: 20)

                SpeechScrollView(
                    words: words,
                    highlightedCharCount: effectiveCharCount,
                    font: externalFont,
                    highlightColor: settings.fontColorPreset.color,
                    cueColor: settings.cueColorPreset.color,
                    cueUnreadOpacity: settings.cueBrightness.unreadOpacity,
                    cueReadOpacity: settings.cueBrightness.readOpacity,
                    onWordTap: { charOffset in
                        guard !isAwaitingOBSStart, !isPreRollActive else { return }
                        if listeningMode == .wordTracking {
                            speechRecognizer.jumpTo(charOffset: charOffset)
                        } else {
                            timerWordProgress = wordProgressForCharOffset(charOffset)
                        }
                    },
                    onManualScroll: { scrolling, newProgress in
                        guard !isAwaitingOBSStart, !isPreRollActive else { return }
                        isUserScrolling = scrolling
                        if !scrolling {
                            timerWordProgress = max(0, min(Double(words.count), newProgress))
                        }
                    },
                    smoothScroll: listeningMode != .wordTracking,
                    smoothWordProgress: timerWordProgress,
                    isListening: isEffectivelyListening,
                    readingPosition: settings.readingPosition,
                    paragraphBreakBeforeWordIndices: settings.showParagraphDividers
                        ? content.paragraphBreakBeforeWordIndices
                        : [],
                    promptScript: content.promptScript,
                    contentRevision: content.contentRevision,
                    lineSpacingMultiplier: settings.lineSpacingMultiplier,
                    horizontalMarginPercent: settings.readingMarginPercent,
                    baseHorizontalInset: hPad,
                    minTextColumnWidth: 260,
                    eyeLineIndicatorStyle: settings.eyeLineIndicatorStyle,
                    emphasizedFont: settings.emphasizedFont(for: externalFont),
                    emphasisColor: settings.resolvedEmphasisColor(isDarkSurface: true),
                    isDarkSurface: true
                )
                .id("\(content.currentPageIndex)-\(content.takeRestartRevision)")
                .opacity(isPreRollActive ? 0.28 : 1.0)
                .allowsHitTesting(!isPreRollActive)

                Spacer().frame(height: 20)

                HStack(alignment: .center, spacing: 16) {
                    AudioWaveformProgressView(
                        levels: speechRecognizer.audioLevels,
                        progress: totalCharCount > 0
                            ? Double(effectiveCharCount) / Double(totalCharCount)
                            : 0
                    )
                    .frame(width: 240, height: 32)

                    if listeningMode == .wordTracking,
                       NotchSettings.shared.showLastSpokenWords {
                        Text(speechRecognizer.lastSpokenText.split(separator: " ").suffix(5).joined(separator: " "))
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.white.opacity(0.5))
                            .lineLimit(1)
                            .truncationMode(.head)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Spacer()
                    }

                    if listeningMode != .classic {
                        let isButtonDisabled = isAwaitingOBSStart || (isPreRollActive && onSkipPreRoll == nil)
                        Button {
                            guard !isButtonDisabled else { return }
                            if isPreRollActive {
                                onSkipPreRoll?()
                            } else if speechRecognizer.isListening {
                                speechRecognizer.stop()
                            } else {
                                speechRecognizer.resume()
                            }
                        } label: {
                            Image(systemName: isPreRollActive
                                  ? "play.fill"
                                  : (speechRecognizer.isListening ? "mic.fill" : "mic.slash.fill"))
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle((isPreRollActive || speechRecognizer.isListening) ? .yellow.opacity(0.8) : .white.opacity(0.4))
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
                                : (speechRecognizer.isListening ? "Pause voice tracking" : "Resume voice tracking")
                        )
                    }
                }
                .padding(.horizontal, hPad)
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
