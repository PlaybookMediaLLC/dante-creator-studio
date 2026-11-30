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

    func updatePanel() {
        guard let panel else { return }
        let x = screenMidX - visibleWidth / 2
        let y = screenMaxY - visibleHeight
        panel.setFrame(NSRect(x: x, y: y, width: visibleWidth, height: visibleHeight), display: false)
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

    // Page picker
    var pageCount: Int = 1
    var currentPageIndex: Int = 0
    var pagePreviews: [String] = []
    var showPagePicker: Bool = false
    var jumpToPageIndex: Int? = nil

    // Live studio remote telemetry & triggers
    var livePaceWPM: Int = 0
    var livePaceDeltaSeconds: Int = 0
    var liveElapsedSeconds: Int = 0
    var liveEffectiveCharCount: Int = 0
    var isEffectivelyListening: Bool = false
    var manualMarkerRevision: Int = 0
    var lastMarkerLabel: String = "Studio Marker"
    var externalPauseToggleRevision: Int = 0
    var takeRestartRevision: Int = 0
}

@MainActor
class NotchOverlayController: NSObject {
    private let cursorOffset: CGFloat = 8
    private let screenEdgeMargin: CGFloat = 5
    private var panel: NSPanel?
    let speechRecognizer = SpeechRecognizer()
    let overlayContent = OverlayContent()
    let takeSession = TakeSessionController()
    private let takeHistoryStore: TakeHistoryStore
    private let hardwareBridge = HardwareControlBridge()
    var onComplete: (() -> Void)?
    var onSessionEnding: ((UUID?) -> Void)?
    var onNextPage: (() -> Void)?
    private var cancellables = Set<AnyCancellable>()
    private(set) var isDismissing = false
    private var hasNotifiedSessionEnding = false
    private var dismissWorkItem: DispatchWorkItem?
    private var sessionGeneration: UInt64 = 0
    private var activePromptText: String = ""
    private var frameTracker: NotchFrameTracker?
    private var mouseTrackingTimer: AnyCancellable?
    private var cursorTrackingTimer: AnyCancellable?
    private var currentScreenID: UInt32 = 0
    private var stopButtonPanel: NSPanel?
    private var escMonitor: Any?
    private var keepAwakeActivity: NSObjectProtocol?

    init(takeHistoryStore: TakeHistoryStore? = nil) {
        self.takeHistoryStore = takeHistoryStore ?? .shared
        super.init()
    }

    var isActiveSession: Bool {
        panel != nil && !isDismissing
    }

