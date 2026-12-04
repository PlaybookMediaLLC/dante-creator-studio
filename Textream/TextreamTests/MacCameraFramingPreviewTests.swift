//
//  MacCameraFramingPreviewTests.swift
//  TextreamTests
//
//  Deterministic macOS unit and integration tests for Issue #56:
//  Inline Continuity Camera / Webcam Framing Preview.
//  Zero real AVFoundation hardware access and zero TCC prompts.
//

import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import XCTest
@testable import Textream

@MainActor
private final class MockCameraCaptureBackend: MacCameraCaptureBackend {
    struct PendingStart {
        let deviceUID: String
        let generation: UInt64
        let onStarted: @MainActor @Sendable (UInt64, MacCameraDeviceDescriptor) -> Void
        let onFailure: @MainActor @Sendable (UInt64, String) -> Void
        let onInterrupted: @MainActor @Sendable (UInt64, String) -> Void
    }

    var attachedSession: AVCaptureSession? = nil
    var attachedDevice: AVCaptureDevice? = nil

    var authStatus: CameraAuthorizationState = .authorized
    var autoCompleteAuthGrant: Bool? = true
    var devices: [MacCameraDeviceDescriptor] = []
    var systemPreferredUID: String? = nil

    var autoCompleteStart: Bool = true
    var autoCompleteStop: Bool = true

    private(set) var startCallCount: Int = 0
    private(set) var stopCallCount: Int = 0
    private(set) var stopBoundedCallCount: Int = 0
    private(set) var startObservingCallCount: Int = 0
    private(set) var lastStartedDeviceUID: String? = nil
    private(set) var isObservingEnvironment: Bool = false
    private(set) var events: [String] = []

    private var onDevicesChanged: (@MainActor @Sendable () -> Void)?
    private var onSystemSleep: (@MainActor @Sendable () -> Void)?
    private var lastActiveStart: PendingStart?
    private var pendingStarts: [PendingStart] = []
    private var pendingAuthCompletions: [@MainActor @Sendable (Bool) -> Void] = []
    private var pendingStopCompletions: [@MainActor @Sendable () -> Void] = []

    func recordEvent(_ name: String) {
        events.append(name)
    }

    func resetEvents() {
        events.removeAll()
    }

    func authorizationStatus() -> CameraAuthorizationState {
        authStatus
    }

    func requestAuthorization(completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        events.append("requestAuthorization")
        if let grant = autoCompleteAuthGrant {
            authStatus = grant ? .authorized : .denied
            completion(grant)
        } else {
            pendingAuthCompletions.append(completion)
        }
    }

    func completePendingAuth(granted: Bool) {
        authStatus = granted ? .authorized : .denied
        let pending = pendingAuthCompletions
        pendingAuthCompletions.removeAll()
        for completion in pending {
            completion(granted)
        }
    }

    func snapshotDevices() -> [MacCameraDeviceDescriptor] {
        devices
    }

    func systemPreferredCameraUID() -> String? {
        systemPreferredUID
    }

    func startSession(
        deviceUID: String,
        generation: UInt64,
        onStarted: @escaping @MainActor @Sendable (UInt64, MacCameraDeviceDescriptor) -> Void,
        onFailure: @escaping @MainActor @Sendable (UInt64, String) -> Void,
        onInterrupted: @escaping @MainActor @Sendable (UInt64, String) -> Void
    ) {
        startCallCount += 1
        lastStartedDeviceUID = deviceUID
        events.append("startSession:\(deviceUID):g\(generation)")

        let pending = PendingStart(
            deviceUID: deviceUID,
            generation: generation,
            onStarted: onStarted,
            onFailure: onFailure,
            onInterrupted: onInterrupted
        )
        lastActiveStart = pending

        if autoCompleteStart {
            if let descriptor = devices.first(where: { $0.uniqueID == deviceUID && $0.isSelectable }) {
                onStarted(generation, descriptor)
            } else {
                onFailure(generation, "Selected camera is unavailable.")
            }
        } else {
            pendingStarts.append(pending)
        }
    }

    func completePendingStart(index: Int = 0) {
        guard pendingStarts.indices.contains(index) else { return }
        let pending = pendingStarts.remove(at: index)
        if let descriptor = devices.first(where: { $0.uniqueID == pending.deviceUID && $0.isSelectable }) {
            pending.onStarted(pending.generation, descriptor)
        } else {
            pending.onFailure(pending.generation, "Selected camera is unavailable.")
        }
    }

    func stopSession(completion: (@MainActor @Sendable () -> Void)?) {
        stopCallCount += 1
        events.append("stopSession")
        if autoCompleteStop {
            completion?()
        } else if let completion {
            pendingStopCompletions.append(completion)
        }
    }

    func completeFirstPendingStop() {
        guard !pendingStopCompletions.isEmpty else { return }
        let callback = pendingStopCompletions.removeFirst()
        callback()
    }

    func completePendingStops() {
        let callbacks = pendingStopCompletions
        pendingStopCompletions.removeAll()
        for callback in callbacks {
            callback()
        }
    }

