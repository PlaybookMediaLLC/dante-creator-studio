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
}

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let lifecycleLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? DanteAppLinks.bundleIdentifier,
        category: "AppLifecycle"
    )
    private var accountChangedObserver: NSObjectProtocol?
    private var becomeActiveObserver: NSObjectProtocol?
    private var willUnmountObserver: NSObjectProtocol?
    private var didMountObserver: NSObjectProtocol?

    func applicationWillFinishLaunching(_ notification: Notification) {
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

        // Set window delegate to intercept close, disable tabs, and make titlebar seamless
        DispatchQueue.main.async {
            for window in NSApp.windows where !(window is NSPanel) {
                window.delegate = self
                window.tabbingMode = .disallowed
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.styleMask.insert(.fullSizeContentView)
            }
            self.removeUnwantedMenus()
            benchAttachProbe(to: NSApp.windows.first { !($0 is NSPanel) && $0.isVisible }, label: "main") { 0 }
        }
        #if BENCHMARK
        Bench.didFinishLaunchingEnded()
        #endif
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        ScriptLibraryStore.shared.recheckLinkedFilesOnAppActive()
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

    private func removeUnwantedMenus() {
        guard let mainMenu = NSApp.mainMenu else { return }
        // Remove View and Window menus (keep Edit for copy/paste)
        let menusToRemove = ["View", "Window"]
        for title in menusToRemove {
            if let index = mainMenu.items.firstIndex(where: { $0.title == title }) {
                mainMenu.removeItem(at: index)
            }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if TextreamService.shared.hasUnsavedChanges {
            guard TextreamService.shared.confirmDiscardIfNeeded() else { return false }
        }
        ScriptLibraryStore.shared.flushLinkedFilesForTermination()
        DictationManager.stopAllActive()
        NSApp.terminate(nil)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard
            TextreamService.shared.overlayController.isShowing,
            let event = NSAppleEventManager.shared().currentAppleEvent,
            event.eventClass == kCoreEventClass,
            event.eventID == kAEQuitApplication,
            event.paramDescriptor(forKeyword: kAEQuitReason) == nil
        else {
            return .terminateNow
        }

        let senderPID = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value ?? 0
        let runningApplication = NSRunningApplication(processIdentifier: pid_t(senderPID))
        let senderName = runningApplication?.localizedName ?? "unknown"
        let senderBundleIdentifier = runningApplication?.bundleIdentifier ?? "unknown"

        lifecycleLogger.warning(
            "Blocked external quit while teleprompter is active; senderPID=\(senderPID, privacy: .public) sender=\(senderName, privacy: .public) bundleIdentifier=\(senderBundleIdentifier, privacy: .public)"
        )
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        DictationManager.stopAllActive()
        ScriptLibraryStore.shared.flushPendingDiskSave()
        ScriptLibraryStore.shared.flushLinkedFilesForTermination()
        TextreamService.shared.overlayController.finalizeBeforeTermination()
        TakeHistoryStore.shared.flushBackgroundIO()
        TextreamService.shared.obsClient.disconnect()
        TextreamService.shared.overlayController.teardownMonitorsForTermination()
        // Release the local model while the process is still fully alive: the
        // native Metal backend asserts if its device tears down during static
        // destruction while a model is still loaded (upstream ggml constraint).
        LocalSpeechEngine.shared.unloadModelSynchronously()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if TextreamService.shared.launchedExternally {
            TextreamService.shared.launchedExternally = false
            NSApp.setActivationPolicy(.regular)
            #if !APP_STORE
            AppUpdateController.shared.scheduleStartupIfEligible()
            #endif
        }
        if !flag {
            // Show existing window instead of letting SwiftUI create a duplicate
            for window in NSApp.windows where !(window is NSPanel) {
                window.makeKeyAndOrderFront(nil)
                return false
            }
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        var importURLs: [URL] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ext == DanteAppLinks.fileExtension {
                TextreamService.shared.openFileAtURL(url)
                for window in NSApp.windows where !(window is NSPanel) {
                    window.makeKeyAndOrderFront(nil)
                }
                NSApp.activate(ignoringOtherApps: true)
            } else if url.isFileURL && ScriptImportFormat.isSupported(url: url) {
                importURLs.append(url)
            } else if TextreamService.allowedVisualReadText(from: url) != nil {
                let wasExternal = TextreamService.shared.launchedExternally
                if TextreamService.shared.handleURL(url), !wasExternal {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
        if !importURLs.isEmpty {
            NSApp.setActivationPolicy(.regular)
            for window in NSApp.windows where !(window is NSPanel) {
                window.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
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
        WindowGroup {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                EmptyView()
            } else {
                ContentView()
                    .preferredColorScheme(settings.appAppearance.colorScheme)
                    .onOpenURL { url in
                        if url.pathExtension.lowercased() == DanteAppLinks.fileExtension {
                            TextreamService.shared.openFileAtURL(url)
                        } else if url.isFileURL && ScriptImportFormat.isSupported(url: url) {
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
                    NotificationCenter.default.post(name: .openSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {
                Button("Quick Composer…") {
                    NotificationCenter.default.post(name: .openQuickComposer, object: nil)
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("Ramble to Script…") {
                    NotificationCenter.default.post(name: .openRambleComposer, object: nil)
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Button("New Script") {
                    NotificationCenter.default.post(name: .newScript, object: nil)
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("Import Script or Presentation…") {
                    TextreamService.shared.openFile()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Link Local Markdown File…") {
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

                Button("Start Prompter") {
                    NotificationCenter.default.post(name: .startPrompter, object: nil)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(service.isPrompterActive)

                Button("Edit Current Line") {
                    service.requestInlineEditFromMenu()
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!service.canEditCurrentLineInline)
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
            }
            CommandGroup(replacing: .windowArrangement) { }
            CommandGroup(replacing: .help) {
                Button("Creator Setup Guide…") {
                    NotificationCenter.default.post(name: .openOnboarding, object: nil)
                }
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
