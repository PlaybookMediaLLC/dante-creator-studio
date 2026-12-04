//
//  MacCameraPreviewSurfaceView.swift
//  Dante for Creators
//
//  Flipped AppKit AVCaptureVideoPreviewLayer host for macOS Continuity Camera
//  & USB webcam framing previews (`#56`).
//  - `isFlipped = true` aligns `layerRectConverted(fromMetadataOutputRect:)` with SwiftUI `Canvas`.
//  - Default `.resizeAspect` displays 100% of the sensor frame edge-to-edge (no hidden background clutter).
//  - Supports `AVCaptureDevice.RotationCoordinator` (portrait/landscape Continuity Camera) with safe
//    `Task { @MainActor }` KVO hopping and horizontal layer-transform mirror fallback for UVC capture cards.
//

import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import Observation
import QuartzCore
import SwiftUI

@Observable
@MainActor
final class MacCameraPreviewCoordinateBridge {
    private struct GeometrySignature: Equatable {
        let width: Int
        let height: Int
        let angle: Int
        let mirrored: Bool
        let videoRectX: Int
        let videoRectY: Int
        let videoRectW: Int
        let videoRectH: Int
    }

    private(set) var geometryRevision: Int = 0
    @ObservationIgnored private weak var previewView: MacCameraPreviewNSView?
    @ObservationIgnored private var lastSignature: GeometrySignature?

    func attach(_ view: MacCameraPreviewNSView) {
        previewView = view
    }

    func detach(_ view: MacCameraPreviewNSView) {
        guard previewView === view else { return }
        previewView = nil
    }

    func notifyGeometryChangedIfNeeded(
        size: CGSize,
        angle: CGFloat,
        mirrored: Bool,
        videoRect: CGRect?
    ) {
        guard size.width.isFinite, size.height.isFinite, angle.isFinite else { return }
        let r = videoRect ?? .zero
        let signature = GeometrySignature(
            width: Int(size.width.rounded()),
            height: Int(size.height.rounded()),
            angle: Int(angle.rounded()),
            mirrored: mirrored,
            videoRectX: r.origin.x.isFinite ? Int(r.origin.x.rounded()) : 0,
            videoRectY: r.origin.y.isFinite ? Int(r.origin.y.rounded()) : 0,
            videoRectW: r.size.width.isFinite ? Int(r.size.width.rounded()) : 0,
            videoRectH: r.size.height.isFinite ? Int(r.size.height.rounded()) : 0
        )
        guard signature != lastSignature else { return }
        lastSignature = signature
        DispatchQueue.main.async { [weak self] in
            self?.geometryRevision &+= 1
        }
    }

    func videoPreviewRect() -> CGRect? {
        previewView?.videoPreviewRect()
    }
}

struct MacCameraPreviewSurfaceView: NSViewRepresentable {
    let coordinator: MacCameraSessionCoordinator
    let coordinateBridge: MacCameraPreviewCoordinateBridge
    let isMirrored: Bool

    func makeNSView(context: Context) -> MacCameraPreviewNSView {
        let view = MacCameraPreviewNSView()
        view.configure(
            coordinator: coordinator,
            coordinateBridge: coordinateBridge,
            isMirrored: isMirrored
        )
        return view
    }

    func updateNSView(_ nsView: MacCameraPreviewNSView, context: Context) {
        _ = coordinator.attachmentRevision
        nsView.configure(
            coordinator: coordinator,
            coordinateBridge: coordinateBridge,
            isMirrored: isMirrored
        )
    }

    static func dismantleNSView(_ nsView: MacCameraPreviewNSView, coordinator: ()) {
        nsView.teardown()
    }
}

@MainActor
final class MacCameraPreviewNSView: NSView {
    override var isFlipped: Bool { true }

