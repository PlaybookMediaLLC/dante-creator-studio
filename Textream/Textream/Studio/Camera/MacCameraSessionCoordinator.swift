//
//  MacCameraSessionCoordinator.swift
//  Dante for Creators
//
//  Single-owner, contention-free macOS camera framing preview coordinator (`#56`).
//  Enforces exclusive ownership between Film Stage preflight (`.filmPreflight`)
//  and live Prompter overlay (`.prompterOverlay`), monotonic generation-token
//  cancellation, and ordered async handoff before OBS/Prompter launch.
//

import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Observation

// MARK: - Backend Abstraction (Deterministic Testing)

@MainActor
protocol MacCameraCaptureBackend: AnyObject {
    var attachedSession: AVCaptureSession? { get }
    var attachedDevice: AVCaptureDevice? { get }

    func authorizationStatus() -> CameraAuthorizationState
    func requestAuthorization(completion: @escaping @MainActor @Sendable (Bool) -> Void)
    func snapshotDevices() -> [MacCameraDeviceDescriptor]
    func systemPreferredCameraUID() -> String?

    func startSession(
        deviceUID: String,
        generation: UInt64,
        onStarted: @escaping @MainActor @Sendable (UInt64, MacCameraDeviceDescriptor) -> Void,
        onFailure: @escaping @MainActor @Sendable (UInt64, String) -> Void,
        onInterrupted: @escaping @MainActor @Sendable (UInt64, String) -> Void
    )

    func stopSession(completion: (@MainActor @Sendable () -> Void)?)
    func stopSessionBoundedForTermination(timeout: TimeInterval)

    nonisolated func attachVideoDataOutput(_ output: AVCaptureVideoDataOutput) -> Bool
    nonisolated func detachVideoDataOutput(_ output: AVCaptureVideoDataOutput)

    func startObservingEnvironment(
        onDevicesChanged: @escaping @MainActor @Sendable () -> Void,
        onSystemSleep: @escaping @MainActor @Sendable () -> Void
    )
    func stopObservingEnvironment()
}

extension MacCameraCaptureBackend {
    nonisolated func attachVideoDataOutput(_ output: AVCaptureVideoDataOutput) -> Bool {
        false
    }

    nonisolated func detachVideoDataOutput(_ output: AVCaptureVideoDataOutput) {}
}

// MARK: - Single-Owner Session Coordinator

@Observable
@MainActor
final class MacCameraSessionCoordinator {
    static let shared = MacCameraSessionCoordinator()

    private(set) var state: MacCameraPreviewState = .idle
    private(set) var activeOwner: CameraPreviewOwner? = nil
    private(set) var availableDevices: [MacCameraDeviceDescriptor] = []
    private(set) var statusBannerMessage: String? = nil
    private(set) var isHandoffPending: Bool = false
    private(set) var isCleanFeedRecording: Bool = false
    private(set) var lastCleanFeedRecording: MacCleanFeedRecordingResult? = nil

    @ObservationIgnored private let cleanFeedRecorder = MacCleanFeedRecorder()

    /// Incremented whenever the attached `AVCaptureSession` or `AVCaptureDevice` changes so
    /// `MacCameraPreviewSurfaceView` rebinds immediately without observing non-Equatable AV types.
    private(set) var attachmentRevision: Int = 0

    @ObservationIgnored private let backend: any MacCameraCaptureBackend
    @ObservationIgnored private var sessionGeneration: UInt64 = 0
    @ObservationIgnored private var handoffGeneration: UInt64 = 0
    @ObservationIgnored private var currentPreferredUID: String = ""
    @ObservationIgnored private var activeDeviceUID: String? = nil
    @ObservationIgnored private var observingOwner: CameraPreviewOwner? = nil
    @ObservationIgnored nonisolated(unsafe) private var resignActiveObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var handoffTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var pendingHandoffCompletions: [@MainActor () -> Void] = []
    @ObservationIgnored private var previewDetachHooks: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored private var ownerStoppedHooks: [UUID: @MainActor (CameraPreviewOwner, CameraPreviewTeardownReason) -> Void] = [:]

