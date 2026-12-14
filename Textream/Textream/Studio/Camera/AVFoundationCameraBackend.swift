//
//  AVFoundationCameraBackend.swift
//  Dante for Creators
//
//  Real AVFoundation camera capture backend for macOS Inline Continuity Camera
//  & USB webcam framing preview (`#56`).
//
//  Safety & Contention Contracts:
//  - Strictly video-only (never attaches an audio input; zero CoreAudio / Bluetooth HFP conflict).
//  - Caps capture preset to `.hd1280x720` when supported (falls back safely for fixed-format capture cards).
//  - Runs all blocking session configuration/start/stop on a single serial `captureQueue`.
//  - Immediately destroys inputs and deallocates `AVCaptureSession` on stop so OBS/Zoom never face contention.
//  - Guards headless XCTest (`XCTestConfigurationFilePath`) and `#if BENCHMARK` from touching hardware/TCC.
//

import AppKit
@preconcurrency import AVFoundation
import Foundation
import os

nonisolated private final class SystemPreferredCameraKVOProxy: NSObject {
    private let observingLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let onChange: @MainActor @Sendable () -> Void

    init(onChange: @escaping @MainActor @Sendable () -> Void) {
        self.onChange = onChange
        super.init()
    }

    func start() {
        let shouldRegister = observingLock.withLock { isObserving -> Bool in
            guard !isObserving else { return false }
            isObserving = true
            return true
        }
        guard shouldRegister else { return }
        AVCaptureDevice.addObserver(
            self,
            forKeyPath: "systemPreferredCamera",
            options: [.new],
            context: nil
        )
    }

    func stop() {
        let shouldRemove = observingLock.withLock { isObserving -> Bool in
            guard isObserving else { return false }
            isObserving = false
            return true
        }
        guard shouldRemove else { return }
        AVCaptureDevice.removeObserver(self, forKeyPath: "systemPreferredCamera")
    }

    deinit {
        stop()
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard keyPath == "systemPreferredCamera" else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
            return
        }
        let handler = onChange
        Task { @MainActor in
            handler()
        }
    }
}

