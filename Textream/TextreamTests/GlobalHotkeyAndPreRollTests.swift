//
//  GlobalHotkeyAndPreRollTests.swift
//  TextreamTests
//
//  Unit tests for Issue #23: global macOS hotkey filtering & monitor lifecycle,
//  Accessibility/Input Monitoring TCC monitor, pre-roll countdown coordinator,
//  synthesized WAV cue generator, BrowserServer pre-roll gating, and ElapsedTimeView.
//

import AppKit
import Foundation
import os
import XCTest
@testable import Textream

@MainActor
private final class MainActorBox<Value> {
    var value: Value
    init(_ value: Value) {
        self.value = value
    }
}

@MainActor
final class GlobalHotkeyAndPreRollTests: XCTestCase {

    // MARK: - StudioKeyEventFilter

    func testFilterResolvesClickerFootPedalsAndCoreBindingsGlobally() {
        let bindings = StudioControlBindings()

        let expected: [(UInt16, NSEvent.ModifierFlags, StudioKeyAction)] = [
            (49, [], .togglePause),                      // Space
            (123, [.numericPad, .function], .rewindSentence), // Left arrow
            (121, [.function], .nextPage),               // PageDown (clicker)
            (116, [.function], .previousPage),           // PageUp (clicker)
            (46, [], .dropMarker),                       // M
            (105, [.function], .togglePause),            // F13 foot pedal
            (107, [.function], .rewindSentence),         // F14 foot pedal
            (113, [.function], .dropMarker),             // F15 foot pedal
        ]

        for (keyCode, flags, action) in expected {
            let event = StudioKeyEvent(
                keyCode: keyCode,
                modifierFlags: flags,
                isGlobal: true
            )
            XCTAssertEqual(
                StudioKeyEventFilter.resolveAction(for: event, bindings: bindings),
                action,
                "Expected keyCode \(keyCode) to resolve to \(action)"
            )
        }
    }

    func testFilterRejectsDisallowedModifiersUniformly() {
        let bindings = StudioControlBindings()
        let disallowed: [NSEvent.ModifierFlags] = [.command, .option, .control, .shift]

        for flag in disallowed {
            let globalSpace = StudioKeyEvent(keyCode: 49, modifierFlags: flag, isGlobal: true)
            let localSpace = StudioKeyEvent(keyCode: 49, modifierFlags: flag, isGlobal: false)
            let globalPedal = StudioKeyEvent(keyCode: 105, modifierFlags: [flag, .function], isGlobal: true)

            XCTAssertNil(StudioKeyEventFilter.resolveAction(for: globalSpace, bindings: bindings))
            XCTAssertNil(StudioKeyEventFilter.resolveAction(for: localSpace, bindings: bindings))
            XCTAssertNil(StudioKeyEventFilter.resolveAction(for: globalPedal, bindings: bindings))
        }
    }

    func testFilterKeepsEscapeLocalOnlyAndRespectsLocalControlFocus() {
        let bindings = StudioControlBindings()

        let globalEsc = StudioKeyEvent(keyCode: 53, modifierFlags: [], isGlobal: true)
        XCTAssertNil(StudioKeyEventFilter.resolveAction(for: globalEsc, bindings: bindings))

        let localEsc = StudioKeyEvent(keyCode: 53, modifierFlags: [], isGlobal: false, isLocalControlFocused: false)
        XCTAssertEqual(StudioKeyEventFilter.resolveAction(for: localEsc, bindings: bindings), .stop)

        let localEscInTextField = StudioKeyEvent(keyCode: 53, modifierFlags: [], isGlobal: false, isLocalControlFocused: true)
        XCTAssertNil(StudioKeyEventFilter.resolveAction(for: localEscInTextField, bindings: bindings))
    }

    func testFilterKeepsEditCurrentLineLocalOnlyAndRespectsLocalControlFocus() {
        let bindings = StudioControlBindings()

        let globalEdit = StudioKeyEvent(keyCode: 14, modifierFlags: [], isGlobal: true)
        XCTAssertNil(StudioKeyEventFilter.resolveAction(for: globalEdit, bindings: bindings))

        let localEdit = StudioKeyEvent(keyCode: 14, modifierFlags: [], isGlobal: false, isLocalControlFocused: false)
        XCTAssertEqual(StudioKeyEventFilter.resolveAction(for: localEdit, bindings: bindings), .editCurrentLine)

        let localEditInTextField = StudioKeyEvent(keyCode: 14, modifierFlags: [], isGlobal: false, isLocalControlFocused: true)
        XCTAssertNil(StudioKeyEventFilter.resolveAction(for: localEditInTextField, bindings: bindings))

        let repeatEdit = StudioKeyEvent(keyCode: 14, modifierFlags: [], isARepeat: true, isGlobal: false, isLocalControlFocused: false)
        XCTAssertNil(StudioKeyEventFilter.resolveAction(for: repeatEdit, bindings: bindings))
    }

