//
//  MacCameraFramingModels.swift
//  Dante for Creators
//
//  Pure value types, camera selection policy, framing guide geometry, and
//  docked panel layout calculations for macOS Inline Continuity Camera /
//  Webcam Framing Preview (`#56`). Zero hardware or AVFoundation dependencies.
//

import CoreGraphics
import Foundation

// MARK: - Camera Device Taxonomy & Descriptors

nonisolated enum MacCameraDeviceKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case continuityCamera
    case external
    case builtIn

    var label: String {
        switch self {
        case .continuityCamera: return "Continuity Camera"
        case .external:         return "USB / External"
        case .builtIn:          return "Built-In"
        }
    }

    var shortBadge: String {
        switch self {
        case .continuityCamera: return "iPhone"
        case .external:         return "USB"
        case .builtIn:          return "Mac"
        }
    }

    var systemImage: String {
        switch self {
        case .continuityCamera: return "iphone"
        case .external:         return "web.camera"
        case .builtIn:          return "laptopcomputer"
        }
    }

    /// Automatic fallback priority when neither an explicit camera pin nor
    /// `AVCaptureDevice.systemPreferredCamera` resolves to a usable camera.
    var fallbackPriority: Int {
        switch self {
        case .continuityCamera: return 0
        case .external:         return 1
        case .builtIn:          return 2
        }
    }
}

nonisolated struct MacCameraDeviceDescriptor: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let localizedName: String
    let kind: MacCameraDeviceKind
    let isSuspended: Bool
    let isConnected: Bool

    var uniqueID: String { id }

    var isSelectable: Bool {
        isConnected && !isSuspended
    }

    init(
        id: String,
        localizedName: String,
        kind: MacCameraDeviceKind,
        isSuspended: Bool = false,
        isConnected: Bool = true
    ) {
        self.id = id
        self.localizedName = localizedName
        self.kind = kind
        self.isSuspended = isSuspended
        self.isConnected = isConnected
    }
}

// MARK: - Authorization, Dock Side, Size & Lifecycle States

nonisolated enum CameraAuthorizationState: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted

    static let cameraPrivacySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
    )
}

nonisolated enum CameraPreviewDockSide: String, CaseIterable, Identifiable, Equatable, Sendable {
    case trailing
    case leading

    var id: String { rawValue }

    var label: String {
        switch self {
        case .trailing: return "Right"
        case .leading:  return "Left"
        }
    }

    var systemImage: String {
        switch self {
        case .trailing: return "sidebar.right"
        case .leading:  return "sidebar.left"
        }
    }

    var flipped: CameraPreviewDockSide {
        self == .trailing ? .leading : .trailing
    }
}

nonisolated enum CameraPreviewSizePreset: String, CaseIterable, Identifiable, Equatable, Sendable {
    case compact
    case expanded

    var id: String { rawValue }

    var label: String {
        switch self {
        case .compact:  return "Compact"
        case .expanded: return "Expanded"
        }
    }

    /// Exact 16:9 live video canvas dimensions so `.resizeAspect` shows the
    /// full uncropped frame edge-to-edge on standard 16:9 cameras.
    var videoCanvasSize: CGSize {
        switch self {
        case .compact:  return CGSize(width: 224, height: 126)
        case .expanded: return CGSize(width: 304, height: 171)
        }
    }

    /// Total chrome height (slim 26pt top bar + 28pt bottom guide/mirror strip + 2pt dividers).
    static let chromeVerticalHeight: CGFloat = 56

    var panelSize: CGSize {
        CGSize(
            width: videoCanvasSize.width,
            height: videoCanvasSize.height + Self.chromeVerticalHeight
        )
    }

    var toggled: CameraPreviewSizePreset {
        self == .compact ? .expanded : .compact
    }
}

nonisolated enum CameraPreviewOwner: String, Equatable, Sendable {
    case filmPreflight
    case prompterOverlay
}

nonisolated enum CameraPreviewTeardownReason: String, Equatable, Sendable {
    case userToggledOff
    case preRollFinished
    case prompterStarting
    case prompterDismissed
    case prompterForceClosed
    case filmStageIneligible
    case windowHidden
    case appResignedActive
    case systemSleep
    case appTerminating
    case preemptedByNewOwner
    case runtimeError
}

nonisolated enum MacCameraPreviewState: Equatable, Sendable {
    case idle
    case requestingPermission
    case starting
    case running(MacCameraDeviceDescriptor)
    case permissionDenied
    case noCameraAvailable
    case interrupted(String)
    case failed(String)

    var isActiveOrStarting: Bool {
        switch self {
        case .requestingPermission, .starting, .running:
            return true
        case .idle, .permissionDenied, .noCameraAvailable, .interrupted, .failed:
            return false
        }
    }

    var activeDevice: MacCameraDeviceDescriptor? {
        if case .running(let device) = self {
            return device
        }
        return nil
    }
}

// MARK: - Camera Selection Policy