    func stopSessionBoundedForTermination(timeout: TimeInterval) {
        stopBoundedCallCount += 1
        events.append("stopSessionBounded")
    }

    func startObservingEnvironment(
        onDevicesChanged: @escaping @MainActor @Sendable () -> Void,
        onSystemSleep: @escaping @MainActor @Sendable () -> Void
    ) {
        startObservingCallCount += 1
        isObservingEnvironment = true
        self.onDevicesChanged = onDevicesChanged
        self.onSystemSleep = onSystemSleep
    }

    func stopObservingEnvironment() {
        isObservingEnvironment = false
        onDevicesChanged = nil
        onSystemSleep = nil
    }

    func triggerDevicesChanged() {
        onDevicesChanged?()
    }

    func triggerSystemSleep() {
        onSystemSleep?()
    }

    func triggerFailure(message: String) {
        guard let active = lastActiveStart else { return }
        active.onFailure(active.generation, message)
    }

    func triggerInterruption(message: String) {
        guard let active = lastActiveStart else { return }
        active.onInterrupted(active.generation, message)
    }
}

@MainActor
final class MacCameraFramingPreviewTests: XCTestCase {

    // MARK: - Real Backend Headless XCTest Guard

    func testAVFoundationBackendHeadlessGuardAvoidsHardwareAndTCCPrompts() {
        let backend = AVFoundationCameraBackend()
        XCTAssertEqual(backend.authorizationStatus(), .denied)
        XCTAssertTrue(backend.snapshotDevices().isEmpty)
        XCTAssertNil(backend.systemPreferredCameraUID())
        backend.stopSessionBoundedForTermination(timeout: 0.1)
    }

    // MARK: - Device Selection Policy (Continuity Camera, USB, Built-In, Clamshell)

    func testSelectionPolicyHonorsPinThenSystemPreferredThenPriorityFallbackAndSkipsSuspended() {
        let builtIn = MacCameraDeviceDescriptor(id: "mac-facetime", localizedName: "FaceTime HD Camera", kind: .builtIn)
        let usb = MacCameraDeviceDescriptor(id: "usb-brio", localizedName: "Logitech Brio 4K", kind: .external)
        let iphone = MacCameraDeviceDescriptor(id: "iphone-16", localizedName: "iPhone 16 Pro Camera", kind: .continuityCamera)
        let clamshellBuiltIn = MacCameraDeviceDescriptor(
            id: "mac-facetime",
            localizedName: "FaceTime HD Camera",
            kind: .builtIn,
            isSuspended: true
        )

        // 1. Explicit pin wins over systemPreferredCamera
        let pinned = CameraDeviceSelectionPolicy.resolve(
            preferredUID: usb.uniqueID,
            availableDevices: [builtIn, usb, iphone],
            systemPreferredUID: iphone.uniqueID
        )
        XCTAssertEqual(pinned.device, usb)
        XCTAssertFalse(pinned.fellBackFromPinnedUID)

        // 2. Automatic mode honors macOS systemPreferredCamera (Continuity Camera auto-promotion)
        let autoSystemPreferred = CameraDeviceSelectionPolicy.resolve(
            preferredUID: "",
            availableDevices: [builtIn, usb, iphone],
            systemPreferredUID: iphone.uniqueID
        )
        XCTAssertEqual(autoSystemPreferred.device, iphone)
        XCTAssertFalse(autoSystemPreferred.fellBackFromPinnedUID)

        // 3. Fallback priority order when systemPreferredUID is nil: Continuity > External USB > Built-In
        let fallbackContinuity = CameraDeviceSelectionPolicy.resolve(
            preferredUID: "",
            availableDevices: [builtIn, usb, iphone],
            systemPreferredUID: nil
        )
        XCTAssertEqual(fallbackContinuity.device, iphone)

        let fallbackExternal = CameraDeviceSelectionPolicy.resolve(
            preferredUID: "",
            availableDevices: [builtIn, usb],
            systemPreferredUID: nil
        )
        XCTAssertEqual(fallbackExternal.device, usb)

        // 4. Disconnected pinned camera falls back gracefully and reports `fellBackFromPinnedUID = true`
        let missingPin = CameraDeviceSelectionPolicy.resolve(
            preferredUID: "disconnected-sony-camlink",
            availableDevices: [builtIn, usb],
            systemPreferredUID: nil
        )
        XCTAssertEqual(missingPin.device, usb)
        XCTAssertTrue(missingPin.fellBackFromPinnedUID)

        // 5. Suspended clamshell built-in camera is skipped
        let clamshellOnly = CameraDeviceSelectionPolicy.resolve(
            preferredUID: "",
            availableDevices: [clamshellBuiltIn],
            systemPreferredUID: clamshellBuiltIn.uniqueID
        )
        XCTAssertNil(clamshellOnly.device)

        let clamshellWithUSB = CameraDeviceSelectionPolicy.resolve(
            preferredUID: clamshellBuiltIn.uniqueID,
            availableDevices: [clamshellBuiltIn, usb],
            systemPreferredUID: clamshellBuiltIn.uniqueID
        )
        XCTAssertEqual(clamshellWithUSB.device, usb)
        XCTAssertTrue(clamshellWithUSB.fellBackFromPinnedUID)
    }