    private let previewLayer = AVCaptureVideoPreviewLayer()
    private weak var coordinator: MacCameraSessionCoordinator?
    private weak var coordinateBridge: MacCameraPreviewCoordinateBridge?
    private var detachHookToken: UUID?
    private var configuredDeviceID: String?
    private var isMirrored: Bool = true
    private var currentPreviewAngle: CGFloat = 0
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationGeneration: UInt64 = 0
    nonisolated(unsafe) private var previewAngleObservation: NSKeyValueObservation?
    nonisolated(unsafe) private var sessionObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupPreviewLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupPreviewLayer()
    }

    deinit {
        previewAngleObservation?.invalidate()
        for observer in sessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func setupPreviewLayer() {
        let rootLayer = CALayer()
        rootLayer.backgroundColor = NSColor.black.cgColor
        rootLayer.masksToBounds = true
        // AppKit layer-hosting views should assign `layer` before setting `wantsLayer = true`.
        layer = rootLayer
        wantsLayer = true

        previewLayer.videoGravity = .resizeAspect
        previewLayer.bounds = bounds
        previewLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        rootLayer.addSublayer(previewLayer)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            invalidateRotationCoordinator()
            return
        }
        installRotationCoordinatorIfNeeded()
        applyOrientationAndMirroring()
        notifyGeometryChanged()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Always update `bounds` + `position` (never `frame`) because horizontal mirror
        // fallback applies a non-identity `CATransform3DMakeScale(-1, 1, 1)` transform.
        previewLayer.bounds = bounds
        previewLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
        notifyGeometryChanged()
    }

    func configure(
        coordinator: MacCameraSessionCoordinator,
        coordinateBridge: MacCameraPreviewCoordinateBridge,
        isMirrored: Bool
    ) {
        if self.coordinator !== coordinator {
            unregisterDetachHook()
            self.coordinator = coordinator
            detachHookToken = coordinator.registerPreviewDetachHook { [weak self] in
                self?.detachSessionImmediately()
            }
        }

        if self.coordinateBridge !== coordinateBridge {
            self.coordinateBridge?.detach(self)
            self.coordinateBridge = coordinateBridge
        }
        self.coordinateBridge?.attach(self)

        self.isMirrored = isMirrored

        let targetSession = coordinator.attachedSession
        let sessionChanged = previewLayer.session !== targetSession
        if sessionChanged {
            removeSessionObservers()
            previewLayer.session = targetSession
            if let targetSession {
                installSessionObservers(for: targetSession)
            }
        }

        let targetDevice = coordinator.attachedDevice
        if configuredDeviceID != targetDevice?.uniqueID {
            invalidateRotationCoordinator()
            configuredDeviceID = targetDevice?.uniqueID
        }
        installRotationCoordinatorIfNeeded()
        applyOrientationAndMirroring()
        notifyGeometryChanged()

        // Re-check once after new session attachment in case format description arrived immediately.
        if sessionChanged, let targetSession {
            DispatchQueue.main.async { [weak self, weak targetSession] in
                guard let self,
                      let targetSession,
                      self.previewLayer.session === targetSession else { return }
                self.applyOrientationAndMirroring()
                self.notifyGeometryChanged()
            }
        }
    }

    func detachSessionImmediately() {
        invalidateRotationCoordinator()
        removeSessionObservers()
        configuredDeviceID = nil
        previewLayer.session = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.transform = CATransform3DIdentity
        CATransaction.commit()
        notifyGeometryChanged()
    }

    func teardown() {
        detachSessionImmediately()
        unregisterDetachHook()
        coordinateBridge?.detach(self)
        coordinateBridge = nil
        coordinator = nil
    }

    func videoPreviewRect() -> CGRect? {
        guard window != nil,
              !bounds.isEmpty,
              previewLayer.session != nil,
              previewLayer.connection != nil else { return nil }
        let converted = previewLayer.layerRectConverted(
            fromMetadataOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1)
        )
        let normalized = converted.standardized
        guard normalized.origin.x.isFinite,
              normalized.origin.y.isFinite,
              normalized.size.width.isFinite,
              normalized.size.height.isFinite,
              normalized.width > 4,
              normalized.height > 4 else { return nil }
        return normalized
    }

    // MARK: - Orientation, Mirroring & Geometry Observers

    private func unregisterDetachHook() {
        if let token = detachHookToken {
            coordinator?.unregisterPreviewDetachHook(token)
            detachHookToken = nil
        }
    }

    private func installSessionObservers(for session: AVCaptureSession) {
        let center = NotificationCenter.default
        let didStart = center.addObserver(
            forName: AVCaptureSession.didStartRunningNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyOrientationAndMirroring()
                self?.notifyGeometryChanged()
            }
        }
        let formatChanged = center.addObserver(
            forName: AVCaptureInput.Port.formatDescriptionDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyOrientationAndMirroring()
                self?.notifyGeometryChanged()
            }
        }
        sessionObservers = [didStart, formatChanged]
    }

    private func removeSessionObservers() {
        for observer in sessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        sessionObservers.removeAll()
    }

    private func installRotationCoordinatorIfNeeded() {
        guard window != nil,
              rotationCoordinator == nil,
              let device = coordinator?.attachedDevice,
              device.uniqueID == configuredDeviceID else { return }

        let rotCoord = AVCaptureDevice.RotationCoordinator(
            device: device,
            previewLayer: previewLayer
        )
        rotationCoordinator = rotCoord
        rotationGeneration &+= 1
        let expectedGen = rotationGeneration
        // Prime initial preview angle synchronously to avoid a 1-frame unrotated flash.
        currentPreviewAngle = rotCoord.videoRotationAngleForHorizonLevelPreview

        // Create NSKeyValueObservation inside a `nonisolated` static helper so its non-@Sendable
        // changeHandler does NOT inherit `@MainActor` queue assertions when delivered off-main.
        previewAngleObservation = Self.observePreviewRotationAngle(rotCoord) { [weak self] angle in
            guard let self, self.rotationGeneration == expectedGen else { return }
            self.currentPreviewAngle = angle
            self.applyOrientationAndMirroring()
            self.notifyGeometryChanged()
        }
    }

    nonisolated private static func observePreviewRotationAngle(
        _ coordinator: AVCaptureDevice.RotationCoordinator,
        onAngleChanged: @escaping @MainActor @Sendable (CGFloat) -> Void
    ) -> NSKeyValueObservation {
        coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.new]
        ) { _, change in
            guard let angle = change.newValue else { return }
            Task { @MainActor in
                onAngleChanged(angle)
            }
        }
    }

    private func invalidateRotationCoordinator() {
        rotationGeneration &+= 1
        previewAngleObservation?.invalidate()
        previewAngleObservation = nil
        rotationCoordinator = nil
        currentPreviewAngle = 0
    }

    private func applyOrientationAndMirroring() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard let connection = previewLayer.connection else {
            previewLayer.transform = isMirrored
                ? CATransform3DMakeScale(-1, 1, 1)
                : CATransform3DIdentity
            return
        }

        if connection.isVideoRotationAngleSupported(currentPreviewAngle) {
            connection.videoRotationAngle = currentPreviewAngle
        }

        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = isMirrored
            previewLayer.transform = CATransform3DIdentity
        } else {
            // UVC / HDMI capture cards often report `isVideoMirroringSupported == false`;
            // mirror the preview sublayer cleanly while keeping framing guides unmirrored.
            previewLayer.transform = isMirrored
                ? CATransform3DMakeScale(-1, 1, 1)
                : CATransform3DIdentity
        }
    }

    private func notifyGeometryChanged() {
        coordinateBridge?.notifyGeometryChangedIfNeeded(
            size: bounds.size,
            angle: currentPreviewAngle,
            mirrored: isMirrored,
            videoRect: videoPreviewRect()
        )
    }
}