    func testFilterSuppressesTypingKeysInForegroundTextFieldsWhileKeepingFootPedalsLive() {
        let bindings = StudioControlBindings()

        // Space, M, Left arrow, PageDown suppressed when typing in another app's text field
        for keyCode in [UInt16(49), 46, 123, 121] {
            let event = StudioKeyEvent(
                keyCode: keyCode,
                modifierFlags: [],
                isGlobal: true,
                isForegroundTextInputFocused: true
            )
            XCTAssertNil(
                StudioKeyEventFilter.resolveAction(for: event, bindings: bindings),
                "KeyCode \(keyCode) should be suppressed in foreground text input"
            )
        }

        // Dedicated F13–F15 foot pedals remain responsive even when foreground app has a text field focused
        let f13 = StudioKeyEvent(
            keyCode: 105,
            modifierFlags: [.function],
            isGlobal: true,
            isForegroundTextInputFocused: true
        )
        XCTAssertEqual(StudioKeyEventFilter.resolveAction(for: f13, bindings: bindings), .togglePause)

        let f15 = StudioKeyEvent(
            keyCode: 113,
            modifierFlags: [.function],
            isGlobal: true,
            isForegroundTextInputFocused: true
        )
        XCTAssertEqual(StudioKeyEventFilter.resolveAction(for: f15, bindings: bindings), .dropMarker)
    }

    func testFilterSuppressesKeyRepeatForDiscreteActionsOnly() {
        let bindings = StudioControlBindings()

        let repeatToggle = StudioKeyEvent(keyCode: 49, modifierFlags: [], isARepeat: true, isGlobal: true)
        XCTAssertNil(StudioKeyEventFilter.resolveAction(for: repeatToggle, bindings: bindings))

        let repeatMarker = StudioKeyEvent(keyCode: 46, modifierFlags: [], isARepeat: true, isGlobal: true)
        XCTAssertNil(StudioKeyEventFilter.resolveAction(for: repeatMarker, bindings: bindings))

        // Rewind sentence is discrete so holding F14 or Left arrow cannot accidentally jump multiple sentences
        let repeatRewind = StudioKeyEvent(keyCode: 123, modifierFlags: [.function], isARepeat: true, isGlobal: true)
        XCTAssertNil(StudioKeyEventFilter.resolveAction(for: repeatRewind, bindings: bindings))

        // Continuous speed adjustments allow key repeat
        let repeatSpeedUp = StudioKeyEvent(keyCode: 80, modifierFlags: [.function], isARepeat: true, isGlobal: true)
        XCTAssertEqual(StudioKeyEventFilter.resolveAction(for: repeatSpeedUp, bindings: bindings), .speedUp)

        let repeatSpeedDown = StudioKeyEvent(keyCode: 79, modifierFlags: [.function], isARepeat: true, isGlobal: true)
        XCTAssertEqual(StudioKeyEventFilter.resolveAction(for: repeatSpeedDown, bindings: bindings), .speedDown)
    }

    // MARK: - StudioKeyMonitor Lifecycle & Event Dispatch

