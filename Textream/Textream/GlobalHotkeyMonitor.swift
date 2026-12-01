//
//  GlobalHotkeyMonitor.swift
//  Dante for Creators (macOS)
//
//  Session-scoped local + global macOS key monitoring for presenter clickers,
//  USB/Bluetooth foot pedals (F13–F19), and studio hotkeys, with Accessibility /
//  Input Monitoring TCC lifecycle management and macOS pre-roll studio audio cues.
//
//  Zero-Keystroke-Inspection Contract:
//  - Global monitoring is installed ONLY while a teleprompter session is actively
//    showing and is torn down synchronously on dismiss, close, or termination.
//  - The global monitor handler reads ONLY `event.keyCode`, normalized
//    `event.modifierFlags`, and `event.isARepeat`. It NEVER reads `event.characters`
//    or `event.charactersIgnoringModifiers`, and NEVER logs, stores, or transmits
//    any raw event or keyCode.
//  - Honors macOS Secure Event Input (`IsSecureEventInputEnabled()`).
//

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Observation

extension Notification.Name {
    static let accessibilityTrustDidChange = Notification.Name("dante.mac.accessibilityTrustDidChange")
}

// MARK: - Monitor Status & Event Filter

enum GlobalHotkeyMonitorStatus: Equatable, Sendable {
    /// Both local and global key monitors are installed and active.
    case globalActive
    /// Global hotkeys are enabled, but macOS Accessibility / Input Monitoring is not granted.
    /// Local monitor remains active as a graceful fallback.
    case localOnlyNeedsAccessibility
    /// macOS reports trust, but SkyLight returned `nil` for the global monitor (typically after
    /// enabling Input Monitoring for the first time); Quit & Reopen activates global monitoring.
    case localOnlyNeedsRelaunch
    /// User disabled global hotkeys; local monitor remains active with no warning banner.
    case localOnlyDisabled

    var needsUserAction: Bool {
        self == .localOnlyNeedsAccessibility || self == .localOnlyNeedsRelaunch
    }
}

struct StudioKeyEvent: Equatable, Sendable {
    let keyCode: UInt16
    let modifierFlags: NSEvent.ModifierFlags
    let isARepeat: Bool
    let isGlobal: Bool
    let isLocalControlFocused: Bool
    let isForegroundTextInputFocused: Bool

    nonisolated init(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        isARepeat: Bool = false,
        isGlobal: Bool = false,
        isLocalControlFocused: Bool = false,
        isForegroundTextInputFocused: Bool = false
    ) {
        self.keyCode = keyCode
        self.modifierFlags = modifierFlags
        self.isARepeat = isARepeat
        self.isGlobal = isGlobal
        self.isLocalControlFocused = isLocalControlFocused
        self.isForegroundTextInputFocused = isForegroundTextInputFocused
    }
}

enum StudioKeyEventFilter {
    /// Dedicated foot-pedal / studio macro function keys (`F13`–`F19`) that remain active
    /// even when a foreground app has a text field focused.
    nonisolated static let dedicatedHardwareKeyCodes: Set<UInt16> = [
        105, // F13
        107, // F14
        113, // F15
        106, // F16
        64,  // F17
        79,  // F18
        80   // F19
    ]

    /// Modifiers that disqualify a keypress from matching a studio binding.
    /// Explicitly excludes `.function`, `.numericPad`, and `.capsLock`, which macOS
    /// attaches to arrows, PageUp/PageDown, and F13–F19.
    nonisolated static let disallowedModifiers: NSEvent.ModifierFlags = [
        .command,
        .option,
        .control,
        .shift
    ]

    static func resolveAction(
        for event: StudioKeyEvent,
        bindings: StudioControlBindings
    ) -> StudioKeyAction? {
        // Local events must never hijack typing or Full Keyboard Access inside Dante's own UI.
        if !event.isGlobal && event.isLocalControlFocused {
            return nil
        }

        let normalizedFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if !normalizedFlags.intersection(disallowedModifiers).isEmpty {
            return nil
        }

        guard let action = bindings.action(forKeyCode: event.keyCode) else {
            return nil
        }

        // Keep Esc (.stop) and E (.editCurrentLine) local-only so typing or closing popups in
        // other apps never interrupts a live take and triggers 0 AX IPC queries.
        if event.isGlobal && (action == .stop || action == .editCurrentLine) {
            return nil
        }

        // When typing in a foreground text field (Zoom chat, OBS search, Notes), suppress
        // typing/navigation keys while keeping dedicated F13–F19 foot pedals responsive.
        if event.isGlobal
            && event.isForegroundTextInputFocused
            && !dedicatedHardwareKeyCodes.contains(event.keyCode) {
            return nil
        }

        // Suppress OS key auto-repeat for discrete toggles so holding a foot pedal never double-fires.
        if event.isARepeat && action != .speedUp && action != .speedDown {
            return nil
        }

        return action
    }
}