nonisolated enum CameraDeviceSelectionPolicy {
    struct Resolution: Equatable, Sendable {
        let device: MacCameraDeviceDescriptor?
        let fellBackFromPinnedUID: Bool
    }

    /// Resolves which camera to activate given user preference, live discovered devices,
    /// and macOS `AVCaptureDevice.systemPreferredCamera` (which automatically tracks
    /// mounted iPhone Continuity Cameras).
    static func resolve(
        preferredUID: String,
        availableDevices: [MacCameraDeviceDescriptor],
        systemPreferredUID: String?
    ) -> Resolution {
        let trimmedPreferred = preferredUID.trimmingCharacters(in: .whitespacesAndNewlines)
        let usable = availableDevices.filter(\.isSelectable)

        guard !usable.isEmpty else {
            return Resolution(device: nil, fellBackFromPinnedUID: !trimmedPreferred.isEmpty)
        }

        if !trimmedPreferred.isEmpty {
            if let pinned = usable.first(where: { $0.uniqueID == trimmedPreferred }) {
                return Resolution(device: pinned, fellBackFromPinnedUID: false)
            }
        }

        let fellBack = !trimmedPreferred.isEmpty

        if let systemUID = systemPreferredUID,
           !systemUID.isEmpty,
           let preferred = usable.first(where: { $0.uniqueID == systemUID }) {
            return Resolution(device: preferred, fellBackFromPinnedUID: fellBack)
        }

        let sorted = usable.sorted { lhs, rhs in
            if lhs.kind.fallbackPriority != rhs.kind.fallbackPriority {
                return lhs.kind.fallbackPriority < rhs.kind.fallbackPriority
            }
            return lhs.localizedName.localizedCaseInsensitiveCompare(rhs.localizedName) == .orderedAscending
        }
        return Resolution(device: sorted.first, fellBackFromPinnedUID: fellBack)
    }
}

// MARK: - Framing Guide Geometry

nonisolated enum MacFramingGuideGeometry {
    struct Guides: Equatable, Sendable {
        let activeRect: CGRect
        let centerX: CGFloat
        let centerY: CGFloat
        let reticleRadius: CGFloat
        let ruleOfThirdsVerticalX: [CGFloat]
        let ruleOfThirdsHorizontalY: [CGFloat]
        let upperThirdEyeIntersections: [CGPoint]

        static let zero = Guides(
            activeRect: .zero,
            centerX: 0,
            centerY: 0,
            reticleRadius: 0,
            ruleOfThirdsVerticalX: [],
            ruleOfThirdsHorizontalY: [],
            upperThirdEyeIntersections: []
        )

        var isEmpty: Bool {
            activeRect.isEmpty
        }
    }

    /// Computes framing overlay coordinates strictly inside the live rendered video rect
    /// (falling back to container bounds when `videoRectOverride` is nil or degenerate).
    static func compute(
        in containerSize: CGSize,
        videoRectOverride: CGRect? = nil
    ) -> Guides {
        guard containerSize.width > 1,
              containerSize.height > 1,
              containerSize.width.isFinite,
              containerSize.height.isFinite else {
            return .zero
        }

        let containerBounds = CGRect(origin: .zero, size: containerSize)
        let activeRect: CGRect
        if let override = videoRectOverride,
           override.origin.x.isFinite,
           override.origin.y.isFinite,
           override.width.isFinite,
           override.height.isFinite,
           override.width > 4,
           override.height > 4 {
            let clipped = override.intersection(containerBounds)
            activeRect = (!clipped.isNull && clipped.width > 4 && clipped.height > 4)
                ? clipped
                : containerBounds
        } else {
            activeRect = containerBounds
        }

        let centerX = activeRect.midX
        let centerY = activeRect.midY
        let minSide = min(activeRect.width, activeRect.height)
        let reticleRadius = max(5, min(10, minSide * 0.065))

        let x1 = activeRect.minX + activeRect.width / 3.0
        let x2 = activeRect.minX + activeRect.width * 2.0 / 3.0
        let y1 = activeRect.minY + activeRect.height / 3.0
        let y2 = activeRect.minY + activeRect.height * 2.0 / 3.0

        return Guides(
            activeRect: activeRect,
            centerX: centerX,
            centerY: centerY,
            reticleRadius: reticleRadius,
            ruleOfThirdsVerticalX: [x1, x2],
            ruleOfThirdsHorizontalY: [y1, y2],
            upperThirdEyeIntersections: [
                CGPoint(x: x1, y: y1),
                CGPoint(x: x2, y: y1)
            ]
        )
    }
}

// MARK: - Docked Preview Panel Layout Policy

enum CameraPreviewPanelLayoutPolicy {
    static let dockGap: CGFloat = 8
    static let screenMargin: CGFloat = 8
    static let notchTopClearance: CGFloat = 6
    static let edgeFlipHysteresis: CGFloat = 16
    static let fullscreenBottomInset: CGFloat = 96
    static let fullscreenHorizontalInset: CGFloat = 32

