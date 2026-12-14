//
//  SettingsView.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import SwiftUI
import AppKit
import Speech
import Combine

// MARK: - Preview Panel Controller

class NotchPreviewController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<NotchPreviewContent>?
    private var originalFrame: NSRect?
    private var cursorTimer: AnyCancellable?
    private var trackingSettings: NotchSettings?
    private var previewLibrary: ScriptLibraryStore?
    private var previewMenuBarHeight: CGFloat = 0
    private var animationToken: UInt64 = 0

    func updateAppearance(_ appearance: AppAppearance) {
        let nsAppearance = appearance.nsAppearance
        hostingView?.appearance = nsAppearance
        panel?.appearance = nsAppearance
    }

    func show(settings: NotchSettings, library: ScriptLibraryStore? = nil) {
        // If panel already exists, refresh appearance (and rootView if library changed) and re-show it
        if let panel {
            if let library, library !== previewLibrary {
                previewLibrary = library
                hostingView?.rootView = NotchPreviewContent(
                    settings: settings,
                    menuBarHeight: previewMenuBarHeight,
                    library: library
                )
            }
            updateAppearance(settings.appAppearance)
            panel.orderFront(nil)
            return
        }

        guard let screen = NSScreen.main else { return }
        let screenFrame = screen.frame
        let visibleFrame = screen.visibleFrame
        let menuBarHeight = screenFrame.maxY - visibleFrame.maxY
        previewMenuBarHeight = menuBarHeight
        previewLibrary = library

        let maxWidth = NotchSettings.maxWidth
        let maxHeight = menuBarHeight + NotchSettings.maxHeight + 40

        let xPosition = screenFrame.midX - maxWidth / 2
        let yPosition = screenFrame.maxY - maxHeight

        let content = NotchPreviewContent(
            settings: settings,
            menuBarHeight: menuBarHeight,
            library: library
        )
        let hostingView = NSHostingView(rootView: content)
        hostingView.appearance = settings.appAppearance.nsAppearance
        self.hostingView = hostingView

        let panel = NSPanel(
            contentRect: NSRect(x: xPosition, y: yPosition, width: maxWidth, height: maxHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = settings.appAppearance.nsAppearance
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.contentView = hostingView
        panel.orderFront(nil)
        self.panel = panel
    }

    func hide() {
        animationToken &+= 1
        stopCursorTracking()
        panel?.orderOut(nil)
    }

    func dismiss() {
        animationToken &+= 1
        stopCursorTracking()
        panel?.orderOut(nil)
        panel = nil
        hostingView = nil
        originalFrame = nil
        trackingSettings = nil
        previewLibrary = nil
    }

    var isAtCursor: Bool { originalFrame != nil }

    func animateToCursor(settings: NotchSettings) {
        guard let panel else { return }
        if originalFrame == nil {
            originalFrame = panel.frame
        }
        trackingSettings = settings
        animationToken &+= 1
        let expectedToken = animationToken

        // Animate to cursor, then start continuous tracking only if not cancelled
        let target = cursorFrame(for: panel, settings: settings)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.5
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(target, display: true)
        }, completionHandler: { [weak self] in
            guard let self, self.animationToken == expectedToken, self.panel != nil else { return }
            self.startCursorTracking()
        })
    }

    func animateFromCursor() {
        animationToken &+= 1
        stopCursorTracking()
        guard let panel, let originalFrame else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.5
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(originalFrame, display: true)
        }
        self.originalFrame = nil
        self.trackingSettings = nil
    }

    private func cursorFrame(for panel: NSPanel, settings: NotchSettings) -> NSRect {
        let mouse = NSEvent.mouseLocation
        let cursorOffset: CGFloat = 8
        let screenEdgeMargin: CGFloat = 5
        let floatingTopPadding: CGFloat = 14
        let floatingVerticalOffset: CGFloat = 60
        let maxWidth = panel.frame.width
        let notchWidth = settings.notchWidth
        let panelHeight = panel.frame.height
        let visibleHeight = floatingTopPadding + settings.textAreaHeight
        let horizontalInset = (maxWidth - notchWidth) / 2

        var visibleLeft = mouse.x + cursorOffset
        var visibleBottom = mouse.y - visibleHeight

        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? panel.screen
            ?? NSScreen.main {
            let screenFrame = screen.frame
            let minimumVisibleLeft = screenFrame.minX + screenEdgeMargin
            let maximumVisibleLeft = max(
                minimumVisibleLeft,
                screenFrame.maxX - notchWidth - screenEdgeMargin
            )
            visibleLeft = min(max(visibleLeft, minimumVisibleLeft), maximumVisibleLeft)
            visibleBottom = max(visibleBottom, screenFrame.minY + screenEdgeMargin)
        }

        let panelX = visibleLeft - horizontalInset
        let panelY = visibleBottom - (panelHeight - floatingVerticalOffset - visibleHeight)
        return NSRect(x: panelX, y: panelY, width: maxWidth, height: panelHeight)
    }

    private func startCursorTracking() {
        cursorTimer?.cancel()
        cursorTimer = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.updatePreviewPosition()
            }
    }

    private func stopCursorTracking() {
        cursorTimer?.cancel()
        cursorTimer = nil
    }

    private func updatePreviewPosition() {
        guard let panel, let settings = trackingSettings else { return }
        let target = cursorFrame(for: panel, settings: settings)
        panel.setFrame(target, display: false)
    }
}

struct NotchPreviewContent: View {
    @Bindable var settings: NotchSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    let menuBarHeight: CGFloat
    var library: ScriptLibraryStore? = nil

    private var darkPalette: DantePalette { DantePalette(colorScheme: .dark) }
    private var usesDarkFloatingGlass: Bool { settings.floatingGlassEffect && !reduceTransparency }
    private var floatingPalette: DantePalette {
        DantePalette(colorScheme: usesDarkFloatingGlass ? .dark : colorScheme)
    }

    static let previewText = """
    Good morning, and thank you for being here. [smile]

    Today I want to share a simple idea in Dante: clear communication begins when we **slow down** and connect with one person at a time. The words matter, but the space between them matters too. [pause]

    Take a breath, look into the camera, and let **each sentence land**. [look at camera] When we speak with calm and purpose, even a complex walkthrough in DaVinci Resolve becomes easier to understand.

    So keep your pace steady, trust the story, and bring the message home. Thank you for listening. [nod]
    """
    static let previewScript = PromptScript(previewText)
    private static let previewWords = previewScript.words.map(\.text)
    private static let paragraphBreaks = paragraphBreakWordIndices(in: previewText)
    private static let wordTrackingAnchorWordIndex = 18
    private static let highlightedCount: Int = {
        guard wordTrackingAnchorWordIndex < previewScript.words.count else {
            return previewScript.characterCount
        }
        return previewScript.words[wordTrackingAnchorWordIndex].characterRange.lowerBound
    }()

    @State private var previewWordProgress = 0.0
    @State private var previewCycle = 0
    private let scrollTimer = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    // Phase 1: corners flatten (0=concave, 1=squared)
    @State private var cornerPhase: CGFloat = 0
    // Phase 2: detach from top (0=stuck to top, 1=moved down + rounded)
    @State private var offsetPhase: CGFloat = 0
    @State private var modeTransitionTask: Task<Void, Never>?
    @State private var cachedPhoneticHints: [Int: String]
    @State private var cachedPhoneticHintsRevision: Int = 1

    init(settings: NotchSettings, menuBarHeight: CGFloat, library: ScriptLibraryStore? = nil) {
        self.settings = settings
        self.menuBarHeight = menuBarHeight
        self.library = library
        _cachedPhoneticHints = State(
            initialValue: SettingsPhoneticPreviewSample.resolvedHints(
                for: Self.previewScript,
                showPhoneticHints: settings.showPhoneticHints,
                userDictionary: library?.pronunciationDictionary
            )
        )
    }

    private func refreshCachedPhoneticHints() {
        let updated = SettingsPhoneticPreviewSample.resolvedHints(
            for: Self.previewScript,
            showPhoneticHints: settings.showPhoneticHints,
            userDictionary: library?.pronunciationDictionary
        )
        guard updated != cachedPhoneticHints else { return }
        cachedPhoneticHints = updated
        cachedPhoneticHintsRevision &+= 1
    }

    private var readingPreviewLayoutIdentity: String {
        [
            settings.listeningMode.rawValue,
            settings.fontFamilyPreset.rawValue,
            "\(Int(settings.teleprompterFontSize.rounded()))",
            settings.showParagraphDividers ? "dividers" : "continuous"
        ].joined(separator: "|")
    }

    private var previewHighlightColor: Color {
        if settings.overlayMode == .floating && colorScheme == .light && settings.fontColorPreset == .white {
            return floatingPalette.textPrimary
        }
        return settings.fontColorPreset.color
    }

    private var previewCueColor: Color {
        if settings.overlayMode == .floating && colorScheme == .light && settings.cueColorPreset == .white {
            return floatingPalette.accent
        }
        return settings.cueColorPreset.color
    }

    private static let previewTalkingPointsDeck = TalkingPointsParser.parse(
        """
        ## Hook [0:20]
        - Lead with the takeaway first [smile]
          - Keep eye contact with the lens
          - Pause before revealing the demo
        - Show the three-step workflow [0:25]
        """,
        targetWPM: ScriptMetrics.defaultWPM,
        defaultCardSeconds: 20
    )

