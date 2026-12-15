//
//  TextreamApp.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import DanteSynthesisKit
import SwiftUI
import OSLog
import TranscribeCpp
#if canImport(CloudKit)
import CloudKit
#endif

extension Notification.Name {
    static let openSettings = Notification.Name("openSettings")
    static let openAbout = Notification.Name("openAbout")
    static let openOnboarding = Notification.Name("openOnboarding")
    static let openQuickComposer = Notification.Name("openQuickComposer")
    static let openRambleComposer = Notification.Name("openRambleComposer")
    static let openTakesHistory = Notification.Name("openTakesHistory")
    static let newScript = Notification.Name("newScript")
    static let linkLocalMarkdownFile = Notification.Name("linkLocalMarkdownFile")
    static let startPrompter = Notification.Name("startPrompter")
    static let formatForTeleprompter = Notification.Name("formatForTeleprompter")
    static let studioWindowWillHide = Notification.Name("studioWindowWillHide")
    static let studioWindowDidReopen = Notification.Name("studioWindowDidReopen")
    static let toggleStudioSidebar = Notification.Name("toggleStudioSidebar")
    static let toggleStudioInspector = Notification.Name("toggleStudioInspector")
    static let selectStudioStage = Notification.Name("selectStudioStage")
    static let openKeyboardShortcuts = Notification.Name("openKeyboardShortcuts")
    static let openFeatureGuide = Notification.Name("openFeatureGuide")
    static let triggerTableRead = Notification.Name("triggerTableRead")
    static let stopTableRead = Notification.Name("stopTableRead")
    static let openRehearsalStudio = Notification.Name("openRehearsalStudio")
    static let openPronunciationEditor = Notification.Name("openPronunciationEditor")
    static let openVoiceoverStudio = Notification.Name("openVoiceoverStudio")
    static let importFromURL = Notification.Name("importFromURL")
    static let toggleFramingPreview = Notification.Name("toggleFramingPreview")
}

enum AppWindowCloseAction: Equatable, Sendable {
    case hideWindow
    case terminate
}

enum AppWindowLifecyclePolicy {
    /// Hide the single studio window in normal `.regular` sessions (or when the
    /// teleprompter is live); only terminate on close when launched invisibly
    /// in `.accessory` mode with no active prompter (`#146` D7 / COR-5 / FAIL-5).
    static func closeAction(
        activationPolicy: NSApplication.ActivationPolicy,
        isPrompterActive: Bool
    ) -> AppWindowCloseAction {
        if activationPolicy != .regular && !isPrompterActive {
            return .terminate
        }
        return .hideWindow
    }

    /// Never demote an already-`.regular` running app to `.accessory` when a
    /// `dante://read` URL arrives (`#146` D7 / FAIL-5).
    static func shouldDemoteToAccessoryOnExternalURL(
        currentActivationPolicy: NSApplication.ActivationPolicy,
        wasLaunchedExternally: Bool
    ) -> Bool {
        guard !wasLaunchedExternally else { return false }
        return currentActivationPolicy != .regular
    }

    /// Never let AppKit's automatic last-window-closed timer terminate Dante.
    /// SwiftUI's single-window `Window` scene defaults to terminating when the
    /// last non-panel `NSWindow` is ordered out — which includes `hideMainWindow()`
    /// on Start Prompter (while `PrompterPanel` is an `NSPanel`), D7 hide-on-close,
    /// and `dante://read` cold launches before `application(_:open:)` fires.
    /// Explicit quit (`⌘Q`), idle `.accessory` close in `windowShouldClose(_:)`,
    /// and cold `.accessory` prompter completion call `NSApp.terminate(nil)` directly.
    static func shouldTerminateAfterLastWindowClosed() -> Bool {
        false
    }

    /// Terminates headless `.accessory` sessions spawned strictly for a cold
    /// `dante://read` (or macOS Service) take once the prompter completes with
    /// no visible Studio window, while keeping normal `.regular` sessions alive.
    static func shouldTerminateAfterPrompterComplete(
        activationPolicy: NSApplication.ActivationPolicy,
        launchedExternally: Bool,
        hasVisibleMainWindow: Bool
    ) -> Bool {
        activationPolicy != .regular && launchedExternally && !hasVisibleMainWindow
    }