    func show(
        text: String,
        pageIndex: Int = 0,
        hasNextPage: Bool = false,
        targetWPM: Int = ScriptMetrics.defaultWPM,
        scriptID: UUID? = nil,
        scriptTitle: String? = nil,
        anchorTimestamp: TimeInterval? = nil,
        obsAnchored: Bool = false,
        awaitingOBSStart: Bool = false,
        onSessionEnding: ((UUID?) -> Void)? = nil,
        onComplete: (() -> Void)? = nil
    ) {
        let settings = NotchSettings.shared
        let keepWarmLocalModel = settings.listeningMode == .wordTracking && settings.speechEngine == .local

        // Finalize and close any prior active session while its callbacks & takeSession are intact.
        forceClose(releaseLocalModel: !keepWarmLocalModel)

        sessionGeneration &+= 1
        self.isDismissing = false
        self.hasNotifiedSessionEnding = false
        self.onComplete = onComplete
        self.onSessionEnding = onSessionEnding
        self.onNextPage = {
            TextreamService.shared.advanceToNextPage()
        }
        self.activePromptText = text
        observeDismiss()

        // Populate overlay content
        let normalized = splitTextIntoWords(text)
        let promptScript = PromptScript(text)
        let clampedWPM = ScriptMetrics.clampedWPM(targetWPM)
        let resolvedTitle = scriptTitle ?? TextreamService.shared.activeScriptTitle
        overlayContent.words = normalized
        overlayContent.promptScript = promptScript
        overlayContent.paragraphBreakBeforeWordIndices = paragraphBreakWordIndices(in: text)
        overlayContent.totalCharCount = normalized.joined(separator: " ").count
        overlayContent.hasNextPage = hasNextPage
        overlayContent.targetWPM = clampedWPM
        overlayContent.currentPageIndex = pageIndex
        overlayContent.scriptTitle = resolvedTitle
        overlayContent.showPagePicker = false
        overlayContent.jumpToPageIndex = nil
        overlayContent.livePaceWPM = 0
        overlayContent.livePaceDeltaSeconds = 0
        overlayContent.liveElapsedSeconds = 0
        overlayContent.liveEffectiveCharCount = 0
        overlayContent.isEffectivelyListening = !awaitingOBSStart && settings.listeningMode == .classic

        takeSession.beginSession(
            script: promptScript,
            pageIndex: pageIndex,
            scriptID: scriptID,
            scriptTitle: resolvedTitle,
            targetWPM: clampedWPM,
            anchorTimestamp: anchorTimestamp,
            obsAnchored: obsAnchored,
            awaitingOBSStart: awaitingOBSStart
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

        updateKeepAwakeActivity(enabled: settings.keepScreenAwake)

        benchLog("overlay.show", ["mode": settings.overlayMode.rawValue, "words": normalized.count])
        benchAttachProbe(to: panel, label: "overlay") { [weak speechRecognizer] in
            speechRecognizer?.recognizedCharCount ?? 0
        }

        // Word tracking & silence-paused need the microphone; classic does not.
        // Hold recognition while waiting for OBS_WEBSOCKET_OUTPUT_STARTED.
        if !awaitingOBSStart && settings.listeningMode != .classic {
            speechRecognizer.start(with: text)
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

        if NotchSettings.shared.listeningMode != .classic,
           !activePromptText.isEmpty,
           !speechRecognizer.isListening,
           !speechRecognizer.isStarting {
            speechRecognizer.start(with: activePromptText)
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

    func updateContent(text: String, pageIndex: Int, hasNextPage: Bool) {
        activePromptText = text
        let normalized = splitTextIntoWords(text)
        let promptScript = PromptScript(text)

        // Fully reset speech state for new page
        speechRecognizer.recognizedCharCount = 0
        speechRecognizer.shouldDismiss = false
        speechRecognizer.shouldAdvancePage = false
        speechRecognizer.lastSpokenText = ""

        overlayContent.words = normalized
        overlayContent.promptScript = promptScript
        overlayContent.paragraphBreakBeforeWordIndices = paragraphBreakWordIndices(in: text)
        overlayContent.totalCharCount = normalized.joined(separator: " ").count
        overlayContent.hasNextPage = hasNextPage
        overlayContent.currentPageIndex = pageIndex
        overlayContent.showPagePicker = false
        overlayContent.jumpToPageIndex = nil

        takeSession.switchToPage(
            index: pageIndex,
            script: promptScript,
            at: ProcessInfo.processInfo.systemUptime
        )

        let settings = NotchSettings.shared
        if !takeSession.isAwaitingOBSStart && settings.listeningMode != .classic {
            speechRecognizer.start(with: text)
        }
    }

    /// Cleanly restarts the current take from character 0 while keeping any loaded
    /// local GGUF speech model warm in memory.
    func restartCurrentPage(text: String, hasNextPage: Bool) {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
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
        speechRecognizer.shouldDismiss = false
        speechRecognizer.shouldAdvancePage = false

        let normalized = splitTextIntoWords(text)
        let promptScript = PromptScript(text)
        overlayContent.words = normalized
        overlayContent.promptScript = promptScript
        overlayContent.paragraphBreakBeforeWordIndices = paragraphBreakWordIndices(in: text)
        overlayContent.totalCharCount = normalized.joined(separator: " ").count
        overlayContent.hasNextPage = hasNextPage
        overlayContent.showPagePicker = false
        overlayContent.jumpToPageIndex = nil
        overlayContent.livePaceWPM = 0
        overlayContent.livePaceDeltaSeconds = 0
        overlayContent.liveElapsedSeconds = 0
        overlayContent.liveEffectiveCharCount = 0
        overlayContent.isEffectivelyListening = settings.listeningMode == .classic
        overlayContent.takeRestartRevision &+= 1

        takeSession.beginSession(
            script: promptScript,
            pageIndex: overlayContent.currentPageIndex,
            scriptID: takeSession.scriptID,
            scriptTitle: takeSession.scriptTitle,
            targetWPM: takeSession.targetWPM
        )

        if settings.listeningMode != .classic {
            speechRecognizer.start(with: text)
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
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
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
        self.frameTracker = tracker
        self.currentScreenID = screen.displayID

        let overlayView = NotchOverlayView(
            content: overlayContent,
            speechRecognizer: speechRecognizer,
            menuBarHeight: menuBarHeight,
            frameTracker: tracker,
            takeSession: takeSession,
            takeHistoryStore: takeHistoryStore,
            onRequestDismiss: { [weak self] in
                self?.dismiss()
            }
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
        panel.sharingType = NotchSettings.shared.hideFromScreenShare ? .none : .readOnly
        panel.contentView = contentView

        panel.orderFrontRegardless()
        self.panel = panel

        // Start mouse tracking for follow-mouse mode
        if settings.notchDisplayMode == .followMouse {
            startMouseTracking()
        }

        installKeyMonitor()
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
            onRequestDismiss: { [weak self] in
                self?.dismiss()
            }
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
        panel.sharingType = NotchSettings.shared.hideFromScreenShare ? .none : .readOnly
        panel.contentView = contentView

        panel.orderFrontRegardless()
        self.panel = panel

        startCursorTracking()
        installKeyMonitor()
    }

    private func showFullscreen(settings: NotchSettings, screen: NSScreen) {
        let screenFrame = screen.frame

        let fullscreenView = ExternalDisplayView(
            content: overlayContent,
            speechRecognizer: speechRecognizer,
            mirrorAxis: nil,
            handlesAutoNextPage: true,
            takeSession: takeSession,
            takeHistoryStore: takeHistoryStore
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
        panel.sharingType = settings.hideFromScreenShare ? .none : .readOnly
        panel.contentView = contentView
        panel.setFrame(screenFrame, display: true)
        panel.orderFrontRegardless()
        self.panel = panel

        installKeyMonitor()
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
            onRequestDismiss: { [weak self] in
                self?.dismiss()
            }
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
        panel.sharingType = NotchSettings.shared.hideFromScreenShare ? .none : .readOnly
        panel.contentView = contentView

        panel.orderFrontRegardless()
        self.panel = panel

        installKeyMonitor()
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
            isCompletionFreeze: false
        )
        if let result {
            TextreamService.shared.recordLastTake(result.record)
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
        isDismissing = true
        let gen = sessionGeneration
        dismissWorkItem?.cancel()

        _ = finalizeActiveSessionIfNeeded(
            notifyEnding: true,
            obsOutputFilename: obsOutputFilename
        )

        // Trigger the shrink animation
        speechRecognizer.shouldDismiss = true
        speechRecognizer.forceStop()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            self.dismissWorkItem = nil
            self.stopMouseTracking()
            self.stopCursorTracking()
            self.removeStopButton()
            self.removeEscMonitor()
            self.cancellables.removeAll()
            self.panel?.orderOut(nil)
            self.panel = nil
            self.frameTracker = nil
            self.endKeepAwakeActivity()
            self.speechRecognizer.shouldDismiss = false
            self.isDismissing = false
            self.onComplete?()
        }
        dismissWorkItem = workItem
        // Wait for animation, then remove panel
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: workItem)
    }

    func triggerRewindSentence() {
        guard !takeSession.isAwaitingOBSStart else { return }
        if NotchSettings.shared.listeningMode == .wordTracking {
            speechRecognizer.rewindSentence()
        } else {
            speechRecognizer.rewindSentenceRevision &+= 1
        }
    }

    func triggerTogglePause() {
        guard !takeSession.isAwaitingOBSStart else { return }
        if NotchSettings.shared.listeningMode == .classic {
            overlayContent.externalPauseToggleRevision &+= 1
            TextreamService.shared.externalDisplayController.overlayContent.externalPauseToggleRevision &+= 1
        } else if speechRecognizer.isListening {
            speechRecognizer.stop()
        } else {
            speechRecognizer.resume()
        }
    }

    func triggerPause() {
        guard !takeSession.isAwaitingOBSStart else { return }
        if NotchSettings.shared.listeningMode == .classic {
            if overlayContent.isEffectivelyListening {
                overlayContent.externalPauseToggleRevision &+= 1
                TextreamService.shared.externalDisplayController.overlayContent.externalPauseToggleRevision &+= 1
            }
        } else if speechRecognizer.isListening {
            speechRecognizer.stop()
        }
    }

    func triggerResume() {
        guard !takeSession.isAwaitingOBSStart else { return }
        if NotchSettings.shared.listeningMode == .classic {
            if !overlayContent.isEffectivelyListening {
                overlayContent.externalPauseToggleRevision &+= 1
                TextreamService.shared.externalDisplayController.overlayContent.externalPauseToggleRevision &+= 1
            }
        } else if !speechRecognizer.isListening && !speechRecognizer.isStarting {
            speechRecognizer.resume()
        }
    }

    func triggerAdjustSpeed(delta: Double) {
        let next = min(8.0, max(0.5, (NotchSettings.shared.scrollSpeed + delta) * 2.0) / 2.0)
        NotchSettings.shared.scrollSpeed = (next * 2).rounded() / 2
    }

    func triggerDropMarker(label: String = "Studio Marker") {
        guard !takeSession.isAwaitingOBSStart else { return }
        overlayContent.lastMarkerLabel = label
        overlayContent.manualMarkerRevision &+= 1
    }

    private func handleStudioAction(_ action: StudioKeyAction) {
        if takeSession.isAwaitingOBSStart && action != .stop {
            return
        }
        switch action {
        case .togglePause:
            triggerTogglePause()
        case .rewindSentence:
            triggerRewindSentence()
        case .nextPage:
            TextreamService.shared.advanceToNextPage()
        case .previousPage:
            TextreamService.shared.goToPreviousPage()
        case .speedUp:
            triggerAdjustSpeed(delta: 0.5)
        case .speedDown:
            triggerAdjustSpeed(delta: -0.5)
        case .dropMarker:
            triggerDropMarker()
        case .stop:
            if overlayContent.showPagePicker {
                overlayContent.showPagePicker = false
            } else {
                dismiss()
            }
        }
    }

    private func installKeyMonitor() {
        removeEscMonitor()
        hardwareBridge.onAction = { [weak self] action in
            self?.handleStudioAction(action)
        }
        hardwareBridge.start()

        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let bindings = StudioControlBindings.load()
            if let action = bindings.action(forKeyCode: event.keyCode) {
                self.handleStudioAction(action)
                return nil
            }
            return event
        }
    }

    private func forceClose(releaseLocalModel: Bool = true) {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        if panel != nil {
            _ = finalizeActiveSessionIfNeeded(notifyEnding: true)
        }
        stopMouseTracking()
        stopCursorTracking()
        removeStopButton()
        removeEscMonitor()
        cancellables.removeAll()
        if releaseLocalModel {
            speechRecognizer.forceStop()
        } else {
            speechRecognizer.stop()
        }
        speechRecognizer.recognizedCharCount = 0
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
        // Single timer polls all conditions instead of two separate timers
        Timer.publish(every: 0.1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }

                // Check for page advance
                if self.speechRecognizer.shouldAdvancePage {
                    self.speechRecognizer.shouldAdvancePage = false
                    if !self.takeSession.isAwaitingOBSStart {
                        self.onNextPage?()
                    }
                }

                // Check for page jump from page picker
                if let targetIndex = self.overlayContent.jumpToPageIndex {
                    self.overlayContent.jumpToPageIndex = nil
                    if !self.takeSession.isAwaitingOBSStart {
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

    // MARK: - Floating Stop Button

    private func showStopButton(on screen: NSScreen) {
        guard stopButtonPanel == nil else { return }

        let buttonSize: CGFloat = 36
        let margin: CGFloat = 8
        let screenFrame = screen.frame
        let visibleFrame = screen.visibleFrame
        let menuBarBottom = visibleFrame.maxY
        let x = screenFrame.midX - buttonSize / 2
        let y = menuBarBottom - buttonSize - margin

        let stopView = NSHostingView(rootView: StopButtonView { [weak self] in
            self?.dismiss()
        })

        let panel = PrompterPanel(
            contentRect: NSRect(x: x, y: y, width: buttonSize, height: buttonSize),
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
        panel.sharingType = .none
        panel.contentView = stopView
        panel.orderFrontRegardless()
        stopButtonPanel = panel
    }

    private func removeStopButton() {
        stopButtonPanel?.orderOut(nil)
        stopButtonPanel = nil
    }

    private func removeEscMonitor() {
        hardwareBridge.stop()
        if let escMonitor {
            NSEvent.removeMonitor(escMonitor)
        }
        escMonitor = nil
    }
}

// MARK: - Floating Stop Button View

struct StopButtonView: View {
    let onStop: () -> Void

    private let palette = DantePalette(colorScheme: .dark)

    var body: some View {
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
    }
}

struct StudioTakeSummaryView: View {
    let summary: TakeSummary
    var takeRecord: TakeTranscriptRecord? = nil
    let palette: DantePalette
    var isSavedToHistory: Bool = false
    var onRequestExport: ((TakeExportFormat, TakeTranscriptRecord) -> Void)? = nil
    @State private var didCopy = false

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text("\(summary.formattedDuration) · \(summary.averageWPM) WPM")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                if summary.retakeCount > 0 {
                    Text("· \(summary.retakeCount) \(summary.retakeCount == 1 ? "retake" : "retakes")")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                }
            }

            HStack(spacing: 6) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(summary.formattedSummaryText, forType: .string)
                    didCopy = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        didCopy = false
                    }
                } label: {
                    summaryChip(didCopy ? "Copied" : "Copy", accent: didCopy)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy take summary")
                .accessibilityValue(didCopy ? "Copied" : "")

                if let record = takeRecord {
                    if !record.wordTimings.isEmpty {
                        Button {
                            if let onRequestExport {
                                onRequestExport(.srt, record)
                            } else {
                                TextreamService.shared.exportLastTake(format: .srt, record: record)
                            }
                        } label: {
                            summaryChip(".SRT", accent: false)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Export SubRip Captions (.srt)")
                    }

                    if !record.wordTimings.isEmpty || !record.markers.isEmpty {
                        Button {
                            if let onRequestExport {
                                onRequestExport(.fcpxml, record)
                            } else {
                                TextreamService.shared.exportLastTake(format: .fcpxml, record: record)
                            }
                        } label: {
                            summaryChip("FCPXML", accent: false)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Export Final Cut Pro Markers (.fcpxml)")
                    }
                }
            }

            if isSavedToHistory {
                Text("Saved to Takes History")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(palette.textTertiary)
            }
        }
    }

    private func summaryChip(_ title: String, accent: Bool) -> some View {
        HStack(spacing: 4) {
            if accent {
                Circle()
                    .fill(palette.statusSuccess)
                    .frame(width: 6, height: 6)
            }
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(accent ? palette.textPrimary : palette.textSecondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }
}

// MARK: - Notch Blur View (for transparency mode)

struct NotchBlurView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.blendingMode = .behindWindow
        v.material = .hudWindow
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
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
    let onRequestDismiss: (() -> Void)?

    private let palette = DantePalette(colorScheme: .dark)

    private var words: [String] { content.words }
    private var totalCharCount: Int { content.totalCharCount }
    private var hasNextPage: Bool { content.hasNextPage }

    // Animation state - 0.0 = notch size, 1.0 = full size
    @State private var expansion: CGFloat
    @State private var contentVisible: Bool
    @State private var dragStartHeight: CGFloat = -1

    // Timer-based scroll for classic & silence-paused modes
    @State private var timerWordProgress: Double = 0
    @State private var isPaused: Bool = false
    @State private var isUserScrolling: Bool = false

    // Auto next page countdown & hover-pausable completion auto-dismiss
    @State private var countdownRemaining: Int = 0
    @State private var countdownTimer: Timer? = nil
    @State private var autoDismissTask: Task<Void, Never>? = nil
    @State private var isHoveringDoneSummary: Bool = false
    @State private var lastHandledRestartRevision: Int = 0
    @State private var suppressNextZeroOffsetTelemetry: Bool = false
    @State private var showRetakeBadge: Bool = false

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
        onRequestDismiss: (() -> Void)? = nil
    ) {
        self.content = content
        self.speechRecognizer = speechRecognizer
        self.menuBarHeight = menuBarHeight
        self.frameTracker = frameTracker
        self.startExpanded = startExpanded
        self.takeSession = takeSession ?? TakeSessionController()
        self.takeHistoryStore = takeHistoryStore ?? .shared
        self.onRequestDismiss = onRequestDismiss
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

    var isDone: Bool {
        totalCharCount > 0 && effectiveCharCount >= totalCharCount
    }

    // Interpolated values based on expansion
    private var currentTopInset: CGFloat {
        collapsedInset + (topInset - collapsedInset) * expansion
    }

    private var currentBottomRadius: CGFloat {
        8 + (18 - 8) * expansion
    }

    var body: some View {
        GeometryReader { geo in
            let targetHeight = menuBarHeight + NotchSettings.shared.textAreaHeight
            let currentHeight = notchHeight + (targetHeight - notchHeight) * expansion
            let currentWidth = notchWidth + (geo.size.width - notchWidth) * expansion

            ZStack(alignment: .top) {
                notchShellBackground(width: currentWidth, height: currentHeight)

                // Content - appears after container expands
                if contentVisible {
                    VStack(spacing: 0) {
                        notchTopEarBar

                        if content.showPagePicker {
                            pagePickerView
                        } else if isDone && (listeningMode == .wordTracking || hasNextPage) {
                            doneView
                        } else {
                            prompterView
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
        .onChange(of: NotchSettings.shared.textAreaHeight) { _, newHeight in
            frameTracker.visibleHeight = menuBarHeight + newHeight
        }
        .onChange(of: NotchSettings.shared.notchWidth) { _, newWidth in
            frameTracker.visibleWidth = newWidth
        }
        .onAppear {
            content.liveEffectiveCharCount = effectiveCharCount
            content.isEffectivelyListening = isEffectivelyListening
            guard !startExpanded else { return }
            // Phase 1: Expand container with smooth easing
            withAnimation(.easeOut(duration: 0.4)) {
                expansion = 1
            }
            // Phase 2: Show content after container expands
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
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
                if !hasNextPage {
                    if let result = takeSession.finalizeAndPersist(
                        at: ProcessInfo.processInfo.systemUptime,
                        store: takeHistoryStore,
                        isCompletionFreeze: true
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
        // Classic and voice-activated scrolling tick every 50 ms, only while they
        // can move: word tracking and pause used to keep a 20 Hz timer running for
        // nothing (benchmarks/PLAN.md #5). Advances by the real elapsed time.
        .task(id: listeningMode != .wordTracking && !isPaused) {
            guard listeningMode != .wordTracking && !isPaused else { return }
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                let now = ContinuousClock.now
                let dt = Double((now - last).components.attoseconds) / 1e18 + Double((now - last).components.seconds)
                last = now
                guard !isDone, !isUserScrolling, !takeSession.isAwaitingOBSStart else { continue }
                let speed = NotchSettings.shared.scrollSpeed // words per second
                switch listeningMode {
                case .classic:
                    if !isPaused {
                        timerWordProgress += speed * dt
                    }
                case .silencePaused:
                    if !isPaused && speechRecognizer.isListening && speechRecognizer.isSpeaking {
                        timerWordProgress += speed * dt
                    }
                case .wordTracking:
                    break
                }
            }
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
            isPaused = false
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
        .onChange(of: effectiveCharCount) { _, newOffset in
            content.liveEffectiveCharCount = newOffset
            if newOffset == 0 && (suppressNextZeroOffsetTelemetry || content.takeRestartRevision != lastHandledRestartRevision) {
                suppressNextZeroOffsetTelemetry = false
                return
            }
            if newOffset > 0 {
                suppressNextZeroOffsetTelemetry = false
            }
            guard !takeSession.isAwaitingOBSStart else { return }
            takeSession.recordProgress(
                characterOffset: newOffset,
                at: ProcessInfo.processInfo.systemUptime,
                isRetake: false,
                overlayContent: content
            )
        }
        .onChange(of: content.manualMarkerRevision) { _, _ in
            guard !takeSession.isAwaitingOBSStart else { return }
            takeSession.addManualMarker(
                label: content.lastMarkerLabel,
                at: ProcessInfo.processInfo.systemUptime
            )
        }
        .onChange(of: content.externalPauseToggleRevision) { _, _ in
            guard !takeSession.isAwaitingOBSStart else { return }
            isPaused.toggle()
        }
        .onDisappear {
            cancelCountdown()
            cancelAutoDismiss()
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
        if let onRequestDismiss {
            onRequestDismiss()
        } else {
            speechRecognizer.forceStop()
            speechRecognizer.shouldDismiss = true
        }
    }

    private func scheduleAutoDismiss() {
        cancelAutoDismiss()
        let restartRev = content.takeRestartRevision
        autoDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            while !Task.isCancelled && isHoveringDoneSummary {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled,
                  content.takeRestartRevision == restartRev,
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
        guard !takeSession.isAwaitingOBSStart else { return }
        if listeningMode == .wordTracking {
            speechRecognizer.rewindSentence()
        } else {
            let targetOffset = content.promptScript.previousSentenceStartOffset(before: effectiveCharCount)
            timerWordProgress = wordProgressForCharOffset(targetOffset)
            speechRecognizer.retakeCount += 1
            speechRecognizer.retakeBannerRevision &+= 1
        }
    }

    @ViewBuilder
    private func notchShellBackground(width: CGFloat, height: CGFloat) -> some View {
        let isTransparent = NotchSettings.shared.overlayTransparency
        let transparencyOpacity = NotchSettings.shared.overlayTransparencyOpacity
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
        if takeSession.isOBSAnchored {
            let text = NotchSettings.shared.notchWidth >= 420 ? "OBS REC" : "REC"
            return (palette.statusDanger, text, palette.textSecondary)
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
                    .lineLimit(1)
            }
            .padding(.leading, outerPadding)

            Spacer()

            if NotchSettings.shared.showElapsedTime {
                ElapsedTimeView(
                    fontSize: isCompactEar ? 9.5 : 11,
                    color: palette.textSecondary,
                    anchorDate: takeSession.timerAnchorDate,
                    isHolding: takeSession.isAwaitingOBSStart
                )
                .id(content.takeRestartRevision)
                .padding(.trailing, outerPadding)
            }
        }
        .frame(height: menuBarHeight)
    }

    private var isEffectivelyListening: Bool {
        if takeSession.isAwaitingOBSStart {
            return false
        }
        switch listeningMode {
        case .wordTracking, .silencePaused:
            return speechRecognizer.isListening
        case .classic:
            return !isPaused
        }
    }

    private var prompterView: some View {
        VStack(spacing: 0) {
            SpeechScrollView(
                words: words,
                highlightedCharCount: effectiveCharCount,
                font: NotchSettings.shared.font,
                highlightColor: NotchSettings.shared.fontColorPreset.color,
                cueColor: NotchSettings.shared.cueColorPreset.color,
                cueUnreadOpacity: NotchSettings.shared.cueBrightness.unreadOpacity,
                cueReadOpacity: NotchSettings.shared.cueBrightness.readOpacity,
                onWordTap: { charOffset in
                    guard !takeSession.isAwaitingOBSStart else { return }
                    if listeningMode == .wordTracking {
                        speechRecognizer.jumpTo(charOffset: charOffset)
                    } else {
                        timerWordProgress = wordProgressForCharOffset(charOffset)
                    }
                },
                onManualScroll: { scrolling, newProgress in
                    guard !takeSession.isAwaitingOBSStart else { return }
                    isUserScrolling = scrolling
                    if !scrolling {
                        timerWordProgress = max(0, min(Double(words.count), newProgress))
                    }
                },
                smoothScroll: listeningMode != .wordTracking,
                smoothWordProgress: timerWordProgress,
                isListening: isEffectivelyListening,
                readingPosition: NotchSettings.shared.readingPosition,
                paragraphBreakBeforeWordIndices: NotchSettings.shared.showParagraphDividers
                    ? content.paragraphBreakBeforeWordIndices
                    : []
            )
            .id("\(content.currentPageIndex)-\(content.takeRestartRevision)")
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .mask {
                VStack(spacing: 0) {
                    Color.white
                    LinearGradient(
                        colors: [.white, .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: compactControlFadeHeight)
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
        return VStack(spacing: 0) {
            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)
                .padding(.horizontal, 12)

            HStack(alignment: .center, spacing: isNarrow ? 5 : 8) {
                if !takeSession.isAwaitingOBSStart {
                    AudioWaveformProgressView(
                        levels: speechRecognizer.audioLevels,
                        progress: totalCharCount > 0
                            ? Double(effectiveCharCount) / Double(totalCharCount)
                            : 0,
                        activeColor: palette.accent,
                        inactiveColor: Color.white.opacity(0.16),
                        maxBars: isNarrow ? 12 : 18
                    )
                    .frame(width: isNarrow ? 56 : 88, height: 24, alignment: .leading)
                }

                if NotchSettings.shared.showPacingCoach,
                   notchWidth >= 380,
                   !takeSession.isAwaitingOBSStart,
                   let snapshot = takeSession.paceSnapshot,
                   snapshot.rollingWPM > 0 {
                    StudioPaceBadge(snapshot: snapshot, compact: true, palette: palette)
                }

                notchStatusReadout

                HStack(spacing: 4) {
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
        if let error = speechRecognizer.error {
            HStack(spacing: 6) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.statusDanger)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(error)
                if speechRecognizer.permissionSettingsURL != nil {
                    Button("Settings") {
                        speechRecognizer.openPermissionSettings()
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .buttonStyle(.plain)
                }
            }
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

        Button {
            performSentenceRewind()
        } label: {
            StudioOverlayIconButton(
                systemImage: "arrow.counterclockwise",
                isActive: false,
                palette: palette
            )
        }
        .buttonStyle(.plain)
        .disabled(armingLocked)
        .opacity(armingLocked ? 0.35 : 1)
        .accessibilityLabel("Rewind sentence")
        .help("Rewind sentence (←)")

        if content.pageCount > 1 {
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
                .disabled(armingLocked)
                .opacity(armingLocked ? 0.35 : 1)
                .accessibilityLabel("Next page")
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.5)
                        .onEnded { _ in
                            guard !armingLocked else { return }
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
                .disabled(armingLocked)
                .opacity(armingLocked ? 0.35 : 1)
                .accessibilityLabel("Return to first page")
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.5)
                        .onEnded { _ in
                            guard !armingLocked else { return }
                            content.showPagePicker = true
                        }
                )
            }
        }

        if listeningMode == .classic {
            Button {
                isPaused.toggle()
            } label: {
                StudioOverlayIconButton(
                    systemImage: isPaused ? "play.fill" : "pause.fill",
                    isActive: !isPaused && !armingLocked,
                    palette: palette
                )
            }
            .buttonStyle(.plain)
            .disabled(armingLocked)
            .opacity(armingLocked ? 0.35 : 1)
            .accessibilityLabel(isPaused ? "Resume scrolling" : "Pause scrolling")
        } else {
            Button {
                if speechRecognizer.isListening || speechRecognizer.isStarting {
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
            .accessibilityLabel(speechRecognizer.isListening ? "Mute microphone" : "Unmute microphone")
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
                    let isCurrent = i == content.currentPageIndex
                    if !preview.isEmpty {
                        Button {
                            content.jumpToPageIndex = i
                            content.showPagePicker = false
                        } label: {
                            HStack(spacing: 8) {
                                Text("\(i + 1)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(isCurrent ? palette.accent : palette.textPrimary)
                                    .frame(width: 20)
                                Text(preview)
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
                            }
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
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = .hudWindow
        nsView.blendingMode = .behindWindow
        nsView.state = .active
    }
}

// MARK: - Floating Overlay View

struct FloatingOverlayView: View {
    @Bindable var content: OverlayContent
    @Bindable var speechRecognizer: SpeechRecognizer
    let baseHeight: CGFloat
    var followingCursor: Bool = false
    let startExpanded: Bool
    let takeSession: TakeSessionController
    let takeHistoryStore: TakeHistoryStore
    let onRequestDismiss: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }

    private var words: [String] { content.words }
    private var totalCharCount: Int { content.totalCharCount }
    private var hasNextPage: Bool { content.hasNextPage }

    @State private var appeared: Bool

    // Auto-advance countdown for follow-cursor mode (where buttons can't be clicked)
    @State private var countdownRemaining: Int = 0
    @State private var countdownTimer: Timer? = nil
    @State private var autoDismissTask: Task<Void, Never>? = nil
    @State private var isHoveringDoneSummary: Bool = false
    @State private var lastHandledRestartRevision: Int = 0
    @State private var suppressNextZeroOffsetTelemetry: Bool = false

    // Timer-based scroll for classic & silence-paused modes
    @State private var timerWordProgress: Double = 0
    @State private var isPaused: Bool = false
    @State private var isUserScrolling: Bool = false
    @State private var showRetakeBadge: Bool = false

    init(
        content: OverlayContent,
        speechRecognizer: SpeechRecognizer,
        baseHeight: CGFloat,
        followingCursor: Bool = false,
        startExpanded: Bool = false,
        takeSession: TakeSessionController? = nil,
        takeHistoryStore: TakeHistoryStore? = nil,
        onRequestDismiss: (() -> Void)? = nil
    ) {
        self.content = content
        self.speechRecognizer = speechRecognizer
        self.baseHeight = baseHeight
        self.followingCursor = followingCursor
        self.startExpanded = startExpanded
        self.takeSession = takeSession ?? TakeSessionController()
        self.takeHistoryStore = takeHistoryStore ?? .shared
        self.onRequestDismiss = onRequestDismiss
        _appeared = State(initialValue: startExpanded)
    }

    private var listeningMode: ListeningMode {
        NotchSettings.shared.listeningMode
    }

    private var adaptiveHighlightColor: Color {
        let preset = NotchSettings.shared.fontColorPreset
        if colorScheme == .light && preset == .white {
            return palette.textPrimary
        }
        return preset.color
    }

    private var adaptiveCueColor: Color {
        let preset = NotchSettings.shared.cueColorPreset
        if colorScheme == .light && preset == .white {
            return palette.accent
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

    var isDone: Bool {
        totalCharCount > 0 && effectiveCharCount >= totalCharCount
    }

    private var isEffectivelyListening: Bool {
        if takeSession.isAwaitingOBSStart {
            return false
        }
        switch listeningMode {
        case .wordTracking, .silencePaused:
            return speechRecognizer.isListening
        case .classic:
            return !isPaused
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            floatingHeaderBar

            if content.showPagePicker {
                floatingPagePickerView
            } else if isDone && (listeningMode == .wordTracking || hasNextPage) {
                floatingDoneView
            } else {
                floatingPrompterView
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
        .animation(.easeInOut(duration: 0.5), value: isDone)
        .onChange(of: isDone) { _, done in
            if done {
                if listeningMode == .wordTracking {
                    speechRecognizer.stop()
                }
                if !hasNextPage {
                    if let result = takeSession.finalizeAndPersist(
                        at: ProcessInfo.processInfo.systemUptime,
                        store: takeHistoryStore,
                        isCompletionFreeze: true
                    ) {
                        TextreamService.shared.recordLastTake(result.record)
                    }
                    if listeningMode == .wordTracking {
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
        // Classic and voice-activated scrolling tick every 50 ms, only while they
        // can move: word tracking and pause used to keep a 20 Hz timer running for
        // nothing (benchmarks/PLAN.md #5). Advances by the real elapsed time.
        .task(id: listeningMode != .wordTracking && !isPaused) {
            guard listeningMode != .wordTracking && !isPaused else { return }
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                let now = ContinuousClock.now
                let dt = Double((now - last).components.attoseconds) / 1e18 + Double((now - last).components.seconds)
                last = now
                guard !isDone, !isUserScrolling, !takeSession.isAwaitingOBSStart else { continue }
                let speed = NotchSettings.shared.scrollSpeed // words per second
                switch listeningMode {
                case .classic:
                    if !isPaused {
                        timerWordProgress += speed * dt
                    }
                case .silencePaused:
                    if !isPaused && speechRecognizer.isListening && speechRecognizer.isSpeaking {
                        timerWordProgress += speed * dt
                    }
                case .wordTracking:
                    break
                }
            }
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
            isPaused = false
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
        .onChange(of: effectiveCharCount) { _, newOffset in
            content.liveEffectiveCharCount = newOffset
            if newOffset == 0 && (suppressNextZeroOffsetTelemetry || content.takeRestartRevision != lastHandledRestartRevision) {
                suppressNextZeroOffsetTelemetry = false
                return
            }
            if newOffset > 0 {
                suppressNextZeroOffsetTelemetry = false
            }
            guard !takeSession.isAwaitingOBSStart else { return }
            takeSession.recordProgress(
                characterOffset: newOffset,
                at: ProcessInfo.processInfo.systemUptime,
                isRetake: false,
                overlayContent: content
            )
        }
        .onChange(of: content.manualMarkerRevision) { _, _ in
            guard !takeSession.isAwaitingOBSStart else { return }
            takeSession.addManualMarker(
                label: content.lastMarkerLabel,
                at: ProcessInfo.processInfo.systemUptime
            )
        }
        .onChange(of: content.externalPauseToggleRevision) { _, _ in
            guard !takeSession.isAwaitingOBSStart else { return }
            isPaused.toggle()
        }
        .onDisappear {
            cancelCountdown()
            cancelAutoDismiss()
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
        if let onRequestDismiss {
            onRequestDismiss()
        } else {
            speechRecognizer.forceStop()
            speechRecognizer.shouldDismiss = true
        }
    }

    private func scheduleAutoDismiss() {
        cancelAutoDismiss()
        let restartRev = content.takeRestartRevision
        autoDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            while !Task.isCancelled && isHoveringDoneSummary {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled,
                  content.takeRestartRevision == restartRev,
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
        guard !takeSession.isAwaitingOBSStart else { return }
        if listeningMode == .wordTracking {
            speechRecognizer.rewindSentence()
        } else {
            let targetOffset = content.promptScript.previousSentenceStartOffset(before: effectiveCharCount)
            timerWordProgress = wordProgressForCharOffset(targetOffset)
            speechRecognizer.retakeCount += 1
            speechRecognizer.retakeBannerRevision &+= 1
        }
    }

    @ViewBuilder
    private var floatingShellBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        if NotchSettings.shared.floatingGlassEffect {
            ZStack {
                GlassEffectView()
                shape
                    .fill(
                        (palette.isDark ? palette.canvasBackground : Color.white)
                            .opacity(NotchSettings.shared.glassOpacity)
                    )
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
        if takeSession.isOBSAnchored {
            return (palette.statusDanger, "OBS REC", palette.textSecondary)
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

                if content.pageCount > 1 {
                    Text("Page \(content.currentPageIndex + 1) / \(content.pageCount)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.textTertiary)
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
                        isHolding: takeSession.isAwaitingOBSStart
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
        VStack(spacing: 0) {
            SpeechScrollView(
                words: words,
                highlightedCharCount: effectiveCharCount,
                font: NotchSettings.shared.font,
                highlightColor: adaptiveHighlightColor,
                cueColor: adaptiveCueColor,
                cueUnreadOpacity: NotchSettings.shared.cueBrightness.unreadOpacity,
                cueReadOpacity: NotchSettings.shared.cueBrightness.readOpacity,
                onWordTap: { charOffset in
                    guard !takeSession.isAwaitingOBSStart else { return }
                    if listeningMode == .wordTracking {
                        speechRecognizer.jumpTo(charOffset: charOffset)
                    } else {
                        timerWordProgress = wordProgressForCharOffset(charOffset)
                    }
                },
                onManualScroll: { scrolling, newProgress in
                    guard !takeSession.isAwaitingOBSStart else { return }
                    isUserScrolling = scrolling
                    if !scrolling {
                        timerWordProgress = max(0, min(Double(words.count), newProgress))
                    }
                },
                smoothScroll: listeningMode != .wordTracking,
                smoothWordProgress: timerWordProgress,
                isListening: isEffectivelyListening,
                readingPosition: NotchSettings.shared.readingPosition,
                paragraphBreakBeforeWordIndices: NotchSettings.shared.showParagraphDividers
                    ? content.paragraphBreakBeforeWordIndices
                    : []
            )
            .id("\(content.currentPageIndex)-\(content.takeRestartRevision)")
            .padding(.horizontal, 16)
            .padding(.top, 10)

            floatingBottomControlDock
        }
    }

    private var floatingBottomControlDock: some View {
        let isNarrow = NotchSettings.shared.notchWidth < 380
        return VStack(spacing: 0) {
            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            HStack(alignment: .center, spacing: isNarrow ? 6 : 8) {
                if !takeSession.isAwaitingOBSStart {
                    AudioWaveformProgressView(
                        levels: speechRecognizer.audioLevels,
                        progress: totalCharCount > 0
                            ? Double(effectiveCharCount) / Double(totalCharCount)
                            : 0,
                        activeColor: palette.accent,
                        inactiveColor: palette.borderStrong,
                        maxBars: isNarrow ? 16 : 26
                    )
                    .frame(width: isNarrow ? 80 : 128, height: 24, alignment: .leading)
                }

                floatingStatusReadout

                HStack(spacing: 4) {
                    floatingControlButtons
                }
            }
            .frame(height: 28)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(palette.surface.opacity(NotchSettings.shared.floatingGlassEffect ? 0.65 : 1.0))
        }
    }

    @ViewBuilder
    private var floatingStatusReadout: some View {
        if let error = speechRecognizer.error {
            HStack(spacing: 6) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.statusDanger)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(error)
                if speechRecognizer.permissionSettingsURL != nil {
                    Button("Settings") {
                        speechRecognizer.openPermissionSettings()
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .buttonStyle(.plain)
                }
            }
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

        if !followingCursor {
            Button {
                performSentenceRewind()
            } label: {
                StudioOverlayIconButton(
                    systemImage: "arrow.counterclockwise",
                    isActive: false,
                    palette: palette,
                    surfaceOverride: palette.elevatedSurface
                )
            }
            .buttonStyle(.plain)
            .disabled(armingLocked)
            .opacity(armingLocked ? 0.35 : 1)
            .accessibilityLabel("Rewind sentence")
            .help("Rewind sentence (←)")
        }

        if !followingCursor && content.pageCount > 1 {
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
                .disabled(armingLocked)
                .opacity(armingLocked ? 0.35 : 1)
                .accessibilityLabel("Next page")
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.5)
                        .onEnded { _ in
                            guard !armingLocked else { return }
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
                .disabled(armingLocked)
                .opacity(armingLocked ? 0.35 : 1)
                .accessibilityLabel("Return to first page")
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.5)
                        .onEnded { _ in
                            guard !armingLocked else { return }
                            content.showPagePicker = true
                        }
                )
            }
        }

        if !followingCursor {
            if listeningMode == .classic {
                Button {
                    isPaused.toggle()
                } label: {
                    StudioOverlayIconButton(
                        systemImage: isPaused ? "play.fill" : "pause.fill",
                        isActive: !isPaused && !armingLocked,
                        palette: palette,
                        surfaceOverride: palette.elevatedSurface
                    )
                }
                .buttonStyle(.plain)
                .disabled(armingLocked)
                .opacity(armingLocked ? 0.35 : 1)
                .accessibilityLabel(isPaused ? "Resume scrolling" : "Pause scrolling")
            } else {
                Button {
                    if speechRecognizer.isListening || speechRecognizer.isStarting {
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
                .accessibilityLabel(speechRecognizer.isListening ? "Mute microphone" : "Unmute microphone")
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
                    let isCurrent = i == content.currentPageIndex
                    if !preview.isEmpty {
                        Button {
                            content.jumpToPageIndex = i
                            content.showPagePicker = false
                        } label: {
                            HStack(spacing: 10) {
                                Text("\(i + 1)")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(isCurrent ? palette.accent : palette.textPrimary)
                                    .frame(width: 24)
                                Text(preview)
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
                            }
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