    struct LayoutResult: Equatable, Sendable {
        let frame: CGRect
        let resolvedSide: CameraPreviewDockSide
    }

    static func computeLayout(
        overlayMode: OverlayMode,
        followCursorWhenUndocked: Bool,
        parentFrame: CGRect,
        stopButtonFrame: CGRect?,
        preferredSide: CameraPreviewDockSide,
        lastResolvedSide: CameraPreviewDockSide?,
        sizePreset: CameraPreviewSizePreset,
        visibleFrame: CGRect,
        fullScreenFrame: CGRect? = nil
    ) -> LayoutResult {
        let panelSize = sizePreset.panelSize

        // 1. Fullscreen mode: float cleanly in the bottom-trailing (or bottom-leading) corner
        //    above the bottom control bar so ElapsedTimeView (.topTrailing) and Smart Fit HUD never collide.
        if overlayMode == .fullscreen {
            let bounds = fullScreenFrame ?? visibleFrame
            let x: CGFloat
            switch preferredSide {
            case .trailing:
                x = bounds.maxX - panelSize.width - fullscreenHorizontalInset
            case .leading:
                x = bounds.minX + fullscreenHorizontalInset
            }
            let y = bounds.minY + fullscreenBottomInset
            let clamped = clamp(
                CGRect(origin: CGPoint(x: x, y: y), size: panelSize),
                inside: bounds,
                margin: screenMargin
            )
            return LayoutResult(frame: clamped, resolvedSide: preferredSide)
        }

        // 2. Follow-Cursor floating mode: anchor beneath the interactive top-center StopButtonPanel
        //    so the camera strip stays clickable and never chases the cursor at 60 Hz.
        if overlayMode == .floating && followCursorWhenUndocked {
            let anchor = stopButtonFrame ?? CGRect(
                x: visibleFrame.midX - 59,
                y: visibleFrame.maxY - 44,
                width: 118,
                height: 36
            )
            let x = anchor.midX - panelSize.width / 2
            let y = anchor.minY - dockGap - panelSize.height
            let clamped = clamp(
                CGRect(origin: CGPoint(x: x, y: y), size: panelSize),
                inside: visibleFrame,
                margin: screenMargin
            )
            return LayoutResult(frame: clamped, resolvedSide: preferredSide)
        }

        // 3. Floating & Snapped Notch modes: dock 8pt beside parent panel with hysteresis auto-flip.
        let trailingX = parentFrame.maxX + dockGap
        let leadingX = parentFrame.minX - dockGap - panelSize.width

        let trailingFits = trailingX + panelSize.width <= visibleFrame.maxX - screenMargin
        let leadingFits = leadingX >= visibleFrame.minX + screenMargin

        let resolvedSide: CameraPreviewDockSide = {
            if let last = lastResolvedSide, last != preferredSide {
                // Require extra hysteresis clearance before flipping back to preferredSide during drag.
                let preferredFitsWithHysteresis: Bool = {
                    switch preferredSide {
                    case .trailing:
                        return trailingX + panelSize.width <= visibleFrame.maxX - screenMargin - edgeFlipHysteresis
                    case .leading:
                        return leadingX >= visibleFrame.minX + screenMargin + edgeFlipHysteresis
                    }
                }()
                if !preferredFitsWithHysteresis {
                    let lastStillFits = (last == .trailing) ? trailingFits : leadingFits
                    if lastStillFits {
                        return last
                    }
                }
            }

            switch preferredSide {
            case .trailing:
                if trailingFits { return .trailing }
                if leadingFits { return .leading }
                return .trailing
            case .leading:
                if leadingFits { return .leading }
                if trailingFits { return .trailing }
                return .leading
            }
        }()

        let rawX = resolvedSide == .trailing ? trailingX : leadingX
        let rawY: CGFloat
        if overlayMode == .pinned {
            // Keep macOS menu bar items unobstructed to the left/right of the hardware notch.
            rawY = visibleFrame.maxY - notchTopClearance - panelSize.height
        } else {
            // Align top edge cleanly with the floating prompter window.
            rawY = parentFrame.maxY - panelSize.height
        }

        let clamped = clamp(
            CGRect(origin: CGPoint(x: rawX, y: rawY), size: panelSize),
            inside: visibleFrame,
            margin: screenMargin
        )
        return LayoutResult(frame: clamped, resolvedSide: resolvedSide)
    }

    private static func clamp(_ rect: CGRect, inside bounds: CGRect, margin: CGFloat) -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return rect }
        let minX = bounds.minX + margin
        let maxX = max(minX, bounds.maxX - rect.width - margin)
        let minY = bounds.minY + margin
        let maxY = max(minY, bounds.maxY - rect.height - margin)
        return CGRect(
            x: min(max(rect.origin.x, minX), maxX),
            y: min(max(rect.origin.y, minY), maxY),
            width: rect.width,
            height: rect.height
        )
    }
}