    var body: some View {
        GeometryReader { geo in
            let topPadding = menuBarHeight * (1 - offsetPhase) + 28 * offsetPhase
            let contentHeight = topPadding + settings.textAreaHeight
            let currentWidth = settings.notchWidth
            let yOffset = 60 * offsetPhase
            let isPinned = settings.overlayMode == .pinned
            let activePalette = isPinned ? darkPalette : floatingPalette
            let isDarkPreviewSurface = isPinned ? true : floatingPalette.isDark
            let pinnedBottomChromeHeight: CGFloat = isPinned ? 44 : 0
            let outerHorizontalPadding: CGFloat = isPinned ? 16 : 0
            let textHorizontalPadding: CGFloat = isPinned ? 12 : 16
            let textTopPadding: CGFloat = isPinned ? 6 : 10

            ZStack(alignment: .top) {
                // Shape: concave corners flatten via cornerPhase, then cross-fade to rounded via offsetPhase
                let isTransparent = settings.overlayTransparency && settings.overlayMode == .pinned && !reduceTransparency
                let clampedTransparency = min(NotchSettings.maxOverlayTransparencyOpacity, settings.overlayTransparencyOpacity)
                let islandShape = DynamicIslandShape(
                    topInset: 16 * (1 - cornerPhase),
                    bottomRadius: 18
                )
                ZStack {
                    if isTransparent {
                        NotchBlurView()
                            .clipShape(islandShape)
                        islandShape
                            .fill(darkPalette.sidebarBackground.opacity(1.0 - clampedTransparency))
                    } else {
                        islandShape
                            .fill(darkPalette.sidebarBackground)
                    }
                    islandShape
                        .stroke(Color.white.opacity(0.11), lineWidth: 1)
                }
                .opacity(Double(1 - offsetPhase))
                .frame(width: currentWidth, height: contentHeight)

                let floatingShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                ZStack {
                    if usesDarkFloatingGlass {
                        GlassEffectView()
                        floatingShape
                            .fill(Color.black.opacity(max(NotchSettings.minGlassScrimOpacity, settings.glassOpacity)))
                    } else {
                        floatingShape
                            .fill(floatingPalette.canvasBackground)
                    }
                }
                .clipShape(floatingShape)
                .overlay(
                    floatingShape
                        .strokeBorder(floatingPalette.borderStrong, lineWidth: 1)
                )
                .opacity(Double(offsetPhase))
                .frame(width: currentWidth, height: contentHeight)

                VStack(spacing: 0) {
                    HStack {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(activePalette.accent)
                                .frame(width: 6, height: 6)
                            Text("LIVE")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(activePalette.textSecondary)
                                .tracking(0.6)
                        }
                        .padding(.leading, 12)

                        Spacer()

                        if settings.showElapsedTime {
                            ElapsedTimeView(fontSize: 11, color: activePalette.textSecondary)
                                .padding(.trailing, 12)
                        }
                    }
                    .frame(height: topPadding)

                    if settings.displayMode == .talkingPoints {
                        TalkingPointsCardView(
                            deck: Self.previewTalkingPointsDeck,
                            activeCardIndex: 0,
                            cardElapsedSeconds: 6,
                            fontSize: settings.teleprompterFontSize,
                            fontFamilyPreset: settings.fontFamilyPreset,
                            textColor: previewHighlightColor,
                            cueColor: previewCueColor,
                            showNextPreview: settings.talkingPointsShowNextPreview,
                            isInteractive: false
                        )
                    } else {
                        SpeechScrollView(
                            words: Self.previewWords,
                            highlightedCharCount: settings.listeningMode == .wordTracking
                                ? Self.highlightedCount
                                : Self.previewScript.characterCount,
                            font: settings.font,
                            highlightColor: previewHighlightColor,
                            cueColor: previewCueColor,
                            cueUnreadOpacity: settings.cueBrightness.unreadOpacity,
                            cueReadOpacity: settings.cueBrightness.readOpacity,
                            smoothScroll: settings.listeningMode != .wordTracking,
                            smoothWordProgress: previewWordProgress,
                            isListening: true,
                            readingPosition: settings.readingPosition,
                            readingPositionTransitionDuration: reduceMotion ? 0 : 0.28,
                            paragraphBreakBeforeWordIndices: settings.showParagraphDividers
                                ? Self.paragraphBreaks
                                : [],
                            promptScript: Self.previewScript,
                            lineSpacingMultiplier: settings.lineSpacingMultiplier,
                            horizontalMarginPercent: settings.readingMarginPercent,
                            baseHorizontalInset: textHorizontalPadding,
                            minTextColumnWidth: 160,
                            eyeLineIndicatorStyle: settings.eyeLineIndicatorStyle,
                            emphasizedFont: settings.emphasizedFont,
                            emphasisColor: settings.resolvedEmphasisColor(
                                isDarkSurface: isDarkPreviewSurface,
                                isTranslucentSurface: !isPinned && settings.floatingGlassEffect
                            ),
                            isDarkSurface: isDarkPreviewSurface,
                            phoneticHints: cachedPhoneticHints,
                            phoneticHintsRevision: cachedPhoneticHintsRevision,
                            isTranslucentSurface: isTransparent || (!isPinned && settings.floatingGlassEffect)
                        )
                        .id("\(readingPreviewLayoutIdentity)|\(previewCycle)")
                        .padding(.top, textTopPadding)
                    }

                    Color.clear
                        .frame(height: pinnedBottomChromeHeight)
                }
                .padding(.horizontal, outerHorizontalPadding)
                .frame(width: currentWidth, height: contentHeight)
            }
            .frame(width: currentWidth, height: contentHeight, alignment: .top)
            .offset(y: yOffset)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            .animation(.easeInOut(duration: 0.15), value: settings.notchWidth)
            .animation(.easeInOut(duration: 0.15), value: settings.textAreaHeight)
        }
        .preferredColorScheme(settings.appAppearance.colorScheme)
        .onChange(of: settings.overlayMode) { _, mode in
            modeTransitionTask?.cancel()
            if mode == .floating {
                // Phase 1: flatten corners while at top
                withAnimation(.easeInOut(duration: 0.25)) {
                    cornerPhase = 1
                }
                // Phase 2: move down + round corners
                modeTransitionTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, settings.overlayMode == .floating else { return }
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                        offsetPhase = 1
                    }
                }
            } else {
                // Reverse Phase 1: move back up to top
                withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                    offsetPhase = 0
                }
                // Reverse Phase 2: restore concave corners
                modeTransitionTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled, settings.overlayMode != .floating else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        cornerPhase = 0
                    }
                }
            }
        }
        .onAppear {
            let isFloating = settings.overlayMode == .floating
            cornerPhase = isFloating ? 1 : 0
            offsetPhase = isFloating ? 1 : 0
        }
        .onDisappear {
            modeTransitionTask?.cancel()
            modeTransitionTask = nil
        }
        .onReceive(scrollTimer) { _ in
            guard settings.listeningMode != .wordTracking else { return }
            let wordCount = Double(Self.previewWords.count)
            let nextProgress = previewWordProgress + settings.scrollSpeed * 0.05
            if nextProgress >= wordCount {
                previewWordProgress = 0
                previewCycle &+= 1
            } else {
                previewWordProgress = nextProgress
            }
        }
        .onChange(of: readingPreviewLayoutIdentity) { _, _ in
            previewWordProgress = 0
            previewCycle &+= 1
        }
        .onChange(of: settings.showPhoneticHints) { _, _ in
            refreshCachedPhoneticHints()
        }
        .onChange(of: library?.pronunciationDictionary) { _, _ in
            refreshCachedPhoneticHints()
        }
    }
}

// MARK: - Modal Sheet Presentation Enum

enum SettingsModalSheet: Identifiable {
    case guidanceTest(SpeechEngine)
    case paceCalibration
    case modelManager
    case acknowledgements
    case pronunciationDictionary

    var id: String {
        switch self {
        case .guidanceTest(let engine): return "guidanceTest.\(engine.rawValue)"
        case .paceCalibration:          return "paceCalibration"
        case .modelManager:             return "modelManager"
        case .acknowledgements:         return "acknowledgements"
        case .pronunciationDictionary:  return "pronunciationDictionary"
        }
    }
}

private enum TalkingPointsDurationPreset: Int, CaseIterable, Identifiable, Hashable {
    case s15 = 15
    case s20 = 20
    case s30 = 30
    case s45 = 45
    case s60 = 60

    var id: Int { rawValue }
    var label: String { "\(rawValue)s" }

    static func nearest(to seconds: Int) -> Self {
        Self.allCases.min { abs($0.rawValue - seconds) < abs($1.rawValue - seconds) } ?? .s20
    }
}

// MARK: - Settings View

struct SettingsView: View {
    private static var cachedLocales: [LocalizedSpeechLocale] = []
    private static var cachedLocaleIdentifier: String = ""

    @Bindable var settings: NotchSettings
    @ObservedObject var service = TextreamService.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    let isEmbeddedInWindow: Bool
    let enableLivePreview: Bool
    let onClose: (() -> Void)?

    @State private var previewController = NotchPreviewController()
    @State private var previewCursorTask: Task<Void, Never>?
    @State var selectedTab: SettingsTab
    @State private var isSidebarVisible = true
    @State private var searchQuery = ""
    @State private var hoveredTab: SettingsTab?
    @State private var hoveredSearchResultID: String?
    @State private var showLivePreview: Bool
    @State private var showWorkspaceMenu = false
    @State private var library = ScriptLibraryStore.shared
    @FocusState private var isSearchFocused: Bool

    @State var showResetConfirmation = false
    @State var activeSheet: SettingsModalSheet?
    @State var availableMics: [AudioInputDevice] = []
    @State var availableCameras: [MacCameraDeviceDescriptor] = []
    @State var supportedLocales: [LocalizedSpeechLocale] = []
    @State var availableScreens: [NSScreen] = []
    @State var overlayScreens: [NSScreen] = []
    @State var localIP: String = "localhost"
    @State var directorLocalIP: String = "localhost"
    @State var browserRestartNonce: Int = 0
    @State var browserPortDraft: String = ""
    @State var directorPortDraft: String = ""
    @State var obsHostDraft: String = ""
    @State var obsPortDraft: String = ""
    @State var rambleLLMEndpointDraft: String = ""
    @State var rambleLLMModelDraft: String = ""
    @State var rambleLLMProbeMessage: String?
    @State var rambleLLMProbeSucceeded: Bool = false
    @State var isProbingRambleLLM: Bool = false
    @State var modelStore = LocalSpeechModelStore.shared
    @State var modelDownloads = ModelDownloadManager.shared
    @State var accessibilityMonitor = AccessibilityPermissionMonitor.shared
    #if !APP_STORE
    @State var updateController = AppUpdateController.shared
    #endif

    init(
        settings: NotchSettings,
        initialTab: SettingsTab = .general,
        isEmbeddedInWindow: Bool = false,
        enableLivePreview: Bool = true,
        initialShowLivePreview: Bool = SettingsPreviewPolicy.defaultShowLivePreview,
        onClose: (() -> Void)? = nil
    ) {
        self.settings = settings
        self.isEmbeddedInWindow = isEmbeddedInWindow
        self.enableLivePreview = enableLivePreview
        self.onClose = onClose
        _selectedTab = State(initialValue: initialTab)
        _showLivePreview = State(
            initialValue: SettingsPreviewPolicy.initialLivePreviewState(
                enableLivePreview: enableLivePreview,
                requestedInitialState: initialShowLivePreview
            )
        )
        _browserPortDraft = State(initialValue: String(settings.browserServerPort))
        _directorPortDraft = State(initialValue: String(settings.directorServerPort))
        _obsHostDraft = State(initialValue: settings.obsHost)
        _obsPortDraft = State(initialValue: String(settings.obsPort))
        _rambleLLMEndpointDraft = State(initialValue: settings.rambleLocalLLMEndpoint)
        _rambleLLMModelDraft = State(initialValue: settings.rambleLocalLLMModel)
    }

    var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var isPrompterActive: Bool {
        let recognizer = service.overlayController.speechRecognizer
        return service.isPrompterActive
            || service.overlayController.isShowing
            || service.directorIsReading
            || recognizer.isListening
            || recognizer.isStarting
    }