    /// Identifies the primary Studio window using visibility-invariant AppKit
    /// traits (surviving `orderOut(nil)`, unlike `NSWindow.canBecomeMain` which
    /// flips to `false` when hidden) while excluding `NSPanel` overlays, sheets,
    /// non-normal-level windows, and borderless auxiliary system windows such as
    /// `TUINSWindow` (`styleMask == .fullSizeContentView`, `.titled == false`).
    /// Note: SwiftUI single-window `Window` scenes set `isExcludedFromWindowsMenu = true`,
    /// so `isExcludedFromWindowsMenu` must NOT disqualify a candidate.
    static func isMainStudioWindowCandidate(
        isPanel: Bool,
        hasSheetParent: Bool,
        isNormalLevel: Bool,
        isTitled: Bool
    ) -> Bool {
        !isPanel && !hasSheetParent && isNormalLevel && isTitled
    }

    @MainActor
    static func isMainStudioWindowCandidate(_ window: NSWindow) -> Bool {
        isMainStudioWindowCandidate(
            isPanel: window is NSPanel,
            hasSheetParent: window.sheetParent != nil,
            isNormalLevel: window.level == .normal,
            isTitled: window.styleMask.contains(.titled)
        )
    }
}

private struct StudioMainWindowBinder: NSViewRepresentable {
    let onWindowAttached: (NSWindow) -> Void