// MARK: - Accessibility / Input Monitoring Permission Coordinator

@Observable
@MainActor
final class AccessibilityPermissionMonitor {
    static let shared = AccessibilityPermissionMonitor()

    static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )
    static let inputMonitoringSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
    )

    private(set) var isAccessibilityTrusted: Bool
    private(set) var isListenEventTrusted: Bool

    var canMonitorGlobally: Bool {
        isAccessibilityTrusted || isListenEventTrusted
    }

    @ObservationIgnored let isSandboxed: Bool
    @ObservationIgnored private let checkAccessibility: () -> Bool
    @ObservationIgnored private let checkListenEvent: () -> Bool
    @ObservationIgnored private let requestAccessibilityPrompt: () -> Bool
    @ObservationIgnored private let requestListenEvent: () -> Bool
    @ObservationIgnored private let openSettingsURL: (URL) -> Void
    @ObservationIgnored private let sleep: @MainActor (Duration) async throws -> Void
    @ObservationIgnored private let maxPollTicks: Int
    @ObservationIgnored private let pollInterval: Duration

    @ObservationIgnored nonisolated(unsafe) private var appActiveObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var distributedObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var debounceTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var pollTask: Task<Void, Never>?

    init(
        checkAccessibility: @escaping () -> Bool = { AXIsProcessTrusted() },
        checkListenEvent: @escaping () -> Bool = { CGPreflightListenEventAccess() },
        requestAccessibilityPrompt: @escaping () -> Bool = {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        },
        requestListenEvent: @escaping () -> Bool = { CGRequestListenEventAccess() },
        isSandboxed: Bool = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil,
        openSettingsURL: @escaping (URL) -> Void = { url in
            NSWorkspace.shared.open(url)
        },
        sleep: @escaping @MainActor (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        },
        installSystemObservers: Bool = true,
        maxPollTicks: Int = 45,
        pollInterval: Duration = .seconds(1)
    ) {
        self.checkAccessibility = checkAccessibility
        self.checkListenEvent = checkListenEvent
        self.requestAccessibilityPrompt = requestAccessibilityPrompt
        self.requestListenEvent = requestListenEvent
        self.isSandboxed = isSandboxed
        self.openSettingsURL = openSettingsURL
        self.sleep = sleep
        self.maxPollTicks = max(1, maxPollTicks)
        self.pollInterval = pollInterval
        self.isAccessibilityTrusted = checkAccessibility()
        self.isListenEventTrusted = checkListenEvent()

        if installSystemObservers {
            appActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refresh()
                }
            }

            // Explicit `queue: .main` avoids MainActor executor assertions on XPC callbacks.
            distributedObserver = DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name("com.apple.accessibility.api"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleDebouncedRefresh()
                }
            }
        }
    }

    deinit {
        debounceTask?.cancel()
        pollTask?.cancel()
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
        }
        if let distributedObserver {
            DistributedNotificationCenter.default().removeObserver(distributedObserver)
        }
    }

    @discardableResult
    func refresh() -> Bool {
        let nextAX = checkAccessibility()
        let nextListen = checkListenEvent()
        let changed = (nextAX != isAccessibilityTrusted) || (nextListen != isListenEventTrusted)

        isAccessibilityTrusted = nextAX
        isListenEventTrusted = nextListen

        if canMonitorGlobally {
            stopPolling()
        }

        if changed {
            NotificationCenter.default.post(name: .accessibilityTrustDidChange, object: self)
        }
        return canMonitorGlobally
    }

    /// Triggered strictly from an explicit user click (never silently at launch).
    func requestAccess() {
        if isSandboxed {
            // Inside App Sandbox, AXIsProcessTrustedWithOptions(prompt: true) fails silently
            // on macOS 13–15. Request Input Monitoring and open Privacy settings if still untrusted.
            _ = requestListenEvent()
        } else {
            _ = requestAccessibilityPrompt()
        }

        if !refresh() {
            if isSandboxed, let url = Self.inputMonitoringSettingsURL ?? Self.accessibilitySettingsURL {
                openSettingsURL(url)
            } else if !isSandboxed, let url = Self.accessibilitySettingsURL {
                openSettingsURL(url)
            }
            startBoundedPolling()
        }
    }

    func openSystemSettings() {
        let targetURL = isSandboxed
            ? (Self.inputMonitoringSettingsURL ?? Self.accessibilitySettingsURL)
            : Self.accessibilitySettingsURL
        if let targetURL {
            openSettingsURL(targetURL)
        }
        if !refresh() {
            startBoundedPolling()
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func scheduleDebouncedRefresh() {
        debounceTask?.cancel()
        let sleeper = self.sleep
        debounceTask = Task { @MainActor [weak self] in
            do {
                try await sleeper(.milliseconds(150))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    private func startBoundedPolling() {
        guard !canMonitorGlobally else { return }
        pollTask?.cancel()
        let sleeper = self.sleep
        let ticks = self.maxPollTicks
        let interval = self.pollInterval
        pollTask = Task { @MainActor [weak self] in
            for _ in 0..<ticks {
                do {
                    try await sleeper(interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                if self.refresh() {
                    return
                }
            }
            self?.pollTask = nil
        }
    }

    /// Read-only Accessibility role check on the system-wide focused UI element.
    /// NEVER reads `kAXValueAttribute` or text content.
    static func isForegroundAXTextInputFocused() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.05)
        var focusedRef: CFTypeRef?
        let focusResult = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )
        guard focusResult == .success, let focusedElement = focusedRef else { return false }
        guard CFGetTypeID(focusedElement) == AXUIElementGetTypeID() else { return false }

        let element = unsafeBitCast(focusedElement, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.05)
        var roleRef: CFTypeRef?
        let roleResult = AXUIElementCopyAttributeValue(
            element,
            kAXRoleAttribute as CFString,
            &roleRef
        )
        guard roleResult == .success, let role = roleRef as? String else { return false }

        switch role {
        case kAXTextFieldRole as String,
             kAXTextAreaRole as String,
             kAXComboBoxRole as String,
             "AXSearchField":
            return true
        default:
            return false
        }
    }
}

private final class MonitorCleanupBox: @unchecked Sendable {
    let local: Any?
    let global: Any?
    let remover: (Any) -> Void

    nonisolated init(local: Any?, global: Any?, remover: @escaping (Any) -> Void) {
        self.local = local
        self.global = global
        self.remover = remover
    }

    nonisolated func removeAll() {
        if let local { remover(local) }
        if let global { remover(global) }
    }
}

// MARK: - Session-Scoped Local + Global Key Monitor

@MainActor
final class StudioKeyMonitor {
    typealias LocalMonitorInstaller = (@escaping (NSEvent) -> NSEvent?) -> Any?
    typealias GlobalMonitorInstaller = (@escaping (NSEvent) -> Void) -> Any?
    typealias MonitorRemover = (Any) -> Void

    private(set) var status: GlobalHotkeyMonitorStatus = .localOnlyDisabled
    private(set) var isStarted = false

    private let defaults: UserDefaults
    private let isTrusted: @MainActor () -> Bool
    private let isSecureInputEnabled: @MainActor () -> Bool
    private let isLocalControlFocused: @MainActor () -> Bool
    private let isForegroundTextInputFocused: @MainActor () -> Bool
    private let installLocalMonitor: LocalMonitorInstaller
    private let installGlobalMonitor: GlobalMonitorInstaller
    nonisolated(unsafe) private let removeMonitor: MonitorRemover

    private var cachedBindings: StudioControlBindings
    private var actionHandler: ((StudioKeyAction) -> Void)?
    private var monitorGeneration: UInt64 = 0

    nonisolated(unsafe) private var localToken: Any?
    nonisolated(unsafe) private var globalToken: Any?
    nonisolated(unsafe) private var bindingsObserver: NSObjectProtocol?

    init(
        defaults: UserDefaults = .standard,
        isTrusted: (@MainActor () -> Bool)? = nil,
        isSecureInputEnabled: (@MainActor () -> Bool)? = nil,
        isLocalControlFocused: (@MainActor () -> Bool)? = nil,
        isForegroundTextInputFocused: (@MainActor () -> Bool)? = nil,
        installLocalMonitor: @escaping LocalMonitorInstaller = { handler in
            NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: handler)
        },
        installGlobalMonitor: @escaping GlobalMonitorInstaller = { handler in
            NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handler)
        },
        removeMonitor: @escaping MonitorRemover = { token in
            NSEvent.removeMonitor(token)
        }
    ) {
        self.defaults = defaults
        self.isTrusted = isTrusted ?? { AccessibilityPermissionMonitor.shared.refresh() }
        self.isSecureInputEnabled = isSecureInputEnabled ?? { IsSecureEventInputEnabled() }
        self.isLocalControlFocused = isLocalControlFocused ?? { StudioKeyMonitor.defaultIsLocalControlFocused() }
        self.isForegroundTextInputFocused = isForegroundTextInputFocused ?? { AccessibilityPermissionMonitor.isForegroundAXTextInputFocused() }
        self.installLocalMonitor = installLocalMonitor
        self.installGlobalMonitor = installGlobalMonitor
        self.removeMonitor = removeMonitor
        self.cachedBindings = StudioControlBindings.load(from: defaults)

        bindingsObserver = NotificationCenter.default.addObserver(
            forName: .studioControlBindingsDidChange,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reloadBindings()
            }
        }
    }

    deinit {
        if let bindingsObserver {
            NotificationCenter.default.removeObserver(bindingsObserver)
        }
        let local = localToken
        let global = globalToken
        localToken = nil
        globalToken = nil
        if local != nil || global != nil {
            let box = MonitorCleanupBox(local: local, global: global, remover: removeMonitor)
            if Thread.isMainThread {
                box.removeAll()
            } else {
                DispatchQueue.main.async {
                    box.removeAll()
                }
            }
        }
    }

    func reloadBindings() {
        cachedBindings = StudioControlBindings.load(from: defaults)
    }

    @discardableResult
    func start(
        globalEnabled: Bool,
        onAction: @escaping (StudioKeyAction) -> Void
    ) -> GlobalHotkeyMonitorStatus {
        stop()
        isStarted = true
        monitorGeneration &+= 1
        let expectedGeneration = monitorGeneration
        cachedBindings = StudioControlBindings.load(from: defaults)
        actionHandler = onAction

        localToken = installLocalMonitor { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated {
                self.handleLocalNSEvent(event, expectedGeneration: expectedGeneration)
            }
        }

        updateGlobalMonitor(globalEnabled: globalEnabled, expectedGeneration: expectedGeneration)
        return status
    }

    /// Re-evaluates trust and installs or removes the global monitor live.
    /// Strict no-op when no prompter session is active (`!isStarted`).
    @discardableResult
    func refresh(globalEnabled: Bool) -> GlobalHotkeyMonitorStatus {
        guard isStarted else { return status }
        updateGlobalMonitor(globalEnabled: globalEnabled, expectedGeneration: monitorGeneration)
        return status
    }

    func stop() {
        isStarted = false
        monitorGeneration &+= 1
        actionHandler = nil

        if let local = localToken {
            removeMonitor(local)
            localToken = nil
        }
        if let global = globalToken {
            removeMonitor(global)
            globalToken = nil
        }
        status = .localOnlyDisabled
    }

    /// Constructed outside `@MainActor` isolation so AppKit delivering a global
    /// event on any thread never trips Swift 6 executor checks before dispatching.
    private nonisolated static func makeGlobalEventHandler(
        monitor: StudioKeyMonitor,
        expectedGeneration: UInt64
    ) -> (NSEvent) -> Void {
        return { [weak monitor] event in
            guard let monitor else { return }
            // Extract only keyCode/modifierFlags/isARepeat synchronously (Zero-Keystroke Contract).
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isRepeat = event.isARepeat
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    monitor.handleGlobalKeyData(
                        keyCode: keyCode,
                        modifierFlags: flags,
                        isARepeat: isRepeat,
                        expectedGeneration: expectedGeneration
                    )
                }
            } else {
                Task { @MainActor [weak monitor] in
                    monitor?.handleGlobalKeyData(
                        keyCode: keyCode,
                        modifierFlags: flags,
                        isARepeat: isRepeat,
                        expectedGeneration: expectedGeneration
                    )
                }
            }
        }
    }

    private func updateGlobalMonitor(globalEnabled: Bool, expectedGeneration: UInt64) {
        guard globalEnabled else {
            if let global = globalToken {
                removeMonitor(global)
                globalToken = nil
            }
            status = .localOnlyDisabled
            return
        }

        guard isTrusted() else {
            if let global = globalToken {
                removeMonitor(global)
                globalToken = nil
            }
            status = .localOnlyNeedsAccessibility
            return
        }

        if globalToken == nil {
            let handler = Self.makeGlobalEventHandler(
                monitor: self,
                expectedGeneration: expectedGeneration
            )
            globalToken = installGlobalMonitor(handler)
        }

        status = (globalToken != nil) ? .globalActive : .localOnlyNeedsRelaunch
    }

    private func handleLocalNSEvent(_ event: NSEvent, expectedGeneration: UInt64) -> NSEvent? {
        guard isStarted, monitorGeneration == expectedGeneration else { return event }
        let keyEvent = StudioKeyEvent(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags.intersection(.deviceIndependentFlagsMask),
            isARepeat: event.isARepeat,
            isGlobal: false,
            isLocalControlFocused: isLocalControlFocused(),
            isForegroundTextInputFocused: false
        )
        guard let action = StudioKeyEventFilter.resolveAction(for: keyEvent, bindings: cachedBindings) else {
            return event
        }
        actionHandler?(action)
        return nil
    }

    private func handleGlobalKeyData(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        isARepeat: Bool,
        expectedGeneration: UInt64
    ) {
        guard isStarted, monitorGeneration == expectedGeneration else { return }
        guard !isSecureInputEnabled() else { return }

        // Pre-filter before querying Accessibility so ordinary typing in foreground
        // apps and dedicated F13–F19 foot pedals incur ZERO cross-process AX IPC.
        let precheckEvent = StudioKeyEvent(
            keyCode: keyCode,
            modifierFlags: modifierFlags,
            isARepeat: isARepeat,
            isGlobal: true,
            isLocalControlFocused: false,
            isForegroundTextInputFocused: false
        )
        guard let candidateAction = StudioKeyEventFilter.resolveAction(
            for: precheckEvent,
            bindings: cachedBindings
        ) else {
            return
        }

        if !StudioKeyEventFilter.dedicatedHardwareKeyCodes.contains(keyCode)
            && isForegroundTextInputFocused() {
            return
        }

        actionHandler?(candidateAction)
    }

    static func defaultIsLocalControlFocused() -> Bool {
        if NSApp.modalWindow != nil {
            return true
        }
        guard let keyWindow = NSApp.keyWindow else {
            return false
        }
        if keyWindow.attachedSheet != nil {
            return true
        }
        if keyWindow.firstResponder is NSText {
            return true
        }
        if !(keyWindow is PrompterPanel) {
            return true
        }
        return false
    }
}