    var appVersionLabel: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        if let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty {
            return "\(short) (\(build))"
        }
        return short
    }

    private var appVersionShort: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    private var isSearching: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private var shouldRenderOverlayPreview: Bool {
        SettingsPreviewPolicy.shouldRenderOverlay(
            enableLivePreview: enableLivePreview,
            showLivePreview: showLivePreview,
            isRunningTests: isRunningTests,
            isPrompterActive: isPrompterActive,
            hasActiveSheet: activeSheet != nil,
            showResetConfirmation: showResetConfirmation,
            overlayMode: settings.overlayMode
        )
    }

    private var activeCreatorPresetID: CreatorPresetID {
        library.activeScript?.presetID ?? .youtubeStudio
    }

    // MARK: - Body

    var body: some View {
        let currentSearchResults = isSearching ? SettingsSearchIndex.search(searchQuery) : []
        let matchingTabs = isSearching ? Set(currentSearchResults.map(\.tab)) : Set(SettingsTab.allCases)

        HStack(spacing: 0) {
            if isSidebarVisible {
                settingsSidebar(matchingTabs: matchingTabs, firstResult: currentSearchResults.first)
                    .frame(width: 240)
                    .background(palette.sidebarBackground)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }

            VStack(spacing: 0) {
                settingsTopBar

                detailPane(searchResults: currentSearchResults)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.settingsCanvasBackground)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .padding(.leading, isSidebarVisible ? 0 : 8)
                .padding([.trailing, .bottom], 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.sidebarBackground)
        }
        .background(palette.sidebarBackground)
        .ignoresSafeArea(.container, edges: isEmbeddedInWindow ? .top : [])
        .background {
            // Hidden Cmd+F shortcut to jump straight into Settings search
            Button("") {
                if !isSidebarVisible {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isSidebarVisible = true
                    }
                }
                Task { @MainActor in
                    isSearchFocused = true
                }
            }
            .keyboardShortcut("f", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        .sheet(item: $activeSheet, onDismiss: {
            modelStore.refresh()
            ensureLocalModelSelection()
            syncPreviewVisibility()
        }) { sheet in
            Group {
                switch sheet {
                case .guidanceTest(let engine):
                    GuidanceTestSheet(engine: engine)
                case .paceCalibration:
                    PaceCalibrationSheet(settings: settings) { calibratedWPM in
                        let previous = settings.applyCalibratedBaselineWPM(
                            calibratedWPM,
                            activePresetID: library.activeScript?.presetID
                        )
                        library.applyCalibratedBaselineWPM(calibratedWPM, previousBaselineWPM: previous)
                    }
                case .modelManager:
                    ModelManagerSheet(settings: settings)
                case .acknowledgements:
                    OpenSourceLicensesView()
                case .pronunciationDictionary:
                    PronunciationEditorSheet(
                        scriptID: library.selectedScriptID,
                        rawScriptText: service.pages.joined(separator: "\n\n"),
                        localeIdentifier: LocalizedNarrationCoordinator.effectiveLocale(
                            scriptLocaleIdentifier: library.activeScript?.localeIdentifier,
                            globalSpeechLocale: settings.speechLocale
                        ),
                        dictionary: Binding(
                            get: { library.pronunciationDictionary },
                            set: { _ in }
                        ),
                        onSave: { updated in
                            library.savePronunciationDictionary(updated)
                            service.refreshPronunciationHintsForActiveSession()
                        }
                    )
                }
            }
            .preferredColorScheme(settings.appAppearance.colorScheme)
        }
        .alert("Reset All Settings?", isPresented: $showResetConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Reset", role: .destructive) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    let previousBaseline = settings.calibratedBaselineWPM
                    settings.resetToDefaults()
                    if previousBaseline != nil {
                        library.applyCalibratedBaselineWPM(nil, previousBaselineWPM: previousBaseline)
                    }
                    #if !APP_STORE
                    updateController.resetPreferencesToDefaults()
                    #endif
                    syncNetworkDraftsFromSettings()
                }
            }
        } message: {
            Text("This will restore every appearance, teleprompter, speech, and studio integration preference to its factory default.")
        }
        .task {
            await loadSupportedLocalesIfNeeded()
        }
        .onAppear {
            refreshMicrophones()
            if selectedTab == .teleprompter {
                refreshCameras()
            }
            refreshScreens()
            refreshOverlayScreens()
            let detectedIP = BrowserServer.localIPAddress() ?? "localhost"
            localIP = detectedIP
            directorLocalIP = detectedIP
            syncNetworkDraftsFromSettings()
            modelStore.refresh()
            ensureLocalModelSelection()
            syncPreviewVisibility()
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .teleprompter {
                refreshCameras()
            }
        }
        .onDisappear {
            previewCursorTask?.cancel()
            previewCursorTask = nil
            previewController.dismiss()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            previewCursorTask?.cancel()
            previewController.dismiss()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            syncPreviewVisibility()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            refreshScreens()
            refreshOverlayScreens()
            if shouldRenderOverlayPreview {
                previewController.dismiss()
                syncPreviewVisibility()
            }
        }
        .onChange(of: showLivePreview) { _, _ in
            syncPreviewVisibility()
        }
        .onChange(of: activeSheet?.id) { _, _ in
            syncPreviewVisibility()
        }
        .onChange(of: showResetConfirmation) { _, _ in
            syncPreviewVisibility()
        }
        .onChange(of: service.directorIsReading) { _, _ in
            syncPreviewVisibility()
        }
        .onChange(of: service.isPrompterActive) { _, active in
            if active, case .paceCalibration = activeSheet {
                DictationManager.stopAllActive()
                activeSheet = nil
            }
            syncPreviewVisibility()
        }
        .onChange(of: settings.appAppearance) { _, newAppearance in
            previewController.updateAppearance(newAppearance)
        }
        .onChange(of: settings.speechEngine) { _, engine in
            if engine == .local {
                modelStore.refresh()
                ensureLocalModelSelection()
            }
        }
        .onChange(of: settings.iCloudSyncEnabled) { _, enabled in
            if enabled {
                Task { await library.startCloudSyncOnLaunch() }
            }
        }
        .onChange(of: settings.followCursorWhenUndocked) { _, follow in
            guard shouldRenderOverlayPreview else { return }
            if follow && settings.overlayMode == .floating {
                previewController.animateToCursor(settings: settings)
            } else {
                previewController.animateFromCursor()
            }
        }
        .onChange(of: settings.overlayMode) { _, mode in
            if mode == .fullscreen || !shouldRenderOverlayPreview {
                previewCursorTask?.cancel()
                previewController.dismiss()
            } else {
                previewController.show(settings: settings, library: library)
                if mode == .floating && settings.followCursorWhenUndocked {
                    previewController.animateToCursor(settings: settings)
                } else if previewController.isAtCursor {
                    previewController.animateFromCursor()
                }
            }
        }
        .onExitCommand {
            handleEscape()
        }
    }

    // MARK: - Sidebar

    private func settingsSidebar(
        matchingTabs: Set<SettingsTab>,
        firstResult: SettingsSearchItem?
    ) -> some View {
        VStack(spacing: 0) {
            if isEmbeddedInWindow {
                // Keep clear of macOS window traffic lights in hidden-titlebar mode
                Color.clear
                    .frame(height: 36)
            }

            // Back + Collapse Header (`← Settings    [◫]`)
            HStack(spacing: 6) {
                Button {
                    closeSettings()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.left")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.textSecondary)
                        Text("Settings")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Back to Studio (Esc)")
                .accessibilityLabel("Back to Studio")

                Spacer()

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isSidebarVisible = false
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Hide Settings Sidebar")
                .accessibilityLabel("Hide Settings Sidebar")
            }
            .padding(.horizontal, 10)
            .padding(.top, isEmbeddedInWindow ? 2 : 12)
            .padding(.bottom, 10)

            // Live Search Field (`Q Search settings`)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.textTertiary)
                    .accessibilityHidden(true)

                TextField("Search settings", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.textPrimary)
                    .focused($isSearchFocused)
                    .accessibilityLabel("Search settings")
                    .onSubmit {
                        if let first = firstResult {
                            withAnimation(.easeInOut(duration: 0.14)) {
                                selectedTab = first.tab
                                searchQuery = ""
                            }
                        }
                    }

                if isSearching {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .background(
                palette.elevatedSurface,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSearchFocused ? palette.accent.opacity(0.6) : palette.borderSubtle, lineWidth: 1)
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 12)

            // 5-Category Consolidated Navigation List (`#146` D21)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(SettingsCategory.allCases) { category in
                        let hasMatch = !isSearching || category.tabs.contains(where: { matchingTabs.contains($0) })
                        if hasMatch {
                            sidebarCategoryRow(for: category, matchingTabs: matchingTabs)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 16)
            }

            // Bottom Brand & Info Footer
            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            Button {
                showWorkspaceMenu.toggle()
            } label: {
                HStack(spacing: 9) {
                    if let icon = NSImage(named: "AppIcon") {
                        Image(nsImage: icon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 26, height: 26)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        Text("D")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(palette.accent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(DanteAppLinks.appName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        Text("v\(appVersionShort) · Studio")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(DanteAppLinks.appName) menu")
            .popover(isPresented: $showWorkspaceMenu, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    workspaceMenuRow(title: "About & Reset", icon: "info.circle") {
                        showWorkspaceMenu = false
                        searchQuery = ""
                        selectedTab = .about
                    }
                    workspaceMenuRow(title: "Open Source Acknowledgements", icon: "doc.text") {
                        showWorkspaceMenu = false
                        activeSheet = .acknowledgements
                    }
                    workspaceMenuRow(title: "Creator Setup Guide", icon: "sparkles") {
                        showWorkspaceMenu = false
                        closeSettings()
                        NotificationCenter.default.post(name: .openOnboarding, object: nil)
                    }
                    Rectangle()
                        .fill(palette.settingsDivider)
                        .frame(height: 1)
                        .padding(.vertical, 4)
                    workspaceMenuRow(title: "Dante Support", icon: "questionmark.circle") {
                        showWorkspaceMenu = false
                        NSWorkspace.shared.open(DanteAppLinks.supportURL)
                    }
                }
                .padding(6)
                .frame(width: 224)
                .background(palette.elevatedSurface)
            }
        }
    }

    private func workspaceMenuRow(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 15)
                Text(title)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func liveIndicator(for tab: SettingsTab) -> (color: Color, accessibilityLabel: String)? {
        switch tab {
        case .browser where settings.browserServerEnabled:
            return (palette.statusSuccess, "Active")
        case .director where settings.directorModeEnabled || settings.lanScriptSyncEnabled:
            return (palette.statusSuccess, "Active")
        case .obs where settings.obsWebSocketEnabled:
            return service.obsClient.state.isConnected
                ? (palette.statusSuccess, "Connected")
                : (palette.statusWarning, "Connecting")
        case .geminiAI where settings.geminiEnabled:
            return (palette.statusSuccess, "Active")
        case .danteCloud where settings.cloudSyncEnabled:
            return (palette.statusSuccess, "Active")
        default:
            return nil
        }
    }

    private func liveIndicator(for category: SettingsCategory) -> (color: Color, accessibilityLabel: String)? {
        let activeIndicators = category.tabs.compactMap { liveIndicator(for: $0) }
        if activeIndicators.isEmpty { return nil }
        if activeIndicators.contains(where: { $0.accessibilityLabel == "Active" || $0.accessibilityLabel == "Connected" }) {
            return (palette.statusSuccess, "Active")
        }
        return activeIndicators.first
    }

    private func sidebarCategoryRow(
        for category: SettingsCategory,
        matchingTabs: Set<SettingsTab>
    ) -> some View {
        let isSelected = !isSearching && selectedTab.category == category
        let isHovered = hoveredTab == category.defaultTab
        let indicator = liveIndicator(for: category)

        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                let targetTab: SettingsTab
                if isSearching, let firstMatch = category.tabs.first(where: { matchingTabs.contains($0) }) {
                    targetTab = firstMatch
                } else if selectedTab.category == category {
                    targetTab = selectedTab
                } else {
                    targetTab = category.defaultTab
                }
                searchQuery = ""
                selectedTab = targetTab
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: category.icon)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                    .frame(width: 18, alignment: .center)

                Text(category.title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if let indicator {
                    Circle()
                        .fill(indicator.color)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        isSelected
                            ? palette.settingsSelectedSidebarBackground
                            : (isHovered ? palette.surfaceHover.opacity(0.65) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredTab = hovering ? category.defaultTab : (hoveredTab == category.defaultTab ? nil : hoveredTab)
        }
        .accessibilityLabel(category.title)
        .accessibilityValue(indicator?.accessibilityLabel ?? "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("macSettingsCategory_\(category.rawValue)")
    }

    // MARK: - Top Bar

    private var settingsTopBar: some View {
        HStack(spacing: 10) {
            if !isSidebarVisible {
                if isEmbeddedInWindow {
                    Spacer().frame(width: 66)
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isSidebarVisible = true
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show Settings Sidebar")
                .accessibilityLabel("Show Settings Sidebar")
            }

            // Active page header pill
            HStack(spacing: 6) {
                Image(systemName: isSearching ? "magnifyingglass" : selectedTab.category.icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                Text(isSearching ? "Search: \(searchQuery)" : "\(selectedTab.category.title) · \(selectedTab.segmentedLabel)")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if isSearching {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5.5)
            .background(
                palette.elevatedSurface,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )

            Spacer()

            if enableLivePreview && settings.overlayMode != .fullscreen {
                Button {
                    showLivePreview.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(showLivePreview ? palette.accentText : palette.textTertiary)
                            .frame(width: 6, height: 6)
                        Text(showLivePreview ? "Live Preview" : "Preview Off")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(showLivePreview ? palette.accentText : palette.textSecondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        showLivePreview ? palette.accentSubtle : palette.elevatedSurface,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                showLivePreview ? palette.accentText.opacity(0.35) : palette.borderSubtle,
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .help(showLivePreview ? "Hide live teleprompter preview" : "Show live teleprompter preview")
                .accessibilityLabel("Live overlay preview")
                .accessibilityValue(showLivePreview ? "On" : "Off")
                .accessibilityAddTraits(showLivePreview ? .isSelected : [])
            }

            Button {
                closeSettings()
            } label: {
                Text("Done")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(
                        palette.elevatedSurface,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help("Return to Studio (Esc)")
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    // MARK: - Detail Pane

    private func detailPane(searchResults: [SettingsSearchItem]) -> some View {
        let subTabs = selectedTab.category.tabs
        return GeometryReader { geo in
            let horizontalPadding: CGFloat = geo.size.width > 760 ? 40 : 24
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    if isSearching {
                        searchResultsView(results: searchResults)
                    } else {
                        if subTabs.count > 1 {
                            HStack(spacing: 4) {
                                ForEach(subTabs) { subTab in
                                    let isActiveSubTab = selectedTab == subTab
                                    let indicator = liveIndicator(for: subTab)
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.14)) {
                                            selectedTab = subTab
                                        }
                                    } label: {
                                        HStack(spacing: 6) {
                                            Text(subTab.segmentedLabel)
                                                .font(.callout.weight(isActiveSubTab ? .semibold : .medium))
                                                .foregroundStyle(isActiveSubTab ? palette.textPrimary : palette.textSecondary)
                                            if let indicator {
                                                Circle()
                                                    .fill(indicator.color)
                                                    .frame(width: 6, height: 6)
                                                    .accessibilityHidden(true)
                                            }
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(
                                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                .fill(isActiveSubTab ? palette.elevatedSurface : Color.clear)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityAddTraits(isActiveSubTab ? .isSelected : [])
                                    .accessibilityIdentifier("macSettingsSubTab_\(subTab.rawValue)")
                                }
                            }
                            .padding(3)
                            .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
                            )
                            .padding(.bottom, 22)
                        }

                        activeTabContent
                    }
                }
                .frame(maxWidth: 752, alignment: .leading)
                .padding(.horizontal, horizontalPadding)
                .padding(.top, 28)
                .padding(.bottom, 52)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .navigateSettingsTab)) { notification in
            if let tab = notification.object as? SettingsTab {
                searchQuery = ""
                selectedTab = tab
            }
        }
    }

    @ViewBuilder
    private var activeTabContent: some View {
        switch selectedTab {
        case .general:      generalTab
        case .appearance:   appearanceTab
        case .teleprompter: teleprompterTab
        case .reading:      readingTab
        case .guidance:        guidanceTab
        case .models:          modelsTab
        case .speechSynthesis: SpeechSynthesisSettingsView(settings: settings, palette: palette)
        case .external:        externalTab
        case .browser:      browserTab
        case .director:     directorTab
        case .obs:          obsTab
        case .geminiAI:     GeminiSettingsView(settings: settings, palette: palette)
        case .danteCloud:   danteCloudTab
        case .shortcuts:    shortcutsTab
        case .about:        aboutTab
        }
    }

    // MARK: - Search Results View

    private func searchResultsView(results: [SettingsSearchItem]) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top, spacing: 12) {
                SettingsPageHeader(
                    title: "Search results",
                    subtitle: results.isEmpty
                        ? "No settings matched \"\(searchQuery)\"."
                        : "\(results.count) \(results.count == 1 ? "setting" : "settings") matching \"\(searchQuery)\".",
                    palette: palette
                )

                SettingsActionButton("Clear search", icon: "xmark", palette: palette) {
                    searchQuery = ""
                }
            }

            if results.isEmpty {
                SettingsCard(palette: palette) {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(palette.textTertiary)
                        Text("No matching settings")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text("Try searching for Theme, Font, Notch, Smart Follow, OBS, Mirror, iCloud, or Reset.")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                    .padding(.horizontal, 20)
                }
            } else {
                SettingsCard(palette: palette) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            SettingsRowDivider(palette: palette)
                        }
                        let isHovered = hoveredSearchResultID == item.id
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                selectedTab = item.tab
                                searchQuery = ""
                            }
                        } label: {
                            SettingsRow(
                                title: item.title,
                                subtitle: "\(item.tab.label) · \(item.section) — \(item.subtitle)",
                                icon: item.icon,
                                iconColor: palette.accent,
                                palette: palette
                            ) {
                                HStack(spacing: 4) {
                                    Text(item.tab.label)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(palette.textSecondary)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.textTertiary)
                                }
                                .fixedSize()
                            }
                            .background(isHovered ? palette.surfaceHover.opacity(0.65) : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            hoveredSearchResultID = hovering
                                ? item.id
                                : (hoveredSearchResultID == item.id ? nil : hoveredSearchResultID)
                        }
                    }
                }
            }
        }
    }

    // MARK: - General Page

    private var generalTab: some View {
        let presetBinding = Binding<CreatorPresetID>(
            get: { activeCreatorPresetID },
            set: { newID in
                let preset = CreatorPreset.preset(for: newID)
                settings.apply(preset: preset)
                library.updateActiveMetadata(
                    targetWPM: settings.effectiveTargetWPM(for: preset),
                    presetID: .some(preset.id)
                )
            }
        )
        let checklistVisibleBinding = Binding<Bool>(
            get: { !settings.hasDismissedSetupChecklist },
            set: { settings.hasDismissedSetupChecklist = !$0 }
        )

        return VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.general.label,
                subtitle: SettingsTab.general.subtitle,
                palette: palette
            )

            SettingsSection(title: "Studio workflow", palette: palette) {
                SettingsRow(
                    title: "Creator format preset",
                    subtitle: "Quickly tune overlay position, pacing, and display behavior for your recording format.",
                    palette: palette
                ) {
                    SettingsMenuPicker(
                        options: CreatorPresetID.allCases,
                        selection: presetBinding,
                        minWidth: 168,
                        accessibilityTitle: "Creator format preset",
                        palette: palette,
                        iconForOption: { CreatorPreset.preset(for: $0).systemImage },
                        labelForOption: { CreatorPreset.preset(for: $0).name }
                    )
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "iCloud Script Sync",
                    subtitle: {
                        #if APP_STORE
                        return "Automatically sync scripts and pages across Mac, iPhone, and iPad via iCloud."
                        #else
                        return "Requires the Mac App Store edition. Direct DMG users can use Local Wi-Fi Script Sync below."
                        #endif
                    }(),
                    palette: palette
                ) {
                    HStack(spacing: 10) {
                        if settings.iCloudSyncEnabled {
                            Button {
                                Task { await library.syncWithCloud() }
                            } label: {
                                SettingsStatusPill(
                                    label: library.syncStatus.label,
                                    color: iCloudStatusColor(library.syncStatus),
                                    palette: palette
                                )
                            }
                            .buttonStyle(.plain)
                            .help("Sync with iCloud now")
                            .accessibilityLabel("iCloud Sync status: \(library.syncStatus.label)")
                        }
                        Toggle("", isOn: $settings.iCloudSyncEnabled)
                            .labelsHidden()
                            .toggleStyle(SettingsSwitchToggleStyle(palette: palette))
                            .accessibilityLabel("iCloud Script Sync")
                    }
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Local Wi-Fi Script Sync (Bonjour)",
                    subtitle: "Sync scripts directly with Dante on iPhone & iPad on trusted local Wi-Fi (unencrypted LAN ws://) without iCloud.",
                    palette: palette
                ) {
                    HStack(spacing: 10) {
                        if settings.lanScriptSyncEnabled {
                            SettingsStatusPill(
                                label: service.isDirectorLocalNetworkDenied
                                    ? "Permission Denied"
                                    : (service.isDirectorBridgeRunning ? "Listening" : (service.directorBindError != nil ? "Error" : "Starting")),
                                color: service.isDirectorLocalNetworkDenied || service.directorBindError != nil
                                    ? palette.statusDanger
                                    : (service.isDirectorBridgeRunning ? palette.statusSuccess : palette.statusWarning),
                                palette: palette
                            )
                        }
                        Toggle("", isOn: $settings.lanScriptSyncEnabled)
                            .labelsHidden()
                            .toggleStyle(SettingsSwitchToggleStyle(palette: palette))
                            .accessibilityLabel("Local Wi-Fi Script Sync")
                    }
                }

                if settings.lanScriptSyncEnabled, let bindError = service.directorBindError {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: service.isDirectorLocalNetworkDenied ? "Local Network access required" : "Wi-Fi Sync listener error",
                        subtitle: service.isDirectorLocalNetworkDenied
                            ? "Allow Dante for Creators in System Settings → Privacy & Security → Local Network, then toggle back on."
                            : bindError,
                        icon: "exclamationmark.triangle.fill",
                        iconColor: palette.statusDanger,
                        palette: palette
                    ) {
                        EmptyView()
                    }
                }

                if settings.lanScriptSyncEnabled && !service.directorPairingCode.isEmpty {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Studio Remote & Sync PIN",
                        subtitle: "Enter this 6-digit PIN in Dante on iPhone or iPad to pair over local Wi-Fi.",
                        icon: "iphone.radiowaves.left.and.right",
                        iconColor: palette.accent,
                        palette: palette
                    ) {
                        SettingsCopyablePill(
                            value: service.directorPairingCode,
                            accentValue: true,
                            isSensitive: true,
                            accessibilityContext: "Studio Remote and Sync PIN",
                            palette: palette
                        )
                    }
                }

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Keep screen awake",
                    subtitle: "Prevent display and system sleep while the teleprompter is active.",
                    isOn: $settings.keepScreenAwake,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Show setup checklist",
                    subtitle: "Display onboarding progress steps at the bottom of the studio sidebar.",
                    isOn: checklistVisibleBinding,
                    palette: palette
                )
            }

            SettingsSection(title: "Script import", palette: palette) {
                SettingsToggleRow(
                    title: "Split Markdown # headings into pages",
                    subtitle: "Turn headings in imported .md and .docx files into separate pages and NLE chapter markers.",
                    icon: "doc.badge.arrow.up",
                    isOn: $settings.splitMarkdownOnHeadings,
                    palette: palette
                )

                if settings.splitMarkdownOnHeadings {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Heading split level",
                        subtitle: "Choose whether only # headings or both # and ## headings start a new page.",
                        palette: palette
                    ) {
                        SettingsSegmentedPill(
                            options: MarkdownHeadingSplitLevel.allCases,
                            selection: $settings.markdownHeadingSplitLevel,
                            palette: palette,
                            labelForOption: \.displayName
                        )
                    }
                }
            }

            SettingsSection(title: "Auto-Rough-Cut Export", palette: palette) {
                SettingsSliderRow(
                    title: "Silence cut threshold",
                    subtitle: "Dead air longer than this duration is automatically removed in .FCPXML and .EDL rough-cut exports.",
                    valueLabel: String(format: "%.1fs", settings.roughCutMinSilenceSeconds),
                    accessibilityValueLabel: String(format: "%.1f seconds", settings.roughCutMinSilenceSeconds),
                    value: $settings.roughCutMinSilenceSeconds,
                    range: RoughCutOptions.uiSilenceSliderRange,
                    step: RoughCutOptions.uiSilenceSliderStep,
                    leadingLabel: "0.4s (tight)",
                    trailingLabel: "5.0s (relaxed)",
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsSliderRow(
                    title: "Pre-word breath pad",
                    subtitle: "Leading room tone preserved before each kept sentence so cuts never clip an inhale.",
                    valueLabel: String(format: "%.2fs", settings.roughCutPrePadSeconds),
                    accessibilityValueLabel: String(format: "%.2f seconds", settings.roughCutPrePadSeconds),
                    value: $settings.roughCutPrePadSeconds,
                    range: RoughCutOptions.uiPadSliderRange,
                    step: RoughCutOptions.uiPadSliderStep,
                    leadingLabel: "0.00s",
                    trailingLabel: "0.60s",
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsSliderRow(
                    title: "Post-word breath pad",
                    subtitle: "Trailing decay preserved after each kept sentence so word endings sound natural.",
                    valueLabel: String(format: "%.2fs", settings.roughCutPostPadSeconds),
                    accessibilityValueLabel: String(format: "%.2f seconds", settings.roughCutPostPadSeconds),
                    value: $settings.roughCutPostPadSeconds,
                    range: RoughCutOptions.uiPadSliderRange,
                    step: RoughCutOptions.uiPadSliderStep,
                    leadingLabel: "0.00s",
                    trailingLabel: "0.60s",
                    palette: palette
                )

                if !settings.roughCutOptions.hasDefaultTiming {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Restore Rough Cut defaults",
                        subtitle: "Reset silence threshold to 1.2s and breath padding to 0.12s / 0.18s.",
                        palette: palette
                    ) {
                        Button("Reset Defaults") {
                            settings.resetRoughCutDefaults()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Reset Rough Cut export defaults")
                    }
                }
            }

            SettingsSection(title: "Live session", palette: palette) {
                SettingsRow(
                    title: "Teleprompter text size",
                    subtitle: "Adjust reading size across notch, floating, and fullscreen views (12–48 pt).",
                    palette: palette
                ) {
                    SettingsFontSizeStepper(
                        title: "Teleprompter text size",
                        value: $settings.teleprompterFontSize,
                        range: NotchSettings.minFontSize...NotchSettings.maxFontSize,
                        step: NotchSettings.fontSizeStep,
                        palette: palette
                    )
                }

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Smart Retake recovery",
                    subtitle: "Automatically rewind when you restart a sentence mid-take, or press ← to rewind manually.",
                    isOn: $settings.smartRetakeEnabled,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Live pacing coach",
                    subtitle: "Show real-time WPM and schedule delta against your script's target pace.",
                    isOn: $settings.showPacingCoach,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                PaceCalibrationSettingsRow(
                    settings: settings,
                    isPrompterActive: isPrompterActive,
                    palette: palette,
                    onCalibrate: {
                        guard !isPrompterActive else { return }
                        DictationManager.stopAllActive()
                        activeSheet = .paceCalibration
                    },
                    onReset: {
                        let previous = settings.applyCalibratedBaselineWPM(
                            nil,
                            activePresetID: library.activeScript?.presetID
                        )
                        library.applyCalibratedBaselineWPM(nil, previousBaselineWPM: previous)
                    }
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Show elapsed time",
                    subtitle: "Display a running session timer inside the teleprompter header.",
                    isOn: $settings.showElapsedTime,
                    palette: palette
                )
            }
        }
    }

    // MARK: - Appearance Page

    private var appearanceTab: some View {
        VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.appearance.label,
                subtitle: SettingsTab.appearance.subtitle,
                palette: palette
            )

            SettingsSection(palette: palette) {
                SettingsRow(
                    title: "Mode",
                    subtitle: "Follow macOS System appearance, or lock Dante to Light or Dark.",
                    palette: palette
                ) {
                    SettingsVisualModePicker(selection: $settings.appAppearance, palette: palette)
                }

                if enableLivePreview && settings.overlayMode != .fullscreen {
                    SettingsRowDivider(palette: palette)

                    SettingsToggleRow(
                        title: "Live overlay preview",
                        subtitle: "Show a live teleprompter preview on screen while customizing settings. Stays off until enabled.",
                        isOn: $showLivePreview,
                        palette: palette
                    )
                }
            }

            SettingsSection(
                title: "Typography",
                subtitle: "Choose the teleprompter font family and fine-tune reading and editor text sizes.",
                palette: palette
            ) {
                SettingsFontCardGrid(
                    selection: $settings.fontFamilyPreset,
                    highlightColor: settings.fontColorPreset.color,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsFontSizeSliderRow(
                    title: "Teleprompter text size",
                    subtitle: "Currently \(Int(settings.teleprompterFontSize.rounded()))pt across notch, floating, and fullscreen views.",
                    value: $settings.teleprompterFontSize,
                    range: NotchSettings.minFontSize...NotchSettings.maxFontSize,
                    step: NotchSettings.fontSizeStep,
                    presets: FontSizePreset.allCases,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsInlinePrompterPreview(
                    fontFamily: settings.fontFamilyPreset,
                    fontSize: settings.teleprompterFontSize,
                    highlightColor: settings.fontColorPreset,
                    cueColor: settings.cueColorPreset,
                    cueBrightness: settings.cueBrightness,
                    palette: palette,
                    emphasisColorPreset: settings.emphasisColorPreset,
                    showPhoneticHints: settings.showPhoneticHints,
                    pronunciationDictionary: library.pronunciationDictionary
                )
                .padding(14)

                SettingsRowDivider(palette: palette)

                SettingsFontSizeSliderRow(
                    title: "Script editor text size",
                    subtitle: "Adjust script writing size in the main studio editor.",
                    value: $settings.editorFontSize,
                    range: NotchSettings.minEditorFontSize...NotchSettings.maxEditorFontSize,
                    step: NotchSettings.fontSizeStep,
                    palette: palette
                )
            }

            SettingsSection(
                title: "Colors",
                subtitle: "Customize spoken highlight ink and [bracketed] stage direction visibility.",
                palette: palette
            ) {
                SettingsColorSwatchRow(
                    title: "Highlight color",
                    subtitle: "Active ink color for tracked and highlighted script words.",
                    selection: $settings.fontColorPreset,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsColorSwatchRow(
                    title: "Stage cue color",
                    subtitle: "Accent color for [bracketed] delivery cues and stage directions.",
                    selection: $settings.cueColorPreset,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Cue brightness",
                    subtitle: "Balance stage cues so they guide delivery without distracting from spoken lines.",
                    palette: palette
                ) {
                    SettingsSegmentedPill(
                        options: CueBrightness.allCases,
                        selection: $settings.cueBrightness,
                        palette: palette,
                        labelForOption: \.label
                    )
                }
            }
        }
    }

    // MARK: - Teleprompter Page

    private var teleprompterTab: some View {
        let widthBinding = Binding<Double>(
            get: { Double(settings.notchWidth) },
            set: { settings.notchWidth = CGFloat($0) }
        )
        let heightBinding = Binding<Double>(
            get: { Double(settings.textAreaHeight) },
            set: { settings.textAreaHeight = CGFloat($0) }
        )

        return VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.teleprompter.label,
                subtitle: SettingsTab.teleprompter.subtitle,
                palette: palette
            )

            SettingsSection(
                title: "Display mode",
                subtitle: "Choose continuous scrolling scripts or structured Talking Points cue cards with section timers.",
                palette: palette
            ) {
                SettingsRow(
                    title: "Prompt format",
                    subtitle: settings.displayMode == .talkingPoints
                        ? "Displays bullet cues one card at a time with per-card timers, sub-bullets, and clicker or Smart Follow advance."
                        : "Scrolls your full script smoothly word-by-word beneath your camera lens.",
                    icon: settings.displayMode.systemImage,
                    iconColor: palette.accent,
                    palette: palette
                ) {
                    SettingsSegmentedPill(
                        options: PrompterDisplayMode.allCases,
                        selection: $settings.displayMode,
                        palette: palette,
                        labelForOption: \.label
                    )
                }

                if settings.displayMode == .talkingPoints {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Default card duration",
                        subtitle: "Target time for cards without an explicit [0:30] or [45s] bracket tag.",
                        icon: "timer",
                        palette: palette
                    ) {
                        SettingsSegmentedPill(
                            options: TalkingPointsDurationPreset.allCases,
                            selection: Binding(
                                get: { TalkingPointsDurationPreset.nearest(to: settings.talkingPointsDefaultCardSeconds) },
                                set: { settings.talkingPointsDefaultCardSeconds = $0.rawValue }
                            ),
                            palette: palette,
                            labelForOption: \.label
                        )
                    }

                    SettingsRowDivider(palette: palette)

                    SettingsToggleRow(
                        title: "Show upcoming card preview",
                        subtitle: "Display a dimmed \"Up next\" peek below the current cue card when space allows.",
                        icon: "rectangle.stack",
                        isOn: $settings.talkingPointsShowNextPreview,
                        palette: palette
                    )

                    SettingsRowDivider(palette: palette)

                    SettingsToggleRow(
                        title: "Auto-advance cards on voice",
                        subtitle: "Automatically step to the next card when Smart Follow completes the current card's talking points.",
                        icon: "waveform",
                        isOn: $settings.talkingPointsAutoAdvanceOnVoice,
                        palette: palette
                    )
                }
            }

            SettingsSection(title: "Overlay mode", palette: palette) {
                SettingsRow(
                    title: "Presentation style",
                    subtitle: settings.overlayMode.description,
                    icon: settings.overlayMode.icon,
                    iconColor: palette.accent,
                    palette: palette
                ) {
                    SettingsMenuPicker(
                        options: OverlayMode.allCases,
                        selection: $settings.overlayMode,
                        minWidth: 164,
                        accessibilityTitle: "Presentation style",
                        palette: palette,
                        iconForOption: \.icon,
                        labelForOption: \.label
                    )
                }

                if settings.overlayMode == .pinned {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Display placement",
                        subtitle: settings.notchDisplayMode.description,
                        icon: "display",
                        palette: palette
                    ) {
                        SettingsSegmentedPill(
                            options: NotchDisplayMode.allCases,
                            selection: $settings.notchDisplayMode,
                            palette: palette,
                            labelForOption: \.label
                        )
                    }

                    SettingsRowDivider(palette: palette)

                    SettingsToggleRow(
                        title: "Overlay transparency",
                        subtitle: "Makes the notch overlay translucent so desktop content remains visible behind it.",
                        icon: "square.on.square.intersection.dashed",
                        isOn: $settings.overlayTransparency,
                        palette: palette
                    )

                    if settings.overlayTransparency {
                        SettingsRowDivider(palette: palette)

                        SettingsSliderRow(
                            title: "Transparency amount",
                            valueLabel: "\(Int(settings.overlayTransparencyOpacity * 100))%",
                            value: $settings.overlayTransparencyOpacity,
                            range: 0.05...NotchSettings.maxOverlayTransparencyOpacity,
                            step: 0.05,
                            leadingLabel: "Less transparent",
                            trailingLabel: "More transparent",
                            palette: palette
                        )
                    }
                }

                if settings.overlayMode == .floating {
                    SettingsRowDivider(palette: palette)

                    SettingsToggleRow(
                        title: "Follow cursor",
                        subtitle: "Keep the floating window anchored smoothly beside your cursor.",
                        icon: "cursorarrow.motionlines",
                        isOn: $settings.followCursorWhenUndocked,
                        palette: palette
                    )

                    SettingsRowDivider(palette: palette)

                    SettingsToggleRow(
                        title: "Glass effect",
                        subtitle: "Use translucent frosted glass backing for the floating teleprompter window.",
                        icon: "sparkles.rectangle.stack",
                        isOn: $settings.floatingGlassEffect,
                        palette: palette
                    )

                    if settings.floatingGlassEffect {
                        SettingsRowDivider(palette: palette)

                        SettingsSliderRow(
                            title: "Glass opacity",
                            valueLabel: "\(Int(settings.glassOpacity * 100))%",
                            value: $settings.glassOpacity,
                            range: NotchSettings.minGlassScrimOpacity...0.85,
                            step: 0.05,
                            leadingLabel: "Clearer",
                            trailingLabel: "More solid",
                            palette: palette
                        )
                    }
                }

                if settings.overlayMode == .fullscreen {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Exit shortcut",
                        subtitle: "Press Escape at any time to dismiss the fullscreen teleprompter.",
                        icon: "escape",
                        palette: palette
                    ) {
                        DanteKeycapBadge(label: "Esc", palette: palette)
                    }
                }
            }

            if (settings.overlayMode == .pinned && settings.notchDisplayMode == .fixedDisplay)
                || settings.overlayMode == .fullscreen {
                SettingsSection(
                    title: "Target display",
                    subtitle: settings.overlayMode == .fullscreen
                        ? "Select which screen displays the fullscreen teleprompter."
                        : "Select the display where the notch teleprompter remains pinned.",
                    palette: palette,
                    trailing: {
                        Button {
                            refreshOverlayScreens()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text("Refresh")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(palette.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Refresh displays")
                    }
                ) {
                    displaySelectionRows(
                        screens: overlayScreens,
                        selectedID: settings.overlayMode == .fullscreen
                            ? $settings.fullscreenScreenID
                            : $settings.pinnedScreenID,
                        emptyMessage: "No displays found. Click Refresh to rescan connected screens."
                    )
                }
            }

            SettingsSection(
                title: "Dimensions",
                subtitle: "Adjust the reading window geometry beneath your Mac's camera lens.",
                palette: palette
            ) {
                SettingsSliderRow(
                    title: "Width",
                    subtitle: "Horizontal width of the teleprompter viewport.",
                    valueLabel: "\(Int(settings.notchWidth)) px",
                    value: widthBinding,
                    range: Double(NotchSettings.minWidth)...Double(NotchSettings.maxWidth),
                    step: 10,
                    leadingLabel: "\(Int(NotchSettings.minWidth)) px",
                    trailingLabel: "\(Int(NotchSettings.maxWidth)) px",
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsSliderRow(
                    title: "Text area height",
                    subtitle: "Vertical height available for script lines inside the overlay.",
                    valueLabel: "\(Int(settings.textAreaHeight)) px",
                    value: heightBinding,
                    range: Double(NotchSettings.minHeight)...Double(NotchSettings.maxHeight),
                    step: 10,
                    leadingLabel: "\(Int(NotchSettings.minHeight)) px",
                    trailingLabel: "\(Int(NotchSettings.maxHeight)) px",
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsFontSizeSliderRow(
                    title: "Text size",
                    subtitle: "Point size for live script lines inside the teleprompter.",
                    value: $settings.teleprompterFontSize,
                    range: NotchSettings.minFontSize...NotchSettings.maxFontSize,
                    step: NotchSettings.fontSizeStep,
                    palette: palette
                )
            }

            SettingsSection(title: "Privacy & pagination", palette: palette) {
                SettingsToggleRow(
                    title: "Hide from screen sharing",
                    subtitle: "Exclude the teleprompter overlay from screen recordings and video calls.",
                    icon: "eye.slash",
                    isOn: $settings.hideFromScreenShare,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Show elapsed time",
                    subtitle: "Show a live timer while reading.",
                    icon: "timer",
                    isOn: $settings.showElapsedTime,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Pre-roll countdown",
                    subtitle: "Display a 3-2-1 or 5-second countdown before scrolling or voice tracking starts.",
                    icon: "clock.arrow.2.circlepath",
                    palette: palette
                ) {
                    SettingsSegmentedPill(
                        options: PreRollCountdownDuration.allCases,
                        selection: $settings.preRollCountdown,
                        palette: palette,
                        labelForOption: \.label,
                        accessibilityLabelForOption: \.accessibilityLabel
                    )
                }

                if settings.preRollCountdown.isEnabled {
                    SettingsRowDivider(palette: palette)

                    SettingsToggleRow(
                        title: "Pre-roll audio cue",
                        subtitle: "Play a subtle studio pip on each countdown beat and stop cleanly before tracking starts. Use headphones or keep off when capturing desktop audio in OBS/Loom.",
                        icon: "speaker.wave.2",
                        isOn: $settings.preRollAudioCueEnabled,
                        palette: palette
                    )
                }

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Auto next page",
                    subtitle: "Automatically advance to the next script page after a brief countdown.",
                    icon: "doc.on.doc",
                    isOn: $settings.autoNextPage,
                    palette: palette
                )

                if settings.autoNextPage {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Page advance countdown",
                        subtitle: "Wait duration before flipping to the next page automatically.",
                        palette: palette
                    ) {
                        SettingsSegmentedPill(
                            options: AutoAdvanceDelayOption.allCases,
                            selection: Binding(
                                get: { AutoAdvanceDelayOption(seconds: settings.autoNextPageDelay) },
                                set: { settings.autoNextPageDelay = $0.rawValue }
                            ),
                            palette: palette,
                            labelForOption: \.label
                        )
                    }
                }
            }

            SettingsSection(
                title: "Framing preview",
                palette: palette,
                trailing: {
                    Button {
                        refreshCameras()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10.5, weight: .medium))
                            Text("Refresh")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(palette.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Refresh cameras")
                }
            ) {
                SettingsRow(
                    title: "Preferred camera",
                    subtitle: "Choose Automatic to follow macOS Continuity Camera and system defaults, or pin a specific webcam.",
                    icon: "video",
                    palette: palette
                ) {
                    SettingsStringMenuPicker(
                        options: cameraDropdownOptions,
                        selectedID: $settings.selectedCameraUID,
                        placeholder: "Automatic (System Preferred)",
                        minWidth: 168,
                        maxWidth: 224,
                        accessibilityTitle: "Preferred camera",
                        palette: palette
                    )
                }

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Center crosshair",
                    subtitle: "Overlay a subtle eye-line target across the center of the camera preview.",
                    icon: "plus.viewfinder",
                    isOn: $settings.framingPreviewShowCrosshair,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Rule of thirds grid",
                    subtitle: "Show balanced 3×3 composition guides with upper-third eye-line ticks.",
                    icon: "grid",
                    isOn: $settings.framingPreviewShowRuleOfThirds,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Mirror preview",
                    subtitle: "Flip the framing preview horizontally like a mirror. Preview only — never alters OBS or Zoom.",
                    icon: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                    isOn: $settings.framingPreviewMirrored,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Dock side",
                    subtitle: "Choose which side of the teleprompter the framing preview docks to when space permits.",
                    icon: "sidebar.right",
                    palette: palette
                ) {
                    SettingsSegmentedPill(
                        options: CameraPreviewDockSide.allCases,
                        selection: $settings.framingPreviewDockSide,
                        palette: palette,
                        labelForOption: \.label
                    )
                }

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Show during pre-roll countdown",
                    subtitle: "Automatically open the framing preview during the pre-roll countdown before your take starts. Toggle anytime with ⌥⌘K.",
                    icon: "video.badge.checkmark",
                    isOn: $settings.framingPreviewAutoCheckOnPreRoll,
                    palette: palette
                )

                if settings.framingPreviewAutoCheckOnPreRoll && !settings.preRollCountdown.isEnabled {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Pre-roll countdown is off",
                        subtitle: "Enable a 3-second pre-roll countdown so the framing preview appears automatically before each take.",
                        icon: "info.circle",
                        palette: palette
                    ) {
                        SettingsActionButton("Enable 3s Pre-Roll", icon: "timer", palette: palette) {
                            settings.preRollCountdown = .threeSeconds
                        }
                    }
                }

                if settings.framingPreviewAutoCheckOnPreRoll {
                    SettingsRowDivider(palette: palette)

                    SettingsToggleRow(
                        title: "Auto-hide when take starts",
                        subtitle: "Release the camera immediately when pre-roll finishes so OBS or Zoom never face contention.",
                        icon: "video.slash",
                        isOn: $settings.framingPreviewAutoHideAfterPreRoll,
                        palette: palette
                    )
                }
            }
        }
    }

    // MARK: - Reading Page

    private var readingTab: some View {
        VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.reading.label,
                subtitle: SettingsTab.reading.subtitle,
                palette: palette
            )

            SettingsSection(title: "Layout & alignment", palette: palette) {
                SettingsRow(
                    title: "Reading position",
                    subtitle: "Near Top keeps the active line closest to the camera lens with the previous line visible above.",
                    icon: "text.alignleft",
                    palette: palette
                ) {
                    SettingsSegmentedPill(
                        options: ReadingPosition.allCases,
                        selection: $settings.readingPosition,
                        palette: palette,
                        labelForOption: \.label
                    )
                }

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Show paragraph dividers",
                    subtitle: "Separate source line breaks with extra breathing space and three centered dots.",
                    icon: "line.3.horizontal",
                    isOn: $settings.showParagraphDividers,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Show last spoken words",
                    subtitle: "Display recently recognized words at the bottom while using Smart Follow.",
                    icon: "captions.bubble",
                    isOn: $settings.showLastSpokenWords,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Show phonetic guides on teleprompter",
                    subtitle: "Display subtle phonetic pronunciation guides above matched custom dictionary terms.",
                    icon: "character.book.closed",
                    isOn: $settings.showPhoneticHints,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Pronunciation dictionary",
                    subtitle: "Manage personal and per-script phonetic guides and Smart Follow speech aliases.",
                    icon: "book.closed",
                    palette: palette
                ) {
                    let entryCount = library.pronunciationDictionary.activeEntries.count
                    Button("Manage (\(entryCount))…") {
                        activeSheet = .pronunciationDictionary
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Manage Pronunciation Dictionary, \(entryCount) entries")
                }
            }

            SettingsSection(title: "Reading ergonomics", palette: palette) {
                SettingsInlinePrompterPreview(
                    fontFamily: settings.fontFamilyPreset,
                    fontSize: settings.teleprompterFontSize,
                    highlightColor: settings.fontColorPreset,
                    cueColor: settings.cueColorPreset,
                    cueBrightness: settings.cueBrightness,
                    palette: palette,
                    marginPercent: settings.readingMarginPercent,
                    lineSpacingMultiplier: settings.lineSpacingMultiplier,
                    eyeLineIndicatorStyle: settings.eyeLineIndicatorStyle,
                    emphasisColorPreset: settings.emphasisColorPreset,
                    showPhoneticHints: settings.showPhoneticHints,
                    pronunciationDictionary: library.pronunciationDictionary
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Horizontal text margins",
                    subtitle: "Narrow the text column to reduce horizontal eye sweep on wide screens.",
                    icon: "arrow.left.and.right.text.vertical",
                    palette: palette
                ) {
                    HStack(spacing: 10) {
                        Slider(
                            value: $settings.readingMarginPercent,
                            in: ReadingErgonomicsBounds.marginRange,
                            step: ReadingErgonomicsBounds.marginStep
                        )
                        .frame(width: 140)
                        .tint(palette.accent)
                        .accessibilityLabel("Horizontal text margins")
                        Text("\(Int((settings.readingMarginPercent * 100).rounded()))%")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Line spacing",
                    subtitle: "Add vertical breathing room between lines for fast sight-reading.",
                    icon: "text.line.first.and.arrowtriangle.forward",
                    palette: palette
                ) {
                    HStack(spacing: 10) {
                        Slider(
                            value: $settings.lineSpacingMultiplier,
                            in: ReadingErgonomicsBounds.lineSpacingRange,
                            step: ReadingErgonomicsBounds.lineSpacingStep
                        )
                        .frame(width: 140)
                        .tint(palette.accent)
                        .accessibilityLabel("Line spacing")
                        Text(String(format: "%.2f×", settings.lineSpacingMultiplier))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .frame(width: 42, alignment: .trailing)
                    }
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Eye-line focal guide",
                    subtitle: "Anchor your gaze to the active reading line with side arrows or a soft focus band.",
                    icon: "scope",
                    palette: palette
                ) {
                    SettingsSegmentedPill(
                        options: EyeLineIndicatorStyle.allCases,
                        selection: $settings.eyeLineIndicatorStyle,
                        palette: palette,
                        labelForOption: \.shortLabel
                    )
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Vocal emphasis (**bold**) color",
                    subtitle: "Accent color for words wrapped in **double asterisks**, auto-adapted for Dark & Light modes.",
                    icon: "bold",
                    palette: palette
                ) {
                    HStack(spacing: 6) {
                        ForEach(EmphasisColorPreset.allCases) { preset in
                            let isSelected = settings.emphasisColorPreset == preset
                            let swatchColor = preset.resolvedColor(
                                isDarkSurface: palette.isDark,
                                primaryColorRawValue: settings.fontColorPreset.rawValue
                            )
                            Button {
                                settings.emphasisColorPreset = preset
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(swatchColor)
                                        .frame(width: 18, height: 18)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(palette.borderStrong, lineWidth: 1)
                                        )
                                    if preset == .auto {
                                        Text("A")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(palette.isDark ? Color.black : Color.white)
                                    }
                                }
                                .padding(2)
                                .overlay(
                                    Circle()
                                        .strokeBorder(isSelected ? palette.accent : Color.clear, lineWidth: 1.8)
                                )
                            }
                            .buttonStyle(.plain)
                            .help(preset.displayName)
                            .accessibilityLabel("Vocal emphasis color: \(preset.displayName)")
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                }
            }

            SettingsSection(
                title: "Pre-production linter",
                subtitle: "Catch long breath traps, tongue-twisters, and dense paragraphs before rolling camera.",
                palette: palette
            ) {
                SettingsToggleRow(
                    title: "Live speakability linter",
                    subtitle: "Highlight breath traps, tongue-twisters, and dense paragraphs in the script editor.",
                    icon: "waveform.and.magnifyingglass",
                    isOn: $settings.speakabilityLinterEnabled,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsSliderRow(
                    title: "Breath trap word threshold",
                    subtitle: "Flag uninterrupted runs longer than this many spoken words before a breath or [pause].",
                    valueLabel: "\(settings.speakabilityMaxWordsPerSentence) words",
                    value: Binding(
                        get: { Double(settings.speakabilityMaxWordsPerSentence) },
                        set: { settings.speakabilityMaxWordsPerSentence = Int($0.rounded()) }
                    ),
                    range: Double(SpeakabilityConfiguration.minWordsPerSentence)...Double(SpeakabilityConfiguration.maxWordsPerSentenceLimit),
                    step: 1,
                    leadingLabel: "\(SpeakabilityConfiguration.minWordsPerSentence) words",
                    trailingLabel: "\(SpeakabilityConfiguration.maxWordsPerSentenceLimit) words",
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Add pronunciation hints when formatting",
                    subtitle: "Insert Smart-Follow-safe spoken cues like [one thousand two hundred dollars] after currency, percentages, and large numbers.",
                    icon: "wand.and.stars",
                    isOn: $settings.speakabilityIncludePronunciationHints,
                    palette: palette
                )
            }

            SettingsSection(
                title: "Smart Text Fit & camera framing",
                subtitle: "Intelligently optimize line spacing, paragraph spacing, width, and font size (last resort) so your script stays inside the camera's optimal eye-contact zone.",
                palette: palette
            ) {
                VStack(alignment: .leading, spacing: 14) {
                    SmartTextFitLivePreviewCard(
                        scriptText: service.currentPageText,
                        configuration: settings.smartTextFitConfig,
                        baseFontSize: settings.teleprompterFontSize,
                        textColor: settings.fontColorPreset.color,
                        mirrored: settings.externalDisplayMode == .mirror,
                        paletteOverride: palette
                    )

                    // One-tap Fit Text, Compress, Expand, Reset controls + Font Size Indicator
                    let previewSample = service.currentPageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? SmartTextFitLivePreviewCard.defaultSampleScript
                        : service.currentPageText
                    let refOrientation = SmartTextFitPreviewOrientation.landscape
                    let refViewport = settings.smartTextFitLensPreset == .laptopNotch
                        ? CGSize(width: settings.notchWidth, height: settings.textAreaHeight)
                        : refOrientation.referenceViewport(for: settings.smartTextFitLensPreset)
                    let refBounds = refOrientation.referenceBounds(for: settings.smartTextFitLensPreset)
                    let refBaseFont = refOrientation.referenceBaseFont(
                        for: settings.smartTextFitLensPreset,
                        configuredBaseFont: settings.teleprompterFontSize
                    )
                    let liveFitResult = SmartTextFitCache.resolve(
                        script: previewSample,
                        baseFontSize: refBaseFont,
                        viewport: refViewport,
                        configuration: settings.smartTextFitConfig,
                        bounds: refBounds
                    )
                    let layoutAnim: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.2)

                    HStack(spacing: 8) {
                        Button {
                            withAnimation(layoutAnim) {
                                let tokens = SmartTextFitEngine.tokenizeForLayout(previewSample)
                                settings.applySmartFitForViewport(
                                    words: tokens.words,
                                    paragraphBreakIndices: tokens.paragraphBreakIndices,
                                    baseFontSize: refBaseFont,
                                    viewport: refViewport,
                                    bounds: refBounds
                                )
                            }
                        } label: {
                            Label("Fit Text", systemImage: "sparkles")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(palette.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Fit Text to camera viewing area")

                        Button {
                            withAnimation(layoutAnim) {
                                settings.stepCompressSmartTextFit()
                            }
                        } label: {
                            Label("Compress", systemImage: "arrow.down.right.and.arrow.up.left")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Compress text footprint")

                        Button {
                            withAnimation(layoutAnim) {
                                settings.stepExpandSmartTextFit()
                            }
                        } label: {
                            Label("Expand", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Expand text footprint")

                        Spacer(minLength: 8)

                        Text("\(Int(liveFitResult.fontSize.rounded())) pt")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(palette.accentSubtle, in: Capsule())
                            .accessibilityLabel("Font size \(Int(liveFitResult.fontSize.rounded())) points")

                        Button {
                            withAnimation(layoutAnim) {
                                settings.resetSmartTextFit()
                            }
                        } label: {
                            Label("Reset", systemImage: "arrow.counterclockwise")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.textSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Reset Smart Text Fit formatting")
                    }

                    // Continuous compression <-> expansion slider
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("Compression / Expansion")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                            Spacer()
                            Text(liveFitResult.adjustmentPercentLabel)
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Slider(
                            value: Binding(
                                get: { settings.smartTextFitAutoFit ? liveFitResult.effectiveAdjustment : settings.smartTextFitAdjustment },
                                set: { val in
                                    settings.smartTextFitEnabled = true
                                    settings.smartTextFitAutoFit = false
                                    settings.smartTextFitAdjustment = val
                                }
                            ),
                            in: SmartTextFitConfiguration.minAdjustment...SmartTextFitConfiguration.maxAdjustment
                        )
                        .tint(palette.accent)
                        .accessibilityLabel("Text compression and expansion")
                        .accessibilityValue(liveFitResult.adjustmentPercentLabel)
                    }
                }
                .padding(16)

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Enable Smart Text Fit",
                    subtitle: "Constrain script layout inside the camera viewing area during live teleprompter sessions.",
                    icon: "viewfinder",
                    isOn: $settings.smartTextFitEnabled,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Automatic fitting",
                    subtitle: "Automatically adapt layout whenever your script, overlay size, or display orientation changes.",
                    icon: "sparkles",
                    isOn: Binding(
                        get: { settings.smartTextFitAutoFit },
                        set: { enabled in
                            if enabled { settings.smartTextFitEnabled = true }
                            settings.smartTextFitAutoFit = enabled
                        }
                    ),
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Show viewing-area boundary guide",
                    subtitle: "Display an unobtrusive viewfinder outline marking the camera's optimal eye-contact zone.",
                    icon: "rectangle.dashed",
                    isOn: $settings.smartTextFitShowGuide,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Camera / teleprompter setup",
                    subtitle: settings.smartTextFitLensPreset.eyeContactGuidance,
                    icon: settings.smartTextFitLensPreset.systemImage,
                    palette: palette
                ) {
                    Picker(
                        "Camera setup",
                        selection: Binding(
                            get: { settings.smartTextFitLensPreset },
                            set: { preset in
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                    settings.smartTextFitEnabled = true
                                    settings.applySmartTextFitPreset(preset)
                                }
                            }
                        )
                    ) {
                        ForEach(CameraLensPreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                    .accessibilityLabel("Camera or teleprompter setup")
                }

                SettingsRowDivider(palette: palette)

                VStack(spacing: 12) {
                    HStack(spacing: 12) {
                        Text("Horizontal safe zone")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.textPrimary)
                            .frame(width: 140, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { settings.smartTextFitSafeZoneWidth },
                                set: { val in
                                    settings.smartTextFitEnabled = true
                                    settings.smartTextFitLensPreset = .custom
                                    settings.smartTextFitSafeZoneWidth = val
                                }
                            ),
                            in: CameraSafeZone.minWidthRatio...CameraSafeZone.maxWidthRatio
                        )
                        .tint(palette.accent)
                        .accessibilityLabel("Horizontal safe zone")
                        .accessibilityValue("\(Int((settings.smartTextFitSafeZoneWidth * 100).rounded())) percent")
                        Text("\(Int((settings.smartTextFitSafeZoneWidth * 100).rounded()))%")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .frame(width: 40, alignment: .trailing)
                    }

                    HStack(spacing: 12) {
                        Text("Vertical safe zone")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.textPrimary)
                            .frame(width: 140, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { settings.smartTextFitSafeZoneHeight },
                                set: { val in
                                    settings.smartTextFitEnabled = true
                                    settings.smartTextFitLensPreset = .custom
                                    settings.smartTextFitSafeZoneHeight = val
                                }
                            ),
                            in: CameraSafeZone.minHeightRatio...CameraSafeZone.maxHeightRatio
                        )
                        .tint(palette.accent)
                        .accessibilityLabel("Vertical safe zone")
                        .accessibilityValue("\(Int((settings.smartTextFitSafeZoneHeight * 100).rounded())) percent")
                        Text("\(Int((settings.smartTextFitSafeZoneHeight * 100).rounded()))%")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .frame(width: 40, alignment: .trailing)
                    }

                    HStack(spacing: 12) {
                        Text("Lens vertical offset")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.textPrimary)
                            .frame(width: 140, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { settings.smartTextFitSafeZoneVerticalOffset },
                                set: { val in
                                    settings.smartTextFitEnabled = true
                                    settings.smartTextFitLensPreset = .custom
                                    settings.smartTextFitSafeZoneVerticalOffset = val
                                }
                            ),
                            in: CameraSafeZone.minVerticalOffsetRatio...CameraSafeZone.maxVerticalOffsetRatio
                        )
                        .tint(palette.accent)
                        .accessibilityLabel("Lens vertical offset")
                        .accessibilityValue("\(Int((settings.smartTextFitSafeZoneVerticalOffset * 100).rounded())) percent")
                        Text("\(Int((settings.smartTextFitSafeZoneVerticalOffset * 100).rounded()))%")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }

            SettingsSection(title: "Smart coaching & recovery", palette: palette) {
                SettingsToggleRow(
                    title: "Smart Retake recovery",
                    subtitle: "Automatically rewind when you restart a sentence mid-take, or press ← manually.",
                    icon: "arrow.counterclockwise",
                    isOn: $settings.smartRetakeEnabled,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Live pacing coach",
                    subtitle: "Track live words-per-minute and schedule delta against your script's target pace.",
                    icon: "gauge.with.needle",
                    isOn: $settings.showPacingCoach,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsToggleRow(
                    title: "Keep screen awake",
                    subtitle: "Prevent macOS from dimming or sleeping the display during long reads.",
                    icon: "sun.max",
                    isOn: $settings.keepScreenAwake,
                    palette: palette
                )
            }
        }
    }

    // MARK: - Actions & Helpers

    private func handleEscape() {
        if isSearching {
            searchQuery = ""
        } else {
            closeSettings()
        }
    }

    func closeSettings() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func syncNetworkDraftsFromSettings() {
        browserPortDraft = String(settings.browserServerPort)
        directorPortDraft = String(settings.directorServerPort)
        obsHostDraft = settings.obsHost
        obsPortDraft = String(settings.obsPort)
        rambleLLMEndpointDraft = settings.rambleLocalLLMEndpoint
        rambleLLMModelDraft = settings.rambleLocalLLMModel
        rambleLLMProbeMessage = nil
        rambleLLMProbeSucceeded = false
    }

    private func ensureLocalModelSelection() {
        guard !modelStore.models.isEmpty else { return }
        if settings.localModelFilename.isEmpty || modelStore.model(named: settings.localModelFilename) == nil {
            settings.localModelFilename = modelStore.models[0].filename
        }
    }

    private func iCloudStatusColor(_ status: ScriptSyncStatus) -> Color {
        switch status {
        case .idle:        return palette.statusSuccess
        case .syncing:     return palette.accent
        case .offline:     return palette.statusWarning
        case .unavailable: return palette.textTertiary
        case .disabled:    return palette.textTertiary
        }
    }

    private func syncPreviewVisibility() {
        previewCursorTask?.cancel()
        previewCursorTask = nil
        guard shouldRenderOverlayPreview else {
            previewController.dismiss()
            return
        }
        previewController.show(settings: settings, library: library)
        if settings.followCursorWhenUndocked && settings.overlayMode == .floating {
            previewCursorTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, shouldRenderOverlayPreview,
                      settings.followCursorWhenUndocked,
                      settings.overlayMode == .floating else { return }
                previewController.animateToCursor(settings: settings)
            }
        }
    }

    private func loadSupportedLocalesIfNeeded() async {
        let currentIdentifier = Locale.current.identifier
        if !Self.cachedLocales.isEmpty && Self.cachedLocaleIdentifier == currentIdentifier {
            supportedLocales = Self.cachedLocales
            return
        }
        let locales = await Task.detached(priority: .userInitiated) {
            let current = Locale.current
            return SFSpeechRecognizer.supportedLocales()
                .map { locale in
                    LocalizedSpeechLocale(
                        id: locale.identifier,
                        displayName: current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
                    )
                }
                .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        }.value
        guard !Task.isCancelled else { return }
        Self.cachedLocales = locales
        Self.cachedLocaleIdentifier = currentIdentifier
        supportedLocales = locales
    }

    func refreshMicrophones() {
        availableMics = AudioInputDevice.allInputDevices()
    }

    private var cameraDropdownOptions: [SettingsDropdownOption] {
        var options: [SettingsDropdownOption] = [
            SettingsDropdownOption(id: "", label: "Automatic (System Preferred)")
        ]
        options.append(contentsOf: availableCameras.map { device in
            let suffix = device.isSuspended ? "\(device.kind.label) · Suspended" : device.kind.label
            return SettingsDropdownOption(
                id: device.uniqueID,
                label: "\(device.localizedName) (\(suffix))"
            )
        })
        if !settings.selectedCameraUID.isEmpty,
           !availableCameras.contains(where: { $0.uniqueID == settings.selectedCameraUID }) {
            options.append(
                SettingsDropdownOption(
                    id: settings.selectedCameraUID,
                    label: "Saved Camera (Unavailable)"
                )
            )
        }
        return options
    }

    func refreshCameras() {
        #if BENCHMARK
        availableCameras = []
        #else
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            availableCameras = []
            return
        }
        availableCameras = MacCameraSessionCoordinator.shared.refreshAvailableDevicesSnapshot()
        #endif
    }

    func refreshScreens() {
        availableScreens = NSScreen.screens.filter { $0 != NSScreen.main }
        if let first = availableScreens.first,
           !availableScreens.contains(where: { $0.displayID == settings.externalScreenID }) {
            settings.externalScreenID = first.displayID
        }
    }

    func refreshOverlayScreens() {
        overlayScreens = NSScreen.screens
        if let main = NSScreen.main ?? overlayScreens.first {
            if !overlayScreens.contains(where: { $0.displayID == settings.pinnedScreenID }) {
                settings.pinnedScreenID = main.displayID
            }
            if !overlayScreens.contains(where: { $0.displayID == settings.fullscreenScreenID }) {
                settings.fullscreenScreenID = main.displayID
            }
        }
    }
}

// MARK: - Auto Advance Delay Option

private enum AutoAdvanceDelayOption: Int, CaseIterable, Identifiable {
    case instant = 0
    case oneSecond = 1
    case threeSeconds = 3
    case fiveSeconds = 5

    var id: Int { rawValue }

    init(seconds: Int) {
        self = AutoAdvanceDelayOption(rawValue: seconds) ?? .threeSeconds
    }

    var label: String {
        switch self {
        case .instant:      return "Instant"
        case .oneSecond:    return "1s"
        case .threeSeconds: return "3s"
        case .fiveSeconds:  return "5s"
        }
    }
}