    var attachedSession: AVCaptureSession? { backend.attachedSession }
    var attachedDevice: AVCaptureDevice? { backend.attachedDevice }

    var isRunningForPrompter: Bool {
        activeOwner == .prompterOverlay && state.isActiveOrStarting
    }

    var isRunningForFilmPreflight: Bool {
        activeOwner == .filmPreflight && state.isActiveOrStarting
    }

    init(backend: (any MacCameraCaptureBackend)? = nil) {
        self.backend = backend ?? AVFoundationCameraBackend()
    }

    deinit {
        handoffTimeoutTask?.cancel()
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
        }
    }

    /// Registers a live `MacCameraPreviewNSView` detach closure so `previewLayer.session = nil`
    /// runs synchronously on `@MainActor` before `captureQueue` begins `stopRunning()`.
    @discardableResult
    func registerPreviewDetachHook(_ hook: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        previewDetachHooks[token] = hook
        return token
    }

    func unregisterPreviewDetachHook(_ token: UUID) {
        previewDetachHooks.removeValue(forKey: token)
    }

    /// Registers a lifecycle hook invoked when an active owner is stopped (for example on
    /// system/display sleep or preemption) so sibling UI panels dismiss cleanly instead of
    /// lingering as empty black windows.
    @discardableResult
    func registerOwnerStoppedHook(
        _ hook: @escaping @MainActor (CameraPreviewOwner, CameraPreviewTeardownReason) -> Void
    ) -> UUID {
        let token = UUID()
        ownerStoppedHooks[token] = hook
        return token
    }

    func unregisterOwnerStoppedHook(_ token: UUID) {
        ownerStoppedHooks.removeValue(forKey: token)
    }

    /// Snapshots connected cameras lazily (for Settings → Prompter → Overlay) without starting capture.
    func refreshAvailableDevicesSnapshot() -> [MacCameraDeviceDescriptor] {
        let devices = backend.snapshotDevices()
        availableDevices = devices
        return devices
    }

    func start(
        owner: CameraPreviewOwner,
        preferredCameraUID: String? = nil
    ) {
        let resolvedPreferredUID = preferredCameraUID ?? NotchSettings.shared.selectedCameraUID

        // Preempt any different owner cleanly through the single serial captureQueue.
        var preemptedOwner: CameraPreviewOwner? = nil
        if let existingOwner = activeOwner, existingOwner != owner {
            preemptedOwner = existingOwner
            detachAllPreviewLayers()
            backend.stopSession(completion: nil)
            backend.stopObservingEnvironment()
            observingOwner = nil
            removeResignObserver()
        }

        sessionGeneration &+= 1
        let expectedGeneration = sessionGeneration
        activeOwner = owner
        currentPreferredUID = resolvedPreferredUID
        statusBannerMessage = nil

        if let preemptedOwner {
            notifyOwnerStopped(preemptedOwner, reason: .preemptedByNewOwner)
        }

        let authStatus = backend.authorizationStatus()
        switch authStatus {
        case .denied, .restricted:
            detachAllPreviewLayers()
            backend.stopSession(completion: nil)
            backend.stopObservingEnvironment()
            observingOwner = nil
            removeResignObserver()
            state = .permissionDenied
            activeDeviceUID = nil
            attachmentRevision &+= 1
            return

        case .notDetermined:
            detachAllPreviewLayers()
            backend.stopSession(completion: nil)
            backend.stopObservingEnvironment()
            observingOwner = nil
            removeResignObserver()
            state = .requestingPermission
            activeDeviceUID = nil
            attachmentRevision &+= 1
            backend.requestAuthorization { [weak self] granted in
                guard let self,
                      self.sessionGeneration == expectedGeneration,
                      self.activeOwner == owner else { return }
                if granted {
                    self.beginAuthorizedCapture(
                        owner: owner,
                        preferredCameraUID: resolvedPreferredUID,
                        generation: expectedGeneration
                    )
                } else {
                    self.state = .permissionDenied
                    self.attachmentRevision &+= 1
                }
            }
            return

        case .authorized:
            beginAuthorizedCapture(
                owner: owner,
                preferredCameraUID: resolvedPreferredUID,
                generation: expectedGeneration
            )
        }
    }

    func switchCamera(to preferredUID: String) {
        guard let owner = activeOwner else { return }
        if currentPreferredUID == preferredUID && state.isActiveOrStarting {
            return
        }
        currentPreferredUID = preferredUID
        start(owner: owner, preferredCameraUID: preferredUID)
    }

    func retry() {
        guard let owner = activeOwner else { return }
        start(owner: owner, preferredCameraUID: currentPreferredUID)
    }

    func stop(
        owner: CameraPreviewOwner,
        reason: CameraPreviewTeardownReason,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard activeOwner == owner else {
            completion?()
            return
        }
        stopAll(reason: reason, completion: completion)
    }

    func stopAll(
        reason: CameraPreviewTeardownReason,
        waitForTerminationDrain: Bool = false,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        let previousOwner = activeOwner
        let needsCleanFeedDrain = isCleanFeedRecording || cleanFeedRecorder.isActiveOrStopping
        isCleanFeedRecording = false
        sessionGeneration &+= 1
        let stopGeneration = sessionGeneration
        activeOwner = nil
        activeDeviceUID = nil
        statusBannerMessage = nil
        state = .idle
        observingOwner = nil
        removeResignObserver()
        backend.stopObservingEnvironment()
        detachAllPreviewLayers(stopCleanFeed: false)
        attachmentRevision &+= 1

        if waitForTerminationDrain {
            if needsCleanFeedDrain {
                cleanFeedRecorder.stopRecordingBoundedForTermination(timeout: 1.5)
            }
            backend.stopSessionBoundedForTermination(timeout: 0.4)
            if let previousOwner {
                notifyOwnerStopped(previousOwner, reason: reason)
            }
            completion?()
        } else if needsCleanFeedDrain {
            // Drain clean-feed `AVAssetWriter` (writing QuickTime `moov` atom + detaching video
            // output on `captureQueue`) BEFORE tearing down `AVCaptureSession`.
            let recorder = cleanFeedRecorder
            Task { @MainActor [weak self] in
                let result = await recorder.stopRecording()
                guard let self else {
                    completion?()
                    return
                }
                if let result {
                    self.lastCleanFeedRecording = result
                }
                if self.sessionGeneration == stopGeneration {
                    self.backend.stopSession(completion: completion)
                } else {
                    completion?()
                }
            }
            if let previousOwner {
                notifyOwnerStopped(previousOwner, reason: reason)
            }
        } else {
            backend.stopSession(completion: completion)
            if let previousOwner {
                notifyOwnerStopped(previousOwner, reason: reason)
            }
        }
    }

    /// Mirrors `TableReadController.handoffToTeleprompter`: stops `.filmPreflight` and waits
    /// asynchronously (bounded by `timeout`) for `captureQueue` to finish `stopRunning()` +
    /// input removal before invoking `completion` (e.g. launching OBS `StartRecord` or overlay).
    func handoffToPrompter(
        timeout: Duration = .milliseconds(800),
        completion: @escaping @MainActor () -> Void
    ) {
        if isHandoffPending {
            pendingHandoffCompletions.append(completion)
            return
        }
        guard activeOwner == .filmPreflight else {
            completion()
            return
        }

        handoffGeneration &+= 1
        let expectedHandoffGen = handoffGeneration
        pendingHandoffCompletions.append(completion)
        isHandoffPending = true

        handoffTimeoutTask?.cancel()
        handoffTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.finishPendingHandoffs(expectedGeneration: expectedHandoffGen)
        }

        stopAll(reason: .prompterStarting) { [weak self] in
            self?.finishPendingHandoffs(expectedGeneration: expectedHandoffGen)
        }
    }

    func openCameraPrivacySettings() {
        guard let url = CameraAuthorizationState.cameraPrivacySettingsURL else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Private Lifecycle Helpers

    private func beginAuthorizedCapture(
        owner: CameraPreviewOwner,
        preferredCameraUID: String,
        generation: UInt64
    ) {
        installEnvironmentObserversIfNeeded(for: owner)

        let devices = backend.snapshotDevices()
        availableDevices = devices
        let resolution = CameraDeviceSelectionPolicy.resolve(
            preferredUID: preferredCameraUID,
            availableDevices: devices,
            systemPreferredUID: backend.systemPreferredCameraUID()
        )

        guard let target = resolution.device else {
            state = .noCameraAvailable
            activeDeviceUID = nil
            detachAllPreviewLayers()
            backend.stopSession(completion: nil)
            attachmentRevision &+= 1
            return
        }

        if resolution.fellBackFromPinnedUID {
            statusBannerMessage = "Saved camera unavailable — showing \(target.localizedName)."
        } else {
            statusBannerMessage = nil
        }

        state = .starting
        activeDeviceUID = target.uniqueID
        detachAllPreviewLayers()
        attachmentRevision &+= 1

        backend.startSession(
            deviceUID: target.uniqueID,
            generation: generation,
            onStarted: { [weak self] cbGen, startedDevice in
                guard let self,
                      self.sessionGeneration == cbGen,
                      self.activeOwner == owner else { return }
                self.activeDeviceUID = startedDevice.uniqueID
                self.state = .running(startedDevice)
                self.attachmentRevision &+= 1
            },
            onFailure: { [weak self] cbGen, message in
                guard let self,
                      self.sessionGeneration == cbGen,
                      self.activeOwner == owner else { return }
                self.activeDeviceUID = nil
                self.detachAllPreviewLayers()
                self.backend.stopSession(completion: nil)
                self.state = .failed(message)
                self.attachmentRevision &+= 1
            },
            onInterrupted: { [weak self] cbGen, message in
                guard let self,
                      self.sessionGeneration == cbGen,
                      self.activeOwner == owner else { return }
                self.activeDeviceUID = nil
                self.detachAllPreviewLayers()
                self.backend.stopSession(completion: nil)
                self.state = .interrupted(message)
                self.attachmentRevision &+= 1
            }
        )
    }

    private func installEnvironmentObserversIfNeeded(for owner: CameraPreviewOwner) {
        guard observingOwner != owner else { return }
        observingOwner = owner

        backend.startObservingEnvironment(
            onDevicesChanged: { [weak self] in
                self?.handleDevicesChanged()
            },
            onSystemSleep: { [weak self] in
                self?.stopAll(reason: .systemSleep)
            }
        )

        removeResignObserver()
        if owner == .filmPreflight {
            // Stop Film Stage preflight if the user switches to OBS/Zoom/Finder, while NEVER
            // stopping `.prompterOverlay` when the creator focuses another app during filming.
            resignActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.stop(owner: .filmPreflight, reason: .appResignedActive)
                }
            }
        }
    }

    private func handleDevicesChanged() {
        guard let owner = activeOwner else { return }
        let devices = backend.snapshotDevices()
        availableDevices = devices

        // Never auto-fight OBS/Zoom by restarting from `.interrupted` or `.failed` on unrelated
        // device notifications; the creator can click Retry explicitly or plug in a fresh camera
        // from `.noCameraAvailable`.
        switch state {
        case .interrupted, .failed, .permissionDenied, .requestingPermission, .idle:
            return
        case .starting, .running, .noCameraAvailable:
            break
        }

        let resolution = CameraDeviceSelectionPolicy.resolve(
            preferredUID: currentPreferredUID,
            availableDevices: devices,
            systemPreferredUID: backend.systemPreferredCameraUID()
        )

        guard let nextDevice = resolution.device else {
            activeDeviceUID = nil
            detachAllPreviewLayers()
            backend.stopSession(completion: nil)
            state = .noCameraAvailable
            statusBannerMessage = "Camera disconnected."
            attachmentRevision &+= 1
            return
        }

        let currentStillValid = activeDeviceUID.flatMap { uid in
            devices.first(where: { $0.uniqueID == uid && $0.isSelectable })
        } != nil

        let shouldSwitch: Bool = {
            if !currentStillValid { return true }
            if currentPreferredUID.isEmpty && nextDevice.uniqueID != activeDeviceUID {
                // Automatic mode tracks systemPreferredCamera (e.g. iPhone mounted on Continuity mount).
                return true
            }
            if !currentPreferredUID.isEmpty
                && nextDevice.uniqueID == currentPreferredUID
                && nextDevice.uniqueID != activeDeviceUID {
                // Previously pinned camera reconnected.
                return true
            }
            return false
        }()

        if shouldSwitch {
            sessionGeneration &+= 1
            let nextGen = sessionGeneration
            beginAuthorizedCapture(
                owner: owner,
                preferredCameraUID: currentPreferredUID,
                generation: nextGen
            )
        }
    }

    private func detachAllPreviewLayers(stopCleanFeed: Bool = true) {
        if stopCleanFeed && (isCleanFeedRecording || cleanFeedRecorder.isActiveOrStopping) {
            isCleanFeedRecording = false
            let recorder = cleanFeedRecorder
            Task {
                _ = await recorder.stopRecording()
            }
        }
        for hook in previewDetachHooks.values {
            hook()
        }
    }

    private func notifyOwnerStopped(_ owner: CameraPreviewOwner, reason: CameraPreviewTeardownReason) {
        let hooks = Array(ownerStoppedHooks.values)
        for hook in hooks {
            hook(owner, reason)
        }
    }

    private func removeResignObserver() {
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
    }

    /// Starts hardware-accelerated CFR `.mov` clean-feed capture on the active camera session
    /// and anchors `TakeSessionController` to frame 0 for zero-drift `RoughCutBuilder` export.
    func startCleanFeedRecording(
        scriptTitle: String,
        timebase: VideoTimebase = .fps30,
        codec: MacCleanFeedCodec = .h264,
        outputDirectory: URL? = nil,
        takeSession: TakeSessionController? = nil
    ) throws -> URL {
        guard attachedSession != nil else {
            throw MacCleanFeedRecorderError.cameraSessionUnavailable
        }
        var resolvedWidth = 1920
        var resolvedHeight = 1080
        if let device = attachedDevice {
            let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            if dims.width >= 320, dims.height >= 180 {
                resolvedWidth = Int(dims.width)
                resolvedHeight = Int(dims.height)
            }
        }
        let outputURL = try MacCleanFeedRecorder.defaultOutputURL(
            scriptTitle: scriptTitle,
            directory: outputDirectory
        )
        try cleanFeedRecorder.startRecording(
            backend: backend,
            outputURL: outputURL,
            timebase: timebase,
            videoWidth: resolvedWidth,
            videoHeight: resolvedHeight,
            codec: codec,
            onFirstFrameAnchor: { [weak takeSession] uptime, filename in
                takeSession?.attachLocalCleanFeedRecording(
                    filename: filename,
                    anchorSystemUptime: uptime
                )
            }
        )
        isCleanFeedRecording = true
        return outputURL
    }

    /// Stops active CFR clean-feed capture and flushes the `.mov` file cleanly to disk.
    @discardableResult
    func stopCleanFeedRecording() async -> MacCleanFeedRecordingResult? {
        guard isCleanFeedRecording || cleanFeedRecorder.isActiveOrStopping else { return nil }
        let result = await cleanFeedRecorder.stopRecording()
        isCleanFeedRecording = false
        if let result {
            lastCleanFeedRecording = result
        }
        return result
    }

    private func finishPendingHandoffs(expectedGeneration: UInt64) {
        guard handoffGeneration == expectedGeneration, isHandoffPending else { return }
        handoffTimeoutTask?.cancel()
        handoffTimeoutTask = nil
        isHandoffPending = false
        let callbacks = pendingHandoffCompletions
        pendingHandoffCompletions.removeAll()
        for callback in callbacks {
            callback()
        }
    }
}