// MARK: - macOS Pre-Roll Studio Audio Cue Player

@MainActor
final class PreRollAudioCuePlayer {
    private var beatSound: NSSound?
    private var finalBeatSound: NSSound?
    private weak var activeSound: NSSound?

    private static var isSuppressedEnvironment: Bool {
        #if BENCHMARK
        return true
        #else
        return ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #endif
    }

    func playBeat(remaining: Int) {
        guard !Self.isSuppressedEnvironment else { return }
        let sound: NSSound?
        if remaining <= 1 {
            if finalBeatSound == nil {
                let wav = PreRollAudioCueSynthesizer.makeCueWAV(
                    frequencyHz: PreRollAudioCueSynthesizer.finalBeatFrequencyHz,
                    amplitude: 0.5
                )
                finalBeatSound = NSSound(data: wav)
                finalBeatSound?.volume = 0.32
            }
            sound = finalBeatSound
        } else {
            if beatSound == nil {
                let wav = PreRollAudioCueSynthesizer.makeCueWAV(
                    frequencyHz: PreRollAudioCueSynthesizer.standardBeatFrequencyHz,
                    amplitude: 0.5
                )
                beatSound = NSSound(data: wav)
                beatSound?.volume = 0.32
            }
            sound = beatSound
        }

        activeSound?.stop()
        sound?.stop()
        sound?.currentTime = 0
        sound?.play()
        activeSound = sound
    }

    func stop() {
        activeSound?.stop()
        activeSound = nil
        beatSound?.stop()
        finalBeatSound?.stop()
    }
}