    func testStudioKeyMonitorLifecycleUpgradeRelaunchAndIdleRefreshGuard() {
        let suiteName = "GlobalHotkeyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let trusted = MainActorBox(false)
        var globalInstallShouldSucceed = true
        var localInstallCount = 0
        var globalInstallCount = 0
        var removedTokens: [String] = []

        let monitor = StudioKeyMonitor(
            defaults: defaults,
            isTrusted: { trusted.value },
            isSecureInputEnabled: { false },
            isLocalControlFocused: { false },
            isForegroundTextInputFocused: { false },
            installLocalMonitor: { _ in
                localInstallCount += 1
                return "local-\(localInstallCount)"
            },
            installGlobalMonitor: { _ in
                globalInstallCount += 1
                return globalInstallShouldSucceed ? "global-\(globalInstallCount)" : nil
            },
            removeMonitor: { token in
                if let label = token as? String {
                    removedTokens.append(label)
                }
            }
        )

        // Idle refresh must NEVER install monitors outside an active session
        _ = monitor.refresh(globalEnabled: true)
        XCTAssertEqual(localInstallCount, 0)
        XCTAssertEqual(globalInstallCount, 0)

        // Untrusted start falls back gracefully to local-only
        let initialStatus = monitor.start(globalEnabled: true) { _ in }
        XCTAssertEqual(initialStatus, .localOnlyNeedsAccessibility)
        XCTAssertEqual(localInstallCount, 1)
        XCTAssertEqual(globalInstallCount, 0)

        // Trust flips while session is live -> upgrades to globalActive
        trusted.value = true
        let upgradedStatus = monitor.refresh(globalEnabled: true)
        XCTAssertEqual(upgradedStatus, .globalActive)
        XCTAssertEqual(globalInstallCount, 1)

        // Disabling global removes only global token while keeping local active
        let disabledStatus = monitor.refresh(globalEnabled: false)
        XCTAssertEqual(disabledStatus, .localOnlyDisabled)
        XCTAssertTrue(removedTokens.contains("global-1"))

        // SkyLight returning nil reports localOnlyNeedsRelaunch (never falsely globalActive)
        globalInstallShouldSucceed = false
        let relaunchStatus = monitor.refresh(globalEnabled: true)
        XCTAssertEqual(relaunchStatus, .localOnlyNeedsRelaunch)

        // Stop removes local monitor and marks idle
        monitor.stop()
        XCTAssertFalse(monitor.isStarted)
        XCTAssertTrue(removedTokens.contains("local-1"))
    }