    final class TrackingView: NSView {
        var onWindowAttached: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                onWindowAttached?(window)
            }
        }
    }

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onWindowAttached = onWindowAttached
        return view
    }

    func updateNSView(_ nsView: TrackingView, context: Context) {
        nsView.onWindowAttached = onWindowAttached
        if let window = nsView.window {
            onWindowAttached(window)
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// Live reference to the SwiftUI-owned `AppDelegate` adaptor instance.
    /// In SwiftUI `App` lifecycle apps, `NSApp.delegate` is `SwiftUI.AppDelegate`
    /// (a forwarding proxy), so `NSApp.delegate as? AppDelegate` returns `nil`.
    static weak var shared: AppDelegate?

    private let lifecycleLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? DanteAppLinks.bundleIdentifier,
        category: "AppLifecycle"
    )
    weak var mainStudioWindow: NSWindow?
    private var windowVisibilityGeneration: UInt64 = 0
    private(set) var allowsHeadlessAccessoryTermination = false
    private var accountChangedObserver: NSObjectProtocol?
    private var becomeActiveObserver: NSObjectProtocol?
    private var willUnmountObserver: NSObjectProtocol?
    private var didMountObserver: NSObjectProtocol?

    override init() {
        super.init()
        if AppDelegate.shared == nil {
            AppDelegate.shared = self
        }
    }

    func registerMainStudioWindow(_ window: NSWindow) {
        guard AppWindowLifecyclePolicy.isMainStudioWindowCandidate(window) else { return }
        if mainStudioWindow === window && window.delegate === self {
            return
        }
        mainStudioWindow = window
        if window.delegate !== self {
            window.delegate = self
        }
        window.tabbingMode = .disallowed
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
    }

    func resolveMainStudioWindow() -> NSWindow? {
        if let mainStudioWindow {
            return mainStudioWindow
        }
        let candidates = NSApp.windows.filter { AppWindowLifecyclePolicy.isMainStudioWindowCandidate($0) }
        let candidate = candidates.first { ($0.identifier?.rawValue.hasPrefix("main") ?? false) }
            ?? candidates.first
        if let candidate {
            registerMainStudioWindow(candidate)
        }
        return candidate
    }

    func hideMainStudioWindow(force: Bool = false) {
        windowVisibilityGeneration &+= 1
        let expectedGeneration = windowVisibilityGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.windowVisibilityGeneration == expectedGeneration,
                  force || TextreamService.shared.isPrompterActive || TextreamService.shared.launchedExternally else {
                return
            }
            if let window = self.resolveMainStudioWindow() {
                window.makeFirstResponder(nil)
                window.orderOut(nil)
            }
        }
    }

    func showMainStudioWindow(dismissSettings: Bool = false, allowBackgroundUpdateCheck: Bool = true) {
        windowVisibilityGeneration &+= 1
        #if !APP_STORE
        let wasWindowHidden = !(resolveMainStudioWindow()?.isVisible ?? false)
        #endif
        if TextreamService.shared.launchedExternally {
            TextreamService.shared.launchedExternally = false
            NSApp.setActivationPolicy(.regular)
            #if !APP_STORE
            AppUpdateController.shared.scheduleStartupIfEligible()
            #endif
        }
        #if !APP_STORE
        if allowBackgroundUpdateCheck && wasWindowHidden {
            AppUpdateController.shared.checkForUpdatesInBackgroundIfNeeded()
        }
        #endif
        if dismissSettings {
            NotificationCenter.default.post(name: .studioWindowDidReopen, object: nil)
        }
        if let window = resolveMainStudioWindow() {
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        NSWindow.allowsAutomaticWindowTabbing = false
        let launchedByURL: Bool
        if let event = NSAppleEventManager.shared().currentAppleEvent {
            launchedByURL = event.eventClass == kInternetEventClass
        } else {
            launchedByURL = false
        }
        if launchedByURL {
            TextreamService.shared.launchedExternally = true
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if BENCHMARK
        Bench.didFinishLaunchingBegan()
        #endif
        NotchSettings.shared.appAppearance.applyToApplication()
        NSApp.servicesProvider = TextreamService.shared
        NSUpdateDynamicServices()
        benchLog("launch.step", ["name": "services"])

        // Route native transcribe.cpp diagnostics to the system log. ggml emits
        // verbose per-kernel detail at info level; keep only warnings/errors.
        let logSubsystem = Bundle.main.bundleIdentifier ?? DanteAppLinks.bundleIdentifier
        Transcribe.setLogHandler { level, message in
            guard level == .warn || level == .error else { return }
            let logger = Logger(subsystem: logSubsystem, category: "LocalSpeech")
            if level == .error {
                logger.error("\(message, privacy: .public)")
            } else {
                logger.warning("\(message, privacy: .public)")
            }
        }

        if TextreamService.shared.launchedExternally {
            TextreamService.shared.hideMainWindow()
        }

        let isRunningXCTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        allowsHeadlessAccessoryTermination = !isRunningXCTest

        if !isRunningXCTest {
            #if !APP_STORE
            AppUpdateController.shared.scheduleStartupIfEligible()
            #endif
            benchLog("launch.step", ["name": "updateCheck"])

            // Start browser server if enabled
            TextreamService.shared.updateBrowserServer()
            benchLog("launch.step", ["name": "browserServer"])

            // Start director server / LAN Bonjour sync bridge if enabled
            TextreamService.shared.updateDirectorServer()
            benchLog("launch.step", ["name": "directorServer"])

            // Connect to OBS Studio WebSocket if enabled
            TextreamService.shared.updateOBSConnection()
            benchLog("launch.step", ["name": "obsWebSocket"])

            // Install Pillar 06 (#94 / #101a) memory/thermal watchdogs & audio route observers
            SpeechResourceArbiter.shared.installSystemWatchdogs()
            AudioRoutingCoordinator.shared.installSystemObservers()
            AudioRoutingCoordinator.shared.livePrivateCuesOptIn = NotchSettings.shared.allowDirectorSpokenCues
            AudioRoutingCoordinator.shared.screenCaptureDisclosureAccepted = NotchSettings.shared.screenCaptureCueDisclosureAccepted
            AudioRoutingCoordinator.shared.usbLoopbackVerified = NotchSettings.shared.usbLoopbackVerified
            AudioRoutingCoordinator.shared.selectedSecondaryCueDeviceUID = NotchSettings.shared.selectedSecondaryCueDeviceUID.isEmpty
                ? nil
                : NotchSettings.shared.selectedSecondaryCueDeviceUID
            _ = RecordingCueScheduler.shared

            configureCloudKitPushSyncIfEligible()
            configureVolumeLifecycleObservers()
        }

        // Capture the single studio window, disable tabbing, and keep View/Window menus intact (`#146` D6/D7).
        DispatchQueue.main.async {
            if let window = self.resolveMainStudioWindow() {
                benchAttachProbe(to: window.isVisible ? window : nil, label: "main") { 0 }
            }
        }
        #if BENCHMARK
        Bench.didFinishLaunchingEnded()
        #endif
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        ScriptLibraryStore.shared.recheckLinkedFilesOnAppActive()
        #if !APP_STORE
        AppUpdateController.shared.checkForUpdatesInBackgroundIfNeeded()
        #endif
    }

    func applicationDidResignActive(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        AudioRoutingCoordinator.shared.handleAppSceneInactiveOrBackgrounded()
    }

    private func configureVolumeLifecycleObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        willUnmountObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willUnmountNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            Task { @MainActor in
                await ScriptLibraryStore.shared.localFileSync.handleVolumeWillUnmount(volumeURL: url)
            }
        }
        didMountObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                ScriptLibraryStore.shared.localFileSync.handleVolumeDidMount()
            }
        }
    }

    private func configureCloudKitPushSyncIfEligible() {
        #if APP_STORE && !BENCHMARK && canImport(CloudKit)
        guard !CloudKitScriptSyncTransport.isPreviewOrTestEnvironment() else { return }
        if CloudKitScriptSyncTransport.hasCloudKitEntitlement() && CloudKitScriptSyncTransport.hasAPNSEntitlement() {
            NSApplication.shared.registerForRemoteNotifications()
        }
        accountChangedObserver = NotificationCenter.default.addObserver(
            forName: .CKAccountChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                if CloudKitScriptSyncTransport.hasCloudKitEntitlement() && CloudKitScriptSyncTransport.hasAPNSEntitlement() {
                    NSApplication.shared.registerForRemoteNotifications()
                }
                await ScriptLibraryStore.shared.handleCloudAccountChanged()
                self?.lifecycleLogger.info("Re-evaluated iCloud script sync after account change")
            }
        }
        becomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                await ScriptLibraryStore.shared.syncIfStale(minInterval: 30)
            }
        }
        Task { @MainActor in
            await ScriptLibraryStore.shared.startCloudSyncOnLaunch()
        }
        #endif
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        lifecycleLogger.info("Registered macOS app for CloudKit silent push notifications")
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        lifecycleLogger.warning("CloudKit push notification registration unavailable: \(error.localizedDescription, privacy: .public)")
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        #if canImport(CloudKit)
        guard CloudKitScriptSyncTransport.isScriptSyncNotification(userInfo) else { return }
        Task { @MainActor in
            await ScriptLibraryStore.shared.handleRemoteCloudKitNotification()
        }
        #endif
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let action = AppWindowLifecyclePolicy.closeAction(
            activationPolicy: NSApp.activationPolicy(),
            isPrompterActive: TextreamService.shared.isPrompterActive
        )
        if action == .terminate {
            NSApp.terminate(nil)
            return false
        }

        // Standard macOS hide-on-close (`#146` D7): keep Dock icon, active prompter,
        // LAN servers, and OBS connection alive; stop only non-prompter studio audio
        // and flush pending saves cleanly in the background.
        DictationManager.stopAllActive()
        MacCameraSessionCoordinator.shared.stop(owner: .filmPreflight, reason: .windowHidden)
        let activePrompterRecognizer = TextreamService.shared.isPrompterActive
            ? TextreamService.shared.overlayController.speechRecognizer
            : nil
        SpeechRecognizer.stopAllActive(excluding: activePrompterRecognizer)
        NotificationCenter.default.post(name: .studioWindowWillHide, object: nil)
        ScriptLibraryStore.shared.flushPendingDiskSave()
        Task { @MainActor in
            ScriptLibraryStore.shared.flushLinkedFilesForTermination()
        }
        sender.makeFirstResponder(nil)
        sender.orderOut(nil)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        AppWindowLifecyclePolicy.shouldTerminateAfterLastWindowClosed()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if TextreamService.shared.overlayController.isShowing,
           let event = NSAppleEventManager.shared().currentAppleEvent,
           event.eventClass == kCoreEventClass,
           event.eventID == kAEQuitApplication,
           event.paramDescriptor(forKeyword: kAEQuitReason) == nil {
            let senderPID = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value ?? 0
            let runningApplication = NSRunningApplication(processIdentifier: pid_t(senderPID))
            let senderName = runningApplication?.localizedName ?? "unknown"
            let senderBundleIdentifier = runningApplication?.bundleIdentifier ?? "unknown"

            lifecycleLogger.warning(
                "Blocked external quit while teleprompter is active; senderPID=\(senderPID, privacy: .public) sender=\(senderName, privacy: .public) bundleIdentifier=\(senderBundleIdentifier, privacy: .public)"
            )
            return .terminateCancel
        }

        if TextreamService.shared.currentFileURL != nil && TextreamService.shared.hasUnsavedChanges {
            if TextreamService.shared.overlayController.isShowing {
                TextreamService.shared.overlayController.dismiss()
            }
            if TextreamService.shared.externalDisplayController.isShowing {
                TextreamService.shared.externalDisplayController.dismiss()
            }
            showMainStudioWindow(dismissSettings: false, allowBackgroundUpdateCheck: false)
            let canProceed = TextreamService.shared.confirmDiscardIfNeeded(
                informativeText: "Do you want to save your changes before quitting Dante for Creators?"
            )
            if !canProceed {
                return .terminateCancel
            }
        }

        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        DictationManager.stopAllActive()
        SpeechRecognizer.stopAllActive()
        ScriptLibraryStore.shared.flushPendingDiskSave()
        ScriptLibraryStore.shared.flushLinkedFilesForTermination()
        TextreamService.shared.overlayController.finalizeBeforeTermination()
        TakeHistoryStore.shared.flushBackgroundIO()
        TextreamService.shared.obsClient.disconnect()
        TextreamService.shared.overlayController.teardownMonitorsForTermination()
        MacCameraSessionCoordinator.shared.stopAll(reason: .appTerminating, waitForTerminationDrain: true)
        // Release the local model while the process is still fully alive: the
        // native Metal backend asserts if its device tears down during static
        // destruction while a model is still loaded (upstream ggml constraint).
        LocalSpeechEngine.shared.unloadModelSynchronously()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainStudioWindow(dismissSettings: true)
        return !flag ? false : true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        var importURLs: [URL] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ext == DanteAppLinks.fileExtension {
                guard TextreamService.shared.confirmDiscardIfNeeded() else { continue }
                TextreamService.shared.openFileAtURL(url)
                showMainStudioWindow(dismissSettings: true)
            } else if url.isFileURL && ScriptImportFormat.isSupported(url: url) {
                importURLs.append(url)
            } else if TextreamService.allowedVisualReadText(from: url) != nil {
                let wasExternal = TextreamService.shared.launchedExternally
                if TextreamService.shared.handleURL(url),
                   AppWindowLifecyclePolicy.shouldDemoteToAccessoryOnExternalURL(
                       currentActivationPolicy: NSApp.activationPolicy(),
                       wasLaunchedExternally: wasExternal
                   ) {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
        if !importURLs.isEmpty {
            showMainStudioWindow(dismissSettings: true)
            TextreamService.shared.requestImport(urls: importURLs)
        }
    }
}