    // MARK: - Framing Guide Geometry (16:9, 4:3, Portrait, Override, Degenerate)

    func testFramingGuideGeometryHandlesAspectRatiosOverridesAndDegenerateInputs() {
        XCTAssertTrue(MacFramingGuideGeometry.compute(in: .zero).isEmpty)
        XCTAssertTrue(MacFramingGuideGeometry.compute(in: CGSize(width: CGFloat.nan, height: 126)).isEmpty)

        // Standard 16:9 container (224x126) without override
        let landscape = MacFramingGuideGeometry.compute(in: CGSize(width: 224, height: 126))
        XCTAssertEqual(landscape.activeRect, CGRect(x: 0, y: 0, width: 224, height: 126))
        XCTAssertEqual(landscape.centerX, 112, accuracy: 0.01)
        XCTAssertEqual(landscape.centerY, 63, accuracy: 0.01)
        XCTAssertEqual(landscape.ruleOfThirdsVerticalX.count, 2)
        XCTAssertEqual(landscape.ruleOfThirdsHorizontalY.count, 2)
        XCTAssertEqual(landscape.ruleOfThirdsVerticalX[0], 224.0 / 3.0, accuracy: 0.01)
        XCTAssertEqual(landscape.ruleOfThirdsHorizontalY[0], 42.0, accuracy: 0.01)
        XCTAssertEqual(landscape.upperThirdEyeIntersections.count, 2)
        XCTAssertEqual(landscape.upperThirdEyeIntersections[0].y, 42.0, accuracy: 0.01)

        // Portrait 9:16 Continuity Camera pillarboxed inside 224x126 container via live videoRectOverride
        let pillarboxed = CGRect(x: 76.5, y: 0, width: 71, height: 126)
        let portraitGuides = MacFramingGuideGeometry.compute(
            in: CGSize(width: 224, height: 126),
            videoRectOverride: pillarboxed
        )
        XCTAssertEqual(portraitGuides.activeRect, pillarboxed)
        XCTAssertEqual(portraitGuides.centerX, 112, accuracy: 0.01)
        XCTAssertEqual(portraitGuides.ruleOfThirdsVerticalX[0], 76.5 + 71.0 / 3.0, accuracy: 0.01)

        // 4:3 webcam pillarboxed inside 304x171 expanded container
        let fourByThree = CGRect(x: 38, y: 0, width: 228, height: 171)
        let fourByThreeGuides = MacFramingGuideGeometry.compute(
            in: CGSize(width: 304, height: 171),
            videoRectOverride: fourByThree
        )
        XCTAssertEqual(fourByThreeGuides.activeRect, fourByThree)
        XCTAssertEqual(fourByThreeGuides.ruleOfThirdsHorizontalY[1], 114, accuracy: 0.01)

        // Degenerate / non-finite override falls back to container bounds
        let fallback = MacFramingGuideGeometry.compute(
            in: CGSize(width: 224, height: 126),
            videoRectOverride: CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100)
        )
        XCTAssertEqual(fallback.activeRect, CGRect(x: 0, y: 0, width: 224, height: 126))
    }

    // MARK: - Docked Panel Layout Policy (Floating, Notch, 16pt Hysteresis, Fullscreen, Follow-Cursor)

    func testPanelLayoutPolicyHandlesAllModesAndEdgeFlipHysteresis() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 863) // 37pt menu bar
        let compactSize = CameraPreviewSizePreset.compact.panelSize

        // 1. Floating centered: docks trailing 8pt beside parent, top-aligned
        let floatingParent = CGRect(x: 520, y: 400, width: 400, height: 180)
        let floatingTrailing = CameraPreviewPanelLayoutPolicy.computeLayout(
            overlayMode: .floating,
            followCursorWhenUndocked: false,
            parentFrame: floatingParent,
            stopButtonFrame: nil,
            preferredSide: .trailing,
            lastResolvedSide: nil,
            sizePreset: .compact,
            visibleFrame: visible,
            fullScreenFrame: screen
        )
        XCTAssertEqual(floatingTrailing.resolvedSide, .trailing)
        XCTAssertEqual(floatingTrailing.frame.minX, floatingParent.maxX + CameraPreviewPanelLayoutPolicy.dockGap, accuracy: 0.5)
        XCTAssertEqual(floatingTrailing.frame.maxY, floatingParent.maxY, accuracy: 0.5)

        // 2. Floating near right edge: flips to leading side
        let rightEdgeParent = CGRect(x: 1000, y: 400, width: 400, height: 180)
        let flippedLeading = CameraPreviewPanelLayoutPolicy.computeLayout(
            overlayMode: .floating,
            followCursorWhenUndocked: false,
            parentFrame: rightEdgeParent,
            stopButtonFrame: nil,
            preferredSide: .trailing,
            lastResolvedSide: .trailing,
            sizePreset: .compact,
            visibleFrame: visible,
            fullScreenFrame: screen
        )
        XCTAssertEqual(flippedLeading.resolvedSide, .leading)
        XCTAssertEqual(flippedLeading.frame.maxX, rightEdgeParent.minX - CameraPreviewPanelLayoutPolicy.dockGap, accuracy: 0.5)

        // 3. 16pt hysteresis prevents flicker when dragging slightly back from the right edge
        let bareFitParentX = visible.maxX - CameraPreviewPanelLayoutPolicy.screenMargin
            - compactSize.width - CameraPreviewPanelLayoutPolicy.dockGap - 6 - 400
        let hysteresisHeld = CameraPreviewPanelLayoutPolicy.computeLayout(
            overlayMode: .floating,
            followCursorWhenUndocked: false,
            parentFrame: CGRect(x: bareFitParentX, y: 400, width: 400, height: 180),
            stopButtonFrame: nil,
            preferredSide: .trailing,
            lastResolvedSide: .leading,
            sizePreset: .compact,
            visibleFrame: visible,
            fullScreenFrame: screen
        )
        XCTAssertEqual(hysteresisHeld.resolvedSide, .leading, "Hysteresis should keep flipped side until 16pt extra clearance")

        // 4. Snapped Notch: docks strictly below visibleFrame.maxY (never overlaps macOS menu bar)
        let notchParent = CGRect(x: 520, y: 690, width: 400, height: 210)
        let notchLayout = CameraPreviewPanelLayoutPolicy.computeLayout(
            overlayMode: .pinned,
            followCursorWhenUndocked: false,
            parentFrame: notchParent,
            stopButtonFrame: nil,
            preferredSide: .trailing,
            lastResolvedSide: nil,
            sizePreset: .compact,
            visibleFrame: visible,
            fullScreenFrame: screen
        )
        XCTAssertEqual(notchLayout.resolvedSide, .trailing)
        XCTAssertLessThanOrEqual(
            notchLayout.frame.maxY,
            visible.maxY - CameraPreviewPanelLayoutPolicy.notchTopClearance + 0.5
        )

        // 5. Fullscreen: floats in bottom-trailing corner above the bottom control bar
        let fullscreenLayout = CameraPreviewPanelLayoutPolicy.computeLayout(
            overlayMode: .fullscreen,
            followCursorWhenUndocked: false,
            parentFrame: screen,
            stopButtonFrame: nil,
            preferredSide: .trailing,
            lastResolvedSide: nil,
            sizePreset: .compact,
            visibleFrame: visible,
            fullScreenFrame: screen
        )
        XCTAssertEqual(fullscreenLayout.frame.minY, CameraPreviewPanelLayoutPolicy.fullscreenBottomInset, accuracy: 0.5)
        XCTAssertEqual(
            fullscreenLayout.frame.maxX,
            screen.maxX - CameraPreviewPanelLayoutPolicy.fullscreenHorizontalInset,
            accuracy: 0.5
        )

        // 6. Follow-Cursor: anchors centered directly beneath the 118pt StopButtonPanel
        let stopFrame = CGRect(x: 661, y: 819, width: 118, height: 36)
        let followCursorLayout = CameraPreviewPanelLayoutPolicy.computeLayout(
            overlayMode: .floating,
            followCursorWhenUndocked: true,
            parentFrame: CGRect(x: 100, y: 100, width: 340, height: 150),
            stopButtonFrame: stopFrame,
            preferredSide: .trailing,
            lastResolvedSide: nil,
            sizePreset: .compact,
            visibleFrame: visible,
            fullScreenFrame: screen
        )
        XCTAssertEqual(followCursorLayout.frame.midX, stopFrame.midX, accuracy: 0.5)
        XCTAssertEqual(
            followCursorLayout.frame.maxY,
            stopFrame.minY - CameraPreviewPanelLayoutPolicy.dockGap,
            accuracy: 0.5
        )
    }

    // MARK: - MacCameraSessionCoordinator Lifecycle, Ownership, Cancellation & Handoff

    func testCoordinatorStartsIdleEnforcesSingleOwnerAndCancelsStaleGenerations() {
        let backend = MockCameraCaptureBackend()
        let iphone = MacCameraDeviceDescriptor(id: "iphone-16", localizedName: "iPhone 16 Pro", kind: .continuityCamera)
        let builtIn = MacCameraDeviceDescriptor(id: "mac-cam", localizedName: "FaceTime HD", kind: .builtIn)
        backend.devices = [builtIn, iphone]
        backend.systemPreferredUID = iphone.uniqueID
        backend.authStatus = .notDetermined
        backend.autoCompleteAuthGrant = nil

        let coordinator = MacCameraSessionCoordinator(backend: backend)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertNil(coordinator.activeOwner)
        XCTAssertEqual(backend.startCallCount, 0)

        coordinator.registerPreviewDetachHook {
            backend.recordEvent("previewDetach")
        }

        // Request permission on Film preflight, then cancel BEFORE user responds
        coordinator.start(owner: .filmPreflight, preferredCameraUID: "")
        XCTAssertEqual(coordinator.state, .requestingPermission)
        coordinator.stop(owner: .filmPreflight, reason: .userToggledOff)
        XCTAssertEqual(coordinator.state, .idle)

        // Late permission grant from stale generation MUST NOT start capture
        backend.completePendingAuth(granted: true)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(backend.startCallCount, 0)

        // Start authorized on Film preflight -> running Continuity Camera
        coordinator.start(owner: .filmPreflight, preferredCameraUID: "")
        XCTAssertEqual(coordinator.activeOwner, .filmPreflight)
        XCTAssertEqual(coordinator.state, .running(iphone))
        XCTAssertTrue(backend.isObservingEnvironment)

        // Preemption: `.prompterOverlay` cleanly detaches preview layers BEFORE calling `stopSession`
        backend.resetEvents()
        coordinator.start(owner: .prompterOverlay, preferredCameraUID: builtIn.uniqueID)
        XCTAssertEqual(coordinator.activeOwner, .prompterOverlay)
        XCTAssertEqual(coordinator.state, .running(builtIn))

        let detachIdx = backend.events.firstIndex(of: "previewDetach")
        let stopIdx = backend.events.firstIndex(of: "stopSession")
        XCTAssertNotNil(detachIdx)
        XCTAssertNotNil(stopIdx)
        if let detachIdx, let stopIdx {
            XCTAssertLessThan(detachIdx, stopIdx, "Preemption must detach preview layer synchronously before stopSession")
        }

        // Mismatched owner stop MUST NOT tear down `.prompterOverlay`
        coordinator.stop(owner: .filmPreflight, reason: .filmStageIneligible)
        XCTAssertEqual(coordinator.activeOwner, .prompterOverlay)
        XCTAssertEqual(coordinator.state, .running(builtIn))

        // Hot-plug disconnect falls back cleanly without rebuilding environment observers for the same owner
        let observingCountBeforeSwitch = backend.startObservingCallCount
        backend.devices = [iphone]
        backend.triggerDevicesChanged()
        XCTAssertEqual(coordinator.state, .running(iphone))
        XCTAssertEqual(backend.startObservingCallCount, observingCountBeforeSwitch, "Same-owner switch should keep environment observers stable")

        // All cameras disconnected transitions cleanly to `.noCameraAvailable`, and reconnect recovers automatically
        backend.devices = []
        backend.triggerDevicesChanged()
        XCTAssertEqual(coordinator.state, .noCameraAvailable)

        backend.devices = [builtIn]
        backend.triggerDevicesChanged()
        XCTAssertEqual(coordinator.state, .running(builtIn))

        // System sleep tears down immediately
        backend.triggerSystemSleep()
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertNil(coordinator.activeOwner)
        XCTAssertFalse(backend.isObservingEnvironment)
    }

    func testCoordinatorIgnoresStaleAsyncStartCompletionsDuringRapidCameraSwitches() {
        let backend = MockCameraCaptureBackend()
        let camA = MacCameraDeviceDescriptor(id: "cam-a", localizedName: "FaceTime HD", kind: .builtIn)
        let camB = MacCameraDeviceDescriptor(id: "cam-b", localizedName: "iPhone 16 Pro", kind: .continuityCamera)
        backend.devices = [camA, camB]
        backend.autoCompleteStart = false

        let coordinator = MacCameraSessionCoordinator(backend: backend)
        coordinator.start(owner: .prompterOverlay, preferredCameraUID: camA.uniqueID)
        XCTAssertEqual(coordinator.state, .starting)

        // Rapidly switch to camB BEFORE camA finishes starting
        coordinator.switchCamera(to: camB.uniqueID)
        XCTAssertEqual(coordinator.state, .starting)

        // Stale camA completion arrives first — MUST be ignored without poisoning camB
        backend.completePendingStart(index: 0)
        XCTAssertEqual(coordinator.state, .starting, "Stale gen 1 completion must not enter running(camA)")

        // Active camB completion arrives next — transitions cleanly to running(camB)
        backend.completePendingStart(index: 0)
        XCTAssertEqual(coordinator.state, .running(camB))
    }

    func testCoordinatorResignActiveStopsFilmPreflightOnlyAndPreservesPrompterOverlay() async {
        let backend = MockCameraCaptureBackend()
        let cam = MacCameraDeviceDescriptor(id: "mac-cam", localizedName: "FaceTime HD", kind: .builtIn)
        backend.devices = [cam]

        let coordinator = MacCameraSessionCoordinator(backend: backend)
        coordinator.start(owner: .filmPreflight, preferredCameraUID: "")
        XCTAssertEqual(coordinator.state, .running(cam))

        // App resigning active (e.g. switching to OBS/Zoom) stops Film stage preflight
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertNil(coordinator.activeOwner)

        // Prompter overlay MUST remain active when creator clicks OBS/Zoom/Keynote
        coordinator.start(owner: .prompterOverlay, preferredCameraUID: "")
        XCTAssertEqual(coordinator.state, .running(cam))
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(coordinator.activeOwner, .prompterOverlay)
        XCTAssertEqual(coordinator.state, .running(cam))
    }

    func testCoordinatorHandoffReentrancyTimeoutAndStaleStopIsolation() async {
        let backend = MockCameraCaptureBackend()
        let cam = MacCameraDeviceDescriptor(id: "usb-cam", localizedName: "Elgato Facecam", kind: .external)
        backend.devices = [cam]
        backend.autoCompleteStop = false

        let coordinator = MacCameraSessionCoordinator(backend: backend)
        coordinator.start(owner: .filmPreflight, preferredCameraUID: "")
        XCTAssertEqual(coordinator.state, .running(cam))

        var firstCompleted = false
        var secondCompleted = false
        coordinator.handoffToPrompter(timeout: .seconds(2)) {
            firstCompleted = true
        }
        // Concurrent second handoff call while first drain is still pending MUST wait for drain
        coordinator.handoffToPrompter(timeout: .seconds(2)) {
            secondCompleted = true
        }
        XCTAssertTrue(coordinator.isHandoffPending)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertFalse(firstCompleted)
        XCTAssertFalse(secondCompleted, "Re-entrant handoff must wait until stopSession completes")

        backend.completePendingStops()
        XCTAssertTrue(firstCompleted)
        XCTAssertTrue(secondCompleted)
        XCTAssertFalse(coordinator.isHandoffPending)

        // Timeout + stale post-timeout stop callback MUST NOT prematurely complete a second handoff
        coordinator.start(owner: .filmPreflight, preferredCameraUID: "")
        var timedOutCompleted = false
        coordinator.handoffToPrompter(timeout: .milliseconds(50)) {
            timedOutCompleted = true
        }
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(timedOutCompleted)
        XCTAssertFalse(coordinator.isHandoffPending)

        // Start a second Film preflight + handoff #2 while handoff #1's stop callback is still queued
        coordinator.start(owner: .filmPreflight, preferredCameraUID: "")
        var handoff2Completed = false
        coordinator.handoffToPrompter(timeout: .seconds(2)) {
            handoff2Completed = true
        }
        // Fire stale handoff #1 stop callback — MUST NOT complete handoff #2
        backend.completeFirstPendingStop()
        XCTAssertFalse(handoff2Completed, "Stale stop completion from handoff #1 must not prematurely complete handoff #2")
        XCTAssertTrue(coordinator.isHandoffPending)

        // Fire handoff #2 stop callback — completes handoff #2 cleanly
        backend.completeFirstPendingStop()
        XCTAssertTrue(handoff2Completed)
        XCTAssertFalse(coordinator.isHandoffPending)

        // Termination drain uses bounded stop path
        coordinator.start(owner: .prompterOverlay, preferredCameraUID: "")
        coordinator.stopAll(reason: .appTerminating, waitForTerminationDrain: true)
        XCTAssertEqual(backend.stopBoundedCallCount, 1)
        XCTAssertEqual(coordinator.state, .idle)
    }

    func testCoordinatorHandlesDeniedPermissionNoCameraAndDoesNotFightOBSOnInterruptedDeviceEvents() {
        let backend = MockCameraCaptureBackend()
        backend.authStatus = .denied
        let coordinator = MacCameraSessionCoordinator(backend: backend)

        coordinator.start(owner: .prompterOverlay, preferredCameraUID: "")
        XCTAssertEqual(coordinator.state, .permissionDenied)

        backend.authStatus = .authorized
        backend.devices = []
        coordinator.retry()
        XCTAssertEqual(coordinator.state, .noCameraAvailable)

        let cam = MacCameraDeviceDescriptor(id: "mac-cam", localizedName: "FaceTime HD", kind: .builtIn)
        backend.devices = [cam]
        coordinator.retry()
        XCTAssertEqual(coordinator.state, .running(cam))

        backend.triggerInterruption(message: "In use by OBS")
        XCTAssertEqual(coordinator.state, .interrupted("In use by OBS"))

        // Unrelated device notifications while `.interrupted` MUST NOT auto-restart and fight OBS/Zoom
        let startsBeforeEvent = backend.startCallCount
        backend.triggerDevicesChanged()
        XCTAssertEqual(backend.startCallCount, startsBeforeEvent)
        XCTAssertEqual(coordinator.state, .interrupted("In use by OBS"))

        coordinator.retry()
        XCTAssertEqual(coordinator.state, .running(cam))

        backend.triggerFailure(message: "Hardware disconnected")
        XCTAssertEqual(coordinator.state, .failed("Hardware disconnected"))
        let startsAfterFailure = backend.startCallCount
        backend.triggerDevicesChanged()
        XCTAssertEqual(backend.startCallCount, startsAfterFailure)
    }

    // MARK: - NotchOverlayController Integration (AC-2 Unconditional SharingType, AC-3 Immediate Release & Sleep)

    func testOverlayCameraPreviewSharingTypeSleepTeardownGuardsAndImmediateDismissRelease() {
        let settings = NotchSettings.shared
        let savedOverlayMode = settings.overlayMode
        let savedFollowCursor = settings.followCursorWhenUndocked
        let savedHide = settings.hideFromScreenShare
        let savedListening = settings.listeningMode
        let savedPreRoll = settings.preRollCountdown
        let savedAutoPreRoll = settings.framingPreviewAutoCheckOnPreRoll
        let savedAutoHide = settings.framingPreviewAutoHideAfterPreRoll
        defer {
            settings.overlayMode = savedOverlayMode
            settings.followCursorWhenUndocked = savedFollowCursor
            settings.hideFromScreenShare = savedHide
            settings.listeningMode = savedListening
            settings.preRollCountdown = savedPreRoll
            settings.framingPreviewAutoCheckOnPreRoll = savedAutoPreRoll
            settings.framingPreviewAutoHideAfterPreRoll = savedAutoHide
        }

        settings.overlayMode = .floating
        settings.followCursorWhenUndocked = false
        settings.hideFromScreenShare = true
        settings.listeningMode = .classic
        settings.preRollCountdown = .off
        settings.framingPreviewAutoCheckOnPreRoll = false

        let backend = MockCameraCaptureBackend()
        backend.devices = [
            MacCameraDeviceDescriptor(id: "iphone-cam", localizedName: "iPhone Continuity", kind: .continuityCamera)
        ]
        let coordinator = MacCameraSessionCoordinator(backend: backend)
        let controller = NotchOverlayController(cameraCoordinator: coordinator)
        defer {
            controller.teardownMonitorsForTermination()
            controller.panel?.orderOut(nil)
            controller.panel = nil
        }

        let hostPanel = PrompterPanel(
            contentRect: NSRect(x: 300, y: 300, width: 400, height: 160),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        controller.activeSessionOverlayMode = .floating
        controller.activeSessionFollowCursor = false
        controller.panel = hostPanel
        controller.overlayContent.allowScreenShareForThisTake = true

        // Guard checks: inline editing blocks toggle
        controller.overlayContent.isInlineEditing = true
        controller.toggleCameraPreview()
        XCTAssertFalse(controller.isCameraPreviewPanelVisible)
        controller.overlayContent.isInlineEditing = false

        // Toggle camera preview ON: must have sharingType == .none unconditionally (AC-2 / D1)
        controller.toggleCameraPreview()
        XCTAssertTrue(controller.isCameraPreviewPanelVisible)
        XCTAssertTrue(controller.overlayContent.isCameraPreviewVisible)
        XCTAssertEqual(controller.currentCameraPreviewPanelSharingType, NSWindow.SharingType.none)
        XCTAssertEqual(coordinator.activeOwner, .prompterOverlay)
        XCTAssertEqual(backend.startCallCount, 1)

        // System/display sleep MUST close cameraPreviewPanel instead of leaving a black zombie window
        backend.triggerSystemSleep()
        XCTAssertFalse(controller.isCameraPreviewPanelVisible)
        XCTAssertFalse(controller.overlayContent.isCameraPreviewVisible)
        XCTAssertEqual(coordinator.state, .idle)

        // Reopen with hideFromScreenShare == false to verify initial `.readOnly` creation,
        // then verify live `.readOnly -> .none` lockdown via `syncActivePanelSharingType()`.
        // (Note: on macOS 14+, AppKit's `NSWindow.sharingType` getter on borderless nonactivating
        // panels continues returning `.none` after a `.none -> .readOnly` mutation even though
        // `setSharingType:` updates WindowServer live, so we verify initial `.readOnly`,
        // live `.readOnly -> .none`, and `effectiveCameraPreviewSharingType` directly.)
        settings.hideFromScreenShare = false
        XCTAssertEqual(controller.effectiveCameraPreviewSharingType, .readOnly)
        controller.toggleCameraPreview()
        XCTAssertTrue(controller.isCameraPreviewPanelVisible)
        XCTAssertEqual(controller.currentCameraPreviewPanelSharingType, .readOnly)

        settings.hideFromScreenShare = true
        XCTAssertEqual(controller.effectiveCameraPreviewSharingType, NSWindow.SharingType.none)
        controller.syncActivePanelSharingType()
        XCTAssertEqual(controller.currentCameraPreviewPanelSharingType, NSWindow.SharingType.none)

        // AC-3: dismiss() MUST release the camera session SYNCHRONOUSLY before the 0.4s delayed teardown timer
        let stopsBeforeDismiss = backend.stopCallCount
        controller.dismiss()
        XCTAssertFalse(controller.isCameraPreviewPanelVisible)
        XCTAssertFalse(controller.overlayContent.isCameraPreviewVisible)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertNil(coordinator.activeOwner)
        XCTAssertEqual(backend.stopCallCount, stopsBeforeDismiss + 1)
    }

    func testOverlayPreRollAutoFramingOpensWithSharingContrastAndAutoReleasesOnSkipRestartAndUpdate() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "Requires at least one NSScreen for full show() lifecycle")

        let settings = NotchSettings.shared
        let savedOverlayMode = settings.overlayMode
        let savedFollowCursor = settings.followCursorWhenUndocked
        let savedHide = settings.hideFromScreenShare
        let savedListening = settings.listeningMode
        let savedPreRoll = settings.preRollCountdown
        let savedPreRollCue = settings.preRollAudioCueEnabled
        let savedAutoPreRoll = settings.framingPreviewAutoCheckOnPreRoll
        let savedAutoHide = settings.framingPreviewAutoHideAfterPreRoll
        defer {
            settings.overlayMode = savedOverlayMode
            settings.followCursorWhenUndocked = savedFollowCursor
            settings.hideFromScreenShare = savedHide
            settings.listeningMode = savedListening
            settings.preRollCountdown = savedPreRoll
            settings.preRollAudioCueEnabled = savedPreRollCue
            settings.framingPreviewAutoCheckOnPreRoll = savedAutoPreRoll
            settings.framingPreviewAutoHideAfterPreRoll = savedAutoHide
        }

        settings.overlayMode = .fullscreen // revealDelay == .zero for deterministic synchronous pre-roll test
        settings.followCursorWhenUndocked = false
        settings.hideFromScreenShare = true
        settings.listeningMode = .classic
        settings.preRollCountdown = .threeSeconds
        settings.preRollAudioCueEnabled = false
        settings.framingPreviewAutoCheckOnPreRoll = true
        settings.framingPreviewAutoHideAfterPreRoll = true

        let backend = MockCameraCaptureBackend()
        let cam = MacCameraDeviceDescriptor(id: "iphone-16", localizedName: "iPhone 16 Pro", kind: .continuityCamera)
        backend.devices = [cam]
        let coordinator = MacCameraSessionCoordinator(backend: backend)
        let controller = NotchOverlayController(cameraCoordinator: coordinator)
        defer {
            controller.dismiss()
            controller.teardownMonitorsForTermination()
            controller.panel?.orderOut(nil)
            controller.panel = nil
        }

        // 1. Pre-roll auto-opens framing preview with sharingType == .none EVEN WHILE main panel has `.readOnly` override (D1 / AC-2)
        controller.show(
            text: "Hello creators, welcome back to the studio.",
            allowScreenShareOverride: true
        )
        XCTAssertTrue(controller.overlayContent.isPreRollActive)
        XCTAssertEqual(controller.panel?.sharingType, .readOnly, "Per-take screen-share override applies to main prompter panel")
        XCTAssertTrue(controller.isCameraPreviewPanelVisible)
        XCTAssertEqual(controller.currentCameraPreviewPanelSharingType, NSWindow.SharingType.none, "Camera preview stays unconditionally .none when hideFromScreenShare is true")
        XCTAssertEqual(coordinator.state, .running(cam))

        // 2. Skipping pre-roll starts the active take and immediately auto-releases the camera
        controller.skipPreRoll()
        XCTAssertFalse(controller.isCameraPreviewPanelVisible)
        XCTAssertEqual(coordinator.state, .idle)

        // 3. Re-show with pre-roll and verify `restartCurrentPage(...)` immediately auto-releases pre-roll camera
        controller.show(text: "Second take pre-roll test.")
        XCTAssertTrue(controller.isCameraPreviewPanelVisible)
        controller.restartCurrentPage(text: "Second take restarted.", hasNextPage: false)
        XCTAssertFalse(controller.isCameraPreviewPanelVisible)
        XCTAssertEqual(coordinator.state, .idle)

        // 4. Re-show with pre-roll and verify `updateContent(...)` mid-pre-roll auto-releases pre-roll camera
        controller.show(text: "Third take pre-roll test.")
        XCTAssertTrue(controller.isCameraPreviewPanelVisible)
        controller.updateContent(text: "Page two.", pageIndex: 1, hasNextPage: false)
        XCTAssertFalse(controller.isCameraPreviewPanelVisible)
        XCTAssertEqual(coordinator.state, .idle)

        // 5. Manually opening camera preview during active reading stays open across inter-hook reset cues
        controller.toggleCameraPreview()
        XCTAssertTrue(controller.isCameraPreviewPanelVisible)
        controller.updateContent(
            text: "Hook variant B opening line.",
            pageIndex: 0,
            hasNextPage: false,
            hookResetCueSeconds: 2,
            hookResetCueNextLabel: "HOOK B"
        )
        XCTAssertTrue(controller.isCameraPreviewPanelVisible, "Inter-hook reset cue must not close manually toggled preview")

        // 6. Dismiss synchronously tears down the manually toggled camera preview
        controller.dismiss()
        XCTAssertFalse(controller.isCameraPreviewPanelVisible)
        XCTAssertEqual(coordinator.state, .idle)
    }
}