@MainActor
final class AVFoundationCameraBackend: MacCameraCaptureBackend {
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? DanteAppLinks.bundleIdentifier,
        category: "CameraFraming"
    )
    nonisolated private let captureQueue = DispatchQueue(
        label: "com.dante.macos.camera.capture",
        qos: .userInitiated
    )

    /// Atomic generation counter shared across `@MainActor` and `captureQueue` so an in-flight
    /// Wi-Fi Continuity Camera `startRunning()` immediately tears itself down if cancelled mid-start.
    nonisolated private let activeGenerationLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// Tracks whether `captureQueue` has any active or pending capture work so termination
    /// drain returns immediately in 0ms when the camera preview was never opened or already stopped.
    nonisolated private let hasCaptureActivityLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// Owned and mutated exclusively on `captureQueue`.
    nonisolated(unsafe) private var queueSession: AVCaptureSession?
    nonisolated(unsafe) private var queueDevice: AVCaptureDevice?

    /// Published strictly on `@MainActor` for `AVCaptureVideoPreviewLayer` and `RotationCoordinator`.
    private(set) var attachedSession: AVCaptureSession?
    private(set) var attachedDevice: AVCaptureDevice?

    nonisolated(unsafe) private var avObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var sessionRuntimeObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var systemPreferredProxy: SystemPreferredCameraKVOProxy?
    private var activeDiscoverySession: AVCaptureDevice.DiscoverySession?
    nonisolated(unsafe) private var discoveryObservation: NSKeyValueObservation?

    private static var isHeadlessTestOrBenchmark: Bool {
        #if BENCHMARK
        return true
        #else
        return ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #endif
    }

    private static var discoveryDeviceTypes: [AVCaptureDevice.DeviceType] {
        // Intentionally excludes `.deskViewCamera` (overhead table crop) so default
        // framing lists only face/studio cameras: Built-In, Continuity Camera, and USB/External.
        [.builtInWideAngleCamera, .continuityCamera, .external]
    }

    deinit {
        for observer in avObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in sessionRuntimeObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        systemPreferredProxy?.stop()
        discoveryObservation?.invalidate()
        let sessionToStop = queueSession
        queueSession = nil
        queueDevice = nil
        if let sessionToStop {
            captureQueue.async {
                Self.tearDownSession(sessionToStop)
            }
        }
    }

    func authorizationStatus() -> CameraAuthorizationState {
        guard !Self.isHeadlessTestOrBenchmark else { return .denied }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: return .notDetermined
        case .authorized:    return .authorized
        case .denied:        return .denied
        case .restricted:    return .restricted
        @unknown default:    return .denied
        }
    }

    func requestAuthorization(completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard !Self.isHeadlessTestOrBenchmark else {
            completion(false)
            return
        }
        AVCaptureDevice.requestAccess(for: .video) { granted in
            Task { @MainActor in
                completion(granted)
            }
        }
    }

    func snapshotDevices() -> [MacCameraDeviceDescriptor] {
        guard !Self.isHeadlessTestOrBenchmark else { return [] }
        let discovery = activeDiscoverySession ?? AVCaptureDevice.DiscoverySession(
            deviceTypes: Self.discoveryDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices.map(Self.descriptor(for:))
    }

    func systemPreferredCameraUID() -> String? {
        guard !Self.isHeadlessTestOrBenchmark else { return nil }
        return AVCaptureDevice.systemPreferredCamera?.uniqueID
    }

    func startSession(
        deviceUID: String,
        generation: UInt64,
        onStarted: @escaping @MainActor @Sendable (UInt64, MacCameraDeviceDescriptor) -> Void,
        onFailure: @escaping @MainActor @Sendable (UInt64, String) -> Void,
        onInterrupted: @escaping @MainActor @Sendable (UInt64, String) -> Void
    ) {
        guard !Self.isHeadlessTestOrBenchmark else {
            onFailure(generation, "Camera preview is unavailable in headless test environments.")
            return
        }

        // Detach any prior preview layer binding synchronously on MainActor before mutating captureQueue.
        attachedSession = nil
        attachedDevice = nil
        activeGenerationLock.withLock { $0 = generation }
        hasCaptureActivityLock.withLock { $0 = true }

        let generationLock = activeGenerationLock
        let activityLock = hasCaptureActivityLock
        captureQueue.async { [weak self] in
            guard let self else { return }

            if let existing = self.queueSession {
                self.queueSession = nil
                self.queueDevice = nil
                Self.tearDownSession(existing)
            }

            guard generationLock.withLock({ $0 == generation }) else {
                activityLock.withLock { $0 = false }
                return
            }

            guard let device = AVCaptureDevice(uniqueID: deviceUID),
                  device.hasMediaType(.video),
                  device.isConnected,
                  !device.isSuspended else {
                activityLock.withLock { $0 = false }
                Task { @MainActor in
                    onFailure(generation, "Selected camera is unavailable or disconnected.")
                }
                return
            }

            let session = AVCaptureSession()
            session.beginConfiguration()

            let input: AVCaptureDeviceInput
            do {
                input = try AVCaptureDeviceInput(device: device)
            } catch {
                session.commitConfiguration()
                activityLock.withLock { $0 = false }
                let message = "Couldn't open \(device.localizedName): \(error.localizedDescription)"
                Task { @MainActor in
                    onFailure(generation, message)
                }
                return
            }

            guard session.canAddInput(input) else {
                session.commitConfiguration()
                activityLock.withLock { $0 = false }
                let message = "\(device.localizedName) couldn't be attached to the preview session."
                Task { @MainActor in
                    onFailure(generation, message)
                }
                return
            }

            // Attach input BEFORE evaluating presets so fixed-format 1080p/4K UVC capture cards
            // (e.g., Elgato Cam Link) are checked against real device capabilities.
            session.addInput(input)
            if session.canSetSessionPreset(.hd1280x720) {
                session.sessionPreset = .hd1280x720
            } else if session.canSetSessionPreset(.medium) {
                session.sessionPreset = .medium
            }
            session.commitConfiguration()

            // Re-check generation before potentially blocking startRunning() (e.g. Wi-Fi Continuity Camera).
            guard generationLock.withLock({ $0 == generation }) else {
                Self.tearDownSession(session)
                activityLock.withLock { $0 = false }
                return
            }

            session.startRunning()

            guard generationLock.withLock({ $0 == generation }) else {
                Self.tearDownSession(session)
                activityLock.withLock { $0 = false }
                return
            }

            guard session.isRunning else {
                Self.tearDownSession(session)
                activityLock.withLock { $0 = false }
                let message = "\(device.localizedName) may be in use by another app such as OBS or Zoom."
                Task { @MainActor in
                    onInterrupted(generation, message)
                }
                return
            }

            self.queueSession = session
            self.queueDevice = device
            let descriptor = Self.descriptor(for: device)

            Task { @MainActor [weak self] in
                // Do NOT call stopSession() if generation was superseded: the superseding
                // startSession/stopSession already queued serial captureQueue teardown of
                // `queueSession`, and calling stopSession() here would poison the newer generation.
                guard let self, self.activeGenerationLock.withLock({ $0 == generation }) else {
                    return
                }
                self.installSessionObservers(
                    for: session,
                    generation: generation,
                    onFailure: onFailure,
                    onInterrupted: onInterrupted
                )
                self.attachedSession = session
                self.attachedDevice = device
                onStarted(generation, descriptor)
            }
        }
    }

    func stopSession(completion: (@MainActor @Sendable () -> Void)?) {
        // 1. Invalidate any in-flight start and detach MainActor preview layer bindings immediately.
        activeGenerationLock.withLock { $0 &+= 1 }
        attachedSession = nil
        attachedDevice = nil
        removeSessionRuntimeObservers()

        let activityLock = hasCaptureActivityLock
        // 2. Stop and destroy AVCaptureSession + inputs on the serial captureQueue.
        captureQueue.async { [weak self] in
            if let self, let session = self.queueSession {
                self.queueSession = nil
                self.queueDevice = nil
                Self.tearDownSession(session)
            }
            activityLock.withLock { $0 = false }
            if let completion {
                Task { @MainActor in
                    completion()
                }
            }
        }
    }

    func stopSessionBoundedForTermination(timeout: TimeInterval) {
        activeGenerationLock.withLock { $0 &+= 1 }
        attachedSession = nil
        attachedDevice = nil
        removeSessionRuntimeObservers()
        stopObservingEnvironment()

        // Fast path: skip blocking semaphore wait if camera capture was never started or already drained.
        let hadActivity = hasCaptureActivityLock.withLock { $0 }
        guard hadActivity else { return }

        let activityLock = hasCaptureActivityLock
        let semaphore = DispatchSemaphore(value: 0)
        captureQueue.async { [weak self] in
            if let self, let session = self.queueSession {
                self.queueSession = nil
                self.queueDevice = nil
                Self.tearDownSession(session)
            }
            activityLock.withLock { $0 = false }
            semaphore.signal()
        }
        let clampedTimeout = max(0.05, min(1.0, timeout))
        _ = semaphore.wait(timeout: .now() + clampedTimeout)
    }

    /// Serializes `AVCaptureVideoDataOutput` attachment strictly onto `captureQueue` so
    /// `AVCaptureSession.beginConfiguration()/addOutput/commitConfiguration()` never races
    /// with session startup or teardown.
    nonisolated func attachVideoDataOutput(_ output: AVCaptureVideoDataOutput) -> Bool {
        captureQueue.sync {
            guard let session = self.queueSession else { return false }
            session.beginConfiguration()
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                return false
            }
            session.addOutput(output)
            session.commitConfiguration()
            return true
        }
    }

    /// Serializes `AVCaptureVideoDataOutput` removal strictly onto `captureQueue`.
    nonisolated func detachVideoDataOutput(_ output: AVCaptureVideoDataOutput) {
        captureQueue.sync {
            guard let session = self.queueSession else { return }
            guard session.outputs.contains(output) else { return }
            session.beginConfiguration()
            session.removeOutput(output)
            session.commitConfiguration()
        }
    }

    func startObservingEnvironment(
        onDevicesChanged: @escaping @MainActor @Sendable () -> Void,
        onSystemSleep: @escaping @MainActor @Sendable () -> Void
    ) {
        guard !Self.isHeadlessTestOrBenchmark else { return }
        stopObservingEnvironment()

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: Self.discoveryDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        activeDiscoverySession = discovery
        // Create NSKeyValueObservation from a `nonisolated` static helper so its non-@Sendable
        // changeHandler does NOT inherit `@MainActor` executor assertions when CMIO delivers KVO off-main.
        discoveryObservation = Self.observeDiscoveryDevices(discovery, onChange: onDevicesChanged)

        let preferredProxy = SystemPreferredCameraKVOProxy {
            onDevicesChanged()
        }
        preferredProxy.start()
        systemPreferredProxy = preferredProxy

        let defaultCenter = NotificationCenter.default
        let connected = defaultCenter.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                onDevicesChanged()
            }
        }
        let disconnected = defaultCenter.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                onDevicesChanged()
            }
        }
        avObservers.append(contentsOf: [connected, disconnected])

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let willSleep = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                onSystemSleep()
            }
        }
        let screensDidSleep = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                onSystemSleep()
            }
        }
        workspaceObservers.append(contentsOf: [willSleep, screensDidSleep])
    }

    func stopObservingEnvironment() {
        discoveryObservation?.invalidate()
        discoveryObservation = nil
        activeDiscoverySession = nil
        systemPreferredProxy?.stop()
        systemPreferredProxy = nil

        for observer in avObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        avObservers.removeAll()

        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    nonisolated private static func observeDiscoveryDevices(
        _ discovery: AVCaptureDevice.DiscoverySession,
        onChange: @escaping @MainActor @Sendable () -> Void
    ) -> NSKeyValueObservation {
        discovery.observe(\.devices, options: [.new]) { _, _ in
            Task { @MainActor in
                onChange()
            }
        }
    }

    private func removeSessionRuntimeObservers() {
        for observer in sessionRuntimeObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        sessionRuntimeObservers.removeAll()
    }

    private func installSessionObservers(
        for session: AVCaptureSession,
        generation: UInt64,
        onFailure: @escaping @MainActor @Sendable (UInt64, String) -> Void,
        onInterrupted: @escaping @MainActor @Sendable (UInt64, String) -> Void
    ) {
        removeSessionRuntimeObservers()
        let center = NotificationCenter.default

        let runtimeErr = center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let detail = (notification.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
                ?? "Camera preview encountered an unexpected hardware error."
            Task { @MainActor [weak self] in
                guard let self, self.activeGenerationLock.withLock({ $0 == generation }) else { return }
                self.logger.warning("Camera preview runtime error: \(detail, privacy: .public)")
                onFailure(generation, detail)
            }
        }

        let interrupted = center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeGenerationLock.withLock({ $0 == generation }) else { return }
                self.logger.info("Camera preview interrupted by system or another capture client")
                onInterrupted(generation, "Camera is in use by another app or temporarily suspended.")
            }
        }

        sessionRuntimeObservers = [runtimeErr, interrupted]
    }

    nonisolated private static func descriptor(for device: AVCaptureDevice) -> MacCameraDeviceDescriptor {
        let kind: MacCameraDeviceKind
        switch device.deviceType {
        case .continuityCamera:
            kind = .continuityCamera
        case .external:
            kind = .external
        default:
            kind = .builtIn
        }
        return MacCameraDeviceDescriptor(
            id: device.uniqueID,
            localizedName: device.localizedName,
            kind: kind,
            isSuspended: device.isSuspended,
            isConnected: device.isConnected
        )
    }

    nonisolated private static func tearDownSession(_ session: AVCaptureSession) {
        if session.isRunning {
            session.stopRunning()
        }
        session.beginConfiguration()
        for input in session.inputs {
            session.removeInput(input)
        }
        for output in session.outputs {
            session.removeOutput(output)
        }
        session.commitConfiguration()
    }
}