    func testStudioKeyMonitorShortCircuitsAXQueryAndHonorsSecureInputAndLiveBindings() throws {
        let suiteName = "GlobalHotkeyDispatchTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let secureInput = MainActorBox(false)
        let foregroundTextFocused = MainActorBox(true)
        let axQueryCount = MainActorBox(0)
        var capturedGlobalHandler: ((NSEvent) -> Void)?
        var receivedActions: [StudioKeyAction] = []

        let monitor = StudioKeyMonitor(
            defaults: defaults,
            isTrusted: { true },
            isSecureInputEnabled: { secureInput.value },
            isLocalControlFocused: { false },
            isForegroundTextInputFocused: {
                axQueryCount.value += 1
                return foregroundTextFocused.value
            },
            installLocalMonitor: { _ in "local" },
            installGlobalMonitor: { handler in
                capturedGlobalHandler = handler
                return "global"
            },
            removeMonitor: { _ in }
        )
        defer { monitor.stop() }

        XCTAssertEqual(monitor.start(globalEnabled: true) { receivedActions.append($0) }, .globalActive)
        let globalHandler = try XCTUnwrap(capturedGlobalHandler)

        func makeKeyEvent(keyCode: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: flags,
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    characters: "",
                    charactersIgnoringModifiers: "",
                    isARepeat: false,
                    keyCode: keyCode
                )
            )
        }

        // Unbound key ('A', keyCode 0) must NOT trigger any AX IPC query
        globalHandler(try makeKeyEvent(keyCode: 0))
        XCTAssertEqual(axQueryCount.value, 0)
        XCTAssertTrue(receivedActions.isEmpty)

        // Dedicated F13 foot pedal (keyCode 105) must fire even with foreground text focused AND incur 0 AX queries
        globalHandler(try makeKeyEvent(keyCode: 105, flags: [.function]))
        XCTAssertEqual(axQueryCount.value, 0)
        XCTAssertEqual(receivedActions, [.togglePause])

        // Bound typing key (Space, keyCode 49) queries AX once and is suppressed when foreground text is focused
        globalHandler(try makeKeyEvent(keyCode: 49))
        XCTAssertEqual(axQueryCount.value, 1)
        XCTAssertEqual(receivedActions, [.togglePause])

        // With foreground text unfocused, Space dispatches cleanly
        foregroundTextFocused.value = false
        globalHandler(try makeKeyEvent(keyCode: 49))
        XCTAssertEqual(axQueryCount.value, 2)
        XCTAssertEqual(receivedActions, [.togglePause, .togglePause])

        // With Secure Event Input active, global events are suppressed before AX query
        secureInput.value = true
        globalHandler(try makeKeyEvent(keyCode: 105, flags: [.function]))
        XCTAssertEqual(axQueryCount.value, 2)
        XCTAssertEqual(receivedActions.count, 2)

        // Live binding reload via StudioControlBindings.save(to:) updates cached bindings
        secureInput.value = false
        var custom = StudioControlBindings()
        custom.bind(keyCode: 99, to: .dropMarker)
        custom.save(to: defaults)
        monitor.reloadBindings()
        globalHandler(try makeKeyEvent(keyCode: 99))
        XCTAssertEqual(receivedActions.last, .dropMarker)
    }

    // MARK: - AccessibilityPermissionMonitor

    func testAccessibilityPermissionMonitorPostsNotificationAndUsesSandboxAwareRequest() {
        var axTrusted = false
        var listenTrusted = false
        var didPromptAX = false
        var didRequestListen = false
        var openedURLs: [URL] = []

        let monitor = AccessibilityPermissionMonitor(
            checkAccessibility: { axTrusted },
            checkListenEvent: { listenTrusted },
            requestAccessibilityPrompt: {
                didPromptAX = true
                return false
            },
            requestListenEvent: {
                didRequestListen = true
                return false
            },
            isSandboxed: true,
            openSettingsURL: { url in
                openedURLs.append(url)
            },
            sleep: { _ in },
            installSystemObservers: false,
            maxPollTicks: 2,
            pollInterval: .milliseconds(1)
        )

        XCTAssertFalse(monitor.canMonitorGlobally)

        let notificationCount = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: .accessibilityTrustDidChange,
            object: monitor,
            queue: nil
        ) { _ in
            notificationCount.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Sandboxed requestAccess calls CGRequestListenEventAccess and opens Input Monitoring settings
        monitor.requestAccess()
        XCTAssertTrue(didRequestListen)
        XCTAssertFalse(didPromptAX)
        XCTAssertEqual(openedURLs.first, AccessibilityPermissionMonitor.inputMonitoringSettingsURL)

        // Granting Input Monitoring flips canMonitorGlobally and notifies observers
        listenTrusted = true
        XCTAssertTrue(monitor.refresh())
        XCTAssertTrue(monitor.canMonitorGlobally)
        XCTAssertEqual(notificationCount.withLock { $0 }, 1)
        monitor.stopPolling()
    }

    // MARK: - PreRollCountdownCoordinator

    func testPreRollCoordinatorOffCompletesSynchronouslyWithoutCountdown() {
        let sleepCalls = MainActorBox(0)
        let coordinator = PreRollCountdownCoordinator(sleep: { _ in sleepCalls.value += 1 })

        let states = MainActorBox<[PreRollState]>([])
        let ticks = MainActorBox<[Int]>([])
        let completedFlag = MainActorBox<Bool?>(nil)

        coordinator.start(
            duration: .off,
            onStateChange: { states.value.append($0) },
            onTick: { ticks.value.append($0) },
            onComplete: { completedFlag.value = $0 }
        )

        XCTAssertEqual(states.value, [.idle])
        XCTAssertTrue(ticks.value.isEmpty)
        XCTAssertEqual(completedFlag.value, false)
        XCTAssertEqual(sleepCalls.value, 0)
    }

    func testPreRollCoordinatorThreeSecondFullSequenceAndFinalSilenceWindow() async {
        let recordedSleeps = MainActorBox<[Duration]>([])
        let coordinator = PreRollCountdownCoordinator(sleep: { duration in
            recordedSleeps.value.append(duration)
            await Task.yield()
        })

        let states = MainActorBox<[PreRollState]>([])
        let ticks = MainActorBox<[Int]>([])
        let completionResult = MainActorBox<Bool?>(nil)
        let doneExpectation = expectation(description: "pre-roll completed")

        coordinator.start(
            duration: .threeSeconds,
            initialRevealDelay: .milliseconds(350),
            onStateChange: { states.value.append($0) },
            onTick: { ticks.value.append($0) },
            onComplete: { didCountDown in
                completionResult.value = didCountDown
                doneExpectation.fulfill()
            }
        )

        // Synchronous first frame shows 3
        XCTAssertEqual(coordinator.state, .counting(remaining: 3, total: 3))

        await fulfillment(of: [doneExpectation], timeout: 2.0)

        XCTAssertEqual(ticks.value, [3, 2, 1])
        XCTAssertEqual(states.value, [
            .counting(remaining: 3, total: 3),
            .counting(remaining: 2, total: 3),
            .counting(remaining: 1, total: 3),
            .idle
        ])
        // 350ms reveal + 1s (3->2) + 1s (2->1) + 1s (1->0 silence window)
        XCTAssertEqual(recordedSleeps.value, [.milliseconds(350), .seconds(1), .seconds(1), .seconds(1)])
        XCTAssertEqual(completionResult.value, true)
    }

    func testPreRollCoordinatorSkipAndCancelBehavior() async {
        let coordinator = PreRollCountdownCoordinator(sleep: { _ in
            try await Task.sleep(for: .seconds(60))
        })

        let skipResult = MainActorBox<Bool?>(nil)
        coordinator.start(
            duration: .fiveSeconds,
            onStateChange: { _ in },
            onTick: { _ in },
            onComplete: { skipResult.value = $0 }
        )
        XCTAssertEqual(coordinator.state, .counting(remaining: 5, total: 5))
        coordinator.skip()
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(skipResult.value, false)

        // Cancel must never invoke completion
        let cancelCompleted = MainActorBox(false)
        coordinator.start(
            duration: .threeSeconds,
            onStateChange: { _ in },
            onTick: { _ in },
            onComplete: { _ in cancelCompleted.value = true }
        )
        XCTAssertTrue(coordinator.state.isActive)
        coordinator.cancel()
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertFalse(cancelCompleted.value)
    }

    // MARK: - PreRollAudioCueSynthesizer

    func testPreRollAudioCueSynthesizerProducesValidPCM16MonoWAV() {
        let wav = PreRollAudioCueSynthesizer.makeCueWAV(
            frequencyHz: PreRollAudioCueSynthesizer.standardBeatFrequencyHz,
            durationSeconds: 0.045,
            amplitude: 0.5,
            sampleRate: 44_100
        )
        // Standard 44-byte WAV header + 1984 samples * 2 bytes
        XCTAssertGreaterThan(wav.count, 44)
        XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 12..<16), encoding: .ascii), "fmt ")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")

        // First and last sample are zero-windowed by the Hann envelope to prevent speaker clicks
        let firstSample = wav.subdata(in: 44..<46).withUnsafeBytes { $0.load(as: Int16.self) }
        let lastSample = wav.subdata(in: (wav.count - 2)..<wav.count).withUnsafeBytes { $0.load(as: Int16.self) }
        XCTAssertEqual(Int(firstSample), 0)
        XCTAssertLessThanOrEqual(abs(Int(lastSample)), 2)
    }

    // MARK: - BrowserServer Pre-Roll & Pause Gating + ElapsedTimeView

    func testBrowserServerTimerProgressionHaltsDuringPreRollAndClassicPause() {
        let duringPreRoll = BrowserServer.nextTimerWordProgress(
            current: 2.0,
            mode: .classic,
            scrollSpeed: 3.0,
            scrollDone: false,
            isPreRollActive: true,
            isClassicPaused: false,
            isListening: false,
            isSpeaking: false
        )
        XCTAssertEqual(duringPreRoll, 2.0, accuracy: 0.0001)

        let duringClassicPause = BrowserServer.nextTimerWordProgress(
            current: 2.0,
            mode: .classic,
            scrollSpeed: 3.0,
            scrollDone: false,
            isPreRollActive: false,
            isClassicPaused: true,
            isListening: false,
            isSpeaking: false
        )
        XCTAssertEqual(duringClassicPause, 2.0, accuracy: 0.0001)

        let activeClassic = BrowserServer.nextTimerWordProgress(
            current: 2.0,
            mode: .classic,
            scrollSpeed: 3.0,
            tickInterval: 0.1,
            scrollDone: false,
            isPreRollActive: false,
            isClassicPaused: false,
            isListening: false,
            isSpeaking: false
        )
        XCTAssertEqual(activeClassic, 2.3, accuracy: 0.0001)
    }

    func testBrowserStateEncodesAndDecodesOptionalPreRollFields() throws {
        let state = BrowserState(
            words: nil,
            highlightedCharCount: 0,
            totalCharCount: 40,
            audioLevels: [],
            isListening: false,
            isDone: false,
            fontColor: "#ffffff",
            cueColor: "#38bdf8",
            hasNextPage: false,
            isActive: true,
            highlightWords: true,
            lastSpokenText: "",
            preRollRemaining: 3,
            preRollTotal: 3
        )
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(BrowserState.self, from: data)
        XCTAssertEqual(decoded.preRollRemaining, 3)
        XCTAssertEqual(decoded.preRollTotal, 3)
    }

    func testElapsedTimeViewClampsNegativeDeltasAndFormatsMinutesSeconds() {
        let start = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(ElapsedTimeView.formattedElapsed(since: start, at: start.addingTimeInterval(-5)), "00:00")
        XCTAssertEqual(ElapsedTimeView.formattedElapsed(since: start, at: start), "00:00")
        XCTAssertEqual(ElapsedTimeView.formattedElapsed(since: start, at: start.addingTimeInterval(65)), "01:05")
        XCTAssertEqual(ElapsedTimeView.formattedElapsed(since: start, at: start.addingTimeInterval(600)), "10:00")
    }
}