@main
struct TextreamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var settings = NotchSettings.shared
    @State private var takeHistory = TakeHistoryStore.shared
    @ObservedObject private var service = TextreamService.shared
    #if !APP_STORE
    @State private var updateController = AppUpdateController.shared
    #endif

    var body: some Scene {
        Window("Dante for Creators", id: "main") {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                EmptyView()
            } else {
                ContentView()
                    .background(
                        StudioMainWindowBinder { window in
                            appDelegate.registerMainStudioWindow(window)
                        }
                    )
                    .preferredColorScheme(settings.appAppearance.colorScheme)
                    .onOpenURL { url in
                        if url.pathExtension.lowercased() == DanteAppLinks.fileExtension {
                            guard TextreamService.shared.confirmDiscardIfNeeded() else { return }
                            TextreamService.shared.openFileAtURL(url)
                            appDelegate.showMainStudioWindow(dismissSettings: true)
                        } else if url.isFileURL && ScriptImportFormat.isSupported(url: url) {
                            appDelegate.showMainStudioWindow(dismissSettings: true)
                            TextreamService.shared.requestImport(urls: [url])
                        } else {
                            _ = TextreamService.shared.handleURL(url)
                        }
                    }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 700)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Dante for Creators") {
                    appDelegate.showMainStudioWindow(dismissSettings: false)
                    NotificationCenter.default.post(name: .openAbout, object: nil)
                }
                #if !APP_STORE
                Divider()
                if let readyVersion = updateController.readyToInstallVersion {
                    Button("Install Update (v\(readyVersion))…") {
                        updateController.installStagedUpdateNow()
                    }
                } else {
                    Button("Check for Updates…") {
                        updateController.checkForUpdates()
                    }
                    .disabled(!updateController.canTriggerManualCheck)
                }
                #endif
            }
            CommandGroup(after: .appSettings) {
                Button("Settings…") {
                    appDelegate.showMainStudioWindow(dismissSettings: false)
                    NotificationCenter.default.post(name: .openSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {
                Button("Quick Composer & Command Palette…") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .openQuickComposer, object: nil)
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("Ramble to Script…") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .openRambleComposer, object: nil)
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Button("New Script") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .newScript, object: nil)
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("Import Script or Presentation…") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    TextreamService.shared.openFile()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Import from URL…") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .importFromURL, object: nil)
                }
                .keyboardShortcut("u", modifiers: [.command, .shift])
                .disabled(service.isPrompterActive || settings.directorModeEnabled)

                Button("Link Local Markdown File…") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .linkLocalMarkdownFile, object: nil)
                }
                .keyboardShortcut("o", modifiers: [.command, .option])
                .disabled(service.currentFileURL != nil)

                Divider()

                Button("Save") {
                    TextreamService.shared.saveFile()
                }
                .keyboardShortcut("s", modifiers: .command)

                Button("Save As…") {
                    TextreamService.shared.saveFileAs()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])

                Button("Takes History…") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .openTakesHistory, object: nil)
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])

                Menu("Export Last Take") {
                    let activeRecord = service.lastTakeRecord
                    let latestEntry = takeHistory.latestExportableEntry
                    let hasCaptions: Bool = {
                        if let activeRecord { return !activeRecord.wordTimings.isEmpty }
                        return latestEntry?.hasCaptions ?? false
                    }()
                    let hasMarkers: Bool = {
                        if let activeRecord { return !activeRecord.markers.isEmpty }
                        return latestEntry?.hasMarkers ?? false
                    }()

                    ForEach(TakeExportFormat.markerAndCaptionFormats) { format in
                        Button(format.label) {
                            service.exportLastTake(format: format)
                        }
                        .disabled(!format.isEnabled(hasCaptions: hasCaptions, hasMarkers: hasMarkers))
                    }

                    Divider()

                    ForEach(TakeExportFormat.transcriptFormats) { format in
                        Button(format.label) {
                            service.exportLastTake(format: format)
                        }
                        .disabled(!format.isEnabled(hasCaptions: hasCaptions, hasMarkers: hasMarkers))
                    }

                    Divider()

                    ForEach(TakeExportFormat.roughCutFormats) { format in
                        Button(format.label) {
                            service.exportLastTake(format: format)
                        }
                        .disabled(!format.isEnabled(hasCaptions: hasCaptions, hasMarkers: hasMarkers))
                    }
                }
                .disabled(service.lastTakeRecord == nil && takeHistory.latestExportableEntry == nil)

                Menu("Export Script Chapters") {
                    ForEach([TakeExportFormat.fcpxml, .edl, .premiereCSV]) { format in
                        Button(format.label) {
                            if let active = ScriptLibraryStore.shared.activeScript {
                                TextreamService.shared.exportScriptChapters(for: active, format: format)
                            }
                        }
                    }
                }
                .disabled(ScriptLibraryStore.shared.activeScript == nil)

                Divider()

                Button(service.isPrompterActive ? "Stop Prompter" : "Start Prompter") {
                    if service.isPrompterActive {
                        service.overlayController.dismiss()
                    } else {
                        NotificationCenter.default.post(name: .startPrompter, object: nil)
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)

                Button("Edit Current Line") {
                    service.requestInlineEditFromMenu()
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!service.canEditCurrentLineInline)

                Button("Toggle Framing Preview") {
                    if service.isPrompterActive {
                        service.overlayController.toggleCameraPreview()
                    } else {
                        appDelegate.showMainStudioWindow(dismissSettings: true)
                        NotificationCenter.default.post(name: .toggleFramingPreview, object: nil)
                    }
                }
                .keyboardShortcut("k", modifiers: [.command, .option])
                .disabled(
                    (!service.isPrompterActive && settings.directorModeEnabled)
                        || service.overlayController.takeSession.isAwaitingOBSStart
                        || service.overlayController.overlayContent.isInlineEditing
                )
            }
            CommandGroup(after: .textEditing) {
                Divider()
                Button("Format for Teleprompter") {
                    NotificationCenter.default.post(name: .formatForTeleprompter, object: nil)
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(
                    service.isPrompterActive
                        || settings.directorModeEnabled
                        || !service.currentPageText.contains(where: { !$0.isWhitespace && !$0.isNewline })
                )

                Button("Table Read (Play / Pause)") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .triggerTableRead, object: nil)
                }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(
                    service.isPrompterActive
                        || settings.directorModeEnabled
                        || (!service.pages.contains(where: { $0.contains(where: { !$0.isWhitespace && !$0.isNewline }) })
                            && !(service.activeHookText?.contains(where: { !$0.isWhitespace && !$0.isNewline }) ?? false))
                )

                Button("Stop Table Read") {
                    NotificationCenter.default.post(name: .stopTableRead, object: nil)
                }
                .keyboardShortcut("l", modifiers: [.command, .option, .shift])
                .disabled(service.isPrompterActive || settings.directorModeEnabled)

                Button("Rehearsal Studio…") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .openRehearsalStudio, object: nil)
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(service.isPrompterActive || settings.directorModeEnabled)

                Button("Pronunciations…") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .openPronunciationEditor, object: nil)
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(service.isPrompterActive || settings.directorModeEnabled)

                Button("Voiceover Studio…") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .openVoiceoverStudio, object: nil)
                }
                .keyboardShortcut("v", modifiers: [.command, .option])
                .disabled(service.isPrompterActive || settings.directorModeEnabled)
            }
            CommandGroup(after: .sidebar) {
                Button("Toggle Sidebar") {
                    appDelegate.showMainStudioWindow(dismissSettings: false)
                    NotificationCenter.default.post(name: .toggleStudioSidebar, object: nil)
                }
                .keyboardShortcut("s", modifiers: [.command, .option])

                Button("Toggle Inspector") {
                    appDelegate.showMainStudioWindow(dismissSettings: false)
                    NotificationCenter.default.post(name: .toggleStudioInspector, object: nil)
                }
                .keyboardShortcut("i", modifiers: [.command, .option])

                Divider()

                Button("Write Stage") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .selectStudioStage, object: "write")
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("Rehearse Stage") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .selectStudioStage, object: "rehearse")
                }
                .keyboardShortcut("2", modifiers: .command)

                Button("Film Stage") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .selectStudioStage, object: "film")
                }
                .keyboardShortcut("3", modifiers: .command)

                Button("Review Stage") {
                    appDelegate.showMainStudioWindow(dismissSettings: true)
                    NotificationCenter.default.post(name: .selectStudioStage, object: "review")
                }
                .keyboardShortcut("4", modifiers: .command)

                Divider()

                Menu("Appearance") {
                    ForEach(AppAppearance.allCases) { appearance in
                        Button {
                            settings.appAppearance = appearance
                            appearance.applyToApplication()
                        } label: {
                            if settings.appAppearance == appearance {
                                Label(appearance.label, systemImage: "checkmark")
                            } else {
                                Text(appearance.label)
                            }
                        }
                    }
                }
            }
            CommandGroup(after: .windowList) {
                Button("Show Studio Window") {
                    appDelegate.showMainStudioWindow(dismissSettings: false)
                }
                .keyboardShortcut("0", modifiers: .command)
            }
            CommandGroup(replacing: .help) {
                Button("Creator Setup Guide…") {
                    appDelegate.showMainStudioWindow(dismissSettings: false)
                    NotificationCenter.default.post(name: .openOnboarding, object: nil)
                }
                Button("What can Dante do?…") {
                    appDelegate.showMainStudioWindow(dismissSettings: false)
                    NotificationCenter.default.post(name: .openFeatureGuide, object: nil)
                }
                Button("Keyboard Shortcuts…") {
                    appDelegate.showMainStudioWindow(dismissSettings: false)
                    NotificationCenter.default.post(name: .openKeyboardShortcuts, object: nil)
                }
                .keyboardShortcut("/", modifiers: .command)
                Divider()
                Button("Dante for Creators Support") {
                    NSWorkspace.shared.open(DanteAppLinks.supportURL)
                }
                Button("Privacy Policy") {
                    NSWorkspace.shared.open(DanteAppLinks.privacyURL)
                }
            }
        }
    }
}
