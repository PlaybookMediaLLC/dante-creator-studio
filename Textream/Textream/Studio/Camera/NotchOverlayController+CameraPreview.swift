//
//  NotchOverlayController+CameraPreview.swift
//  Dante for Creators
//
//  Manages the sibling docked `cameraPreviewPanel` attached to Floating,
//  Snapped Notch, Follow-Cursor (`stopButtonPanel`), and Fullscreen overlays (`#56`).
//
//  Privacy & Contention Guarantees:
//  - `cameraPreviewPanel.sharingType` is unconditionally `.none` whenever
//    `NotchSettings.shared.hideFromScreenShare == true` (set BEFORE ordering front).
//  - Synchronous teardown fires immediately on toggle-off, `dismiss()` (before 0.4s
//    animation), `forceClose()`, `removeStopButton()`, pre-roll end (when auto-hide is on),
//    system/display sleep, and app termination.
//

import AppKit
import Foundation
import SwiftUI

extension NotchOverlayController {

    /// Unconditional screen-share exclusion policy (`AC-2` / Decision D1):
    /// whenever `hideFromScreenShare` is enabled, the framing preview strip stays `.none`
    /// even if the creator opted into a per-take script-demo screen-share override.
    var effectiveCameraPreviewSharingType: NSWindow.SharingType {
        NotchSettings.shared.hideFromScreenShare ? .none : .readOnly
    }

    var isCameraPreviewPanelVisible: Bool {
        cameraPreviewPanel != nil
    }

    var currentCameraPreviewPanelSharingType: NSWindow.SharingType? {
        cameraPreviewPanel?.sharingType
    }

    private var cameraHostPanel: NSPanel? {
        if activeSessionOverlayMode == .floating && activeSessionFollowCursor {
            return stopButtonPanel
        }
        return panel
    }

    func syncCameraPreviewPanelSharingType() {
        cameraPreviewPanel?.sharingType = effectiveCameraPreviewSharingType
    }

    func toggleCameraPreview() {
        guard isShowing,
              !isDismissing,
              !takeSession.isAwaitingOBSStart,
              !overlayContent.isInlineEditing else { return }

        if cameraPreviewPanel != nil {
            hideCameraPreview(reason: .userToggledOff)
        } else {
            cameraPreviewPinnedManually = true
            cameraPreviewOpenedForPreRoll = false
            showCameraPreview(isAutoPreRoll: false)
        }
    }

    func schedulePreRollCameraPreviewIfEligible(revealDelay: Duration) {
        let settings = NotchSettings.shared
        guard settings.framingPreviewAutoCheckOnPreRoll,
              !takeSession.isAwaitingOBSStart,
              !isDismissing,
              isShowing else { return }

        cameraPreviewRevealTask?.cancel()
        let expectedSessionGen = sessionGeneration
        if revealDelay == .zero {
            cameraPreviewOpenedForPreRoll = true
            cameraPreviewPinnedManually = false
            showCameraPreview(isAutoPreRoll: true)
            return
        }

        cameraPreviewRevealTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: revealDelay)
            guard let self,
                  !Task.isCancelled,
                  self.sessionGeneration == expectedSessionGen,
                  self.isShowing,
                  !self.isDismissing,
                  self.overlayContent.isPreRollActive,
                  !self.takeSession.isAwaitingOBSStart else { return }
            self.cameraPreviewRevealTask = nil
            self.cameraPreviewOpenedForPreRoll = true
            self.cameraPreviewPinnedManually = false
            self.showCameraPreview(isAutoPreRoll: true)
        }
    }

    func handlePreRollEndedForCameraPreview() {
        cameraPreviewRevealTask?.cancel()
        cameraPreviewRevealTask = nil
        if cameraPreviewOpenedForPreRoll
            && NotchSettings.shared.framingPreviewAutoHideAfterPreRoll
            && !cameraPreviewPinnedManually {
            hideCameraPreview(reason: .preRollFinished)
        }
    }

    func showCameraPreview(isAutoPreRoll: Bool) {
        guard isShowing,
              !isDismissing,
              let hostPanel = cameraHostPanel else { return }

        cameraPreviewRevealTask?.cancel()
        cameraPreviewRevealTask = nil

        if cameraPreviewPanel != nil {
            repositionCameraPreviewPanel()
            return
        }

        let settings = NotchSettings.shared
        let screen = hostPanel.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let fullScreenFrame = screen?.frame ?? visibleFrame

        let layout = CameraPreviewPanelLayoutPolicy.computeLayout(
            overlayMode: activeSessionOverlayMode,
            followCursorWhenUndocked: activeSessionFollowCursor,
            parentFrame: panel?.frame ?? hostPanel.frame,
            stopButtonFrame: stopButtonPanel?.frame,
            preferredSide: settings.framingPreviewDockSide,
            lastResolvedSide: lastResolvedCameraDockSide,
            sizePreset: settings.framingPreviewSizePreset,
            visibleFrame: visibleFrame,
            fullScreenFrame: fullScreenFrame
        )
        lastResolvedCameraDockSide = layout.resolvedSide

        // Match `showFloating`: only non-floating modes lock to dark appearance so Floating + Light
        // + Glass + Reduce Transparency falls back cleanly to a light opaque surface alongside the prompter.
        let usesDarkSurfaceOnly = activeSessionOverlayMode != .floating
        let isFollowCursor = activeSessionOverlayMode == .floating && activeSessionFollowCursor
        let drawerView = MacCameraPreviewDrawerView(
            coordinator: cameraCoordinator,
            settings: settings,
            usesDarkSurfaceOnly: usesDarkSurfaceOnly,
            usesGlassSurface: activeSessionOverlayMode == .floating && settings.floatingGlassEffect,
            showDockSideButton: !isFollowCursor,
            onClose: { [weak self] in
                self?.hideCameraPreview(reason: .userToggledOff)
            }
        )
        .preferredColorScheme(usesDarkSurfaceOnly ? .dark : settings.appAppearance.colorScheme)

        let hostingView = NSHostingView(rootView: drawerView)
        hostingView.appearance = usesDarkSurfaceOnly
            ? NSAppearance(named: .darkAqua)
            : settings.appAppearance.nsAppearance

        let previewPanel = PrompterPanel(
            contentRect: layout.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        previewPanel.appearance = hostingView.appearance
        previewPanel.isOpaque = false
        previewPanel.backgroundColor = .clear
        previewPanel.hasShadow = true
        previewPanel.level = .screenSaver
        previewPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        previewPanel.ignoresMouseEvents = false
        // Set sharingType BEFORE attaching or ordering front so zero frames ever leak to ScreenCaptureKit.
        previewPanel.sharingType = effectiveCameraPreviewSharingType
        previewPanel.contentView = hostingView

        cameraPreviewPanel = previewPanel
        overlayContent.isCameraPreviewVisible = true
        if !isAutoPreRoll {
            cameraPreviewOpenedForPreRoll = false
        }

        hostPanel.addChildWindow(previewPanel, ordered: .above)
        previewPanel.orderFrontRegardless()
        installCameraParentWindowObservers(on: hostPanel)
        installCameraOwnerStoppedHook()

        cameraCoordinator.start(
            owner: .prompterOverlay,
            preferredCameraUID: settings.selectedCameraUID
        )
    }

    func hideCameraPreview(
        reason: CameraPreviewTeardownReason,
        waitForTerminationDrain: Bool = false
    ) {
        cameraPreviewRevealTask?.cancel()
        cameraPreviewRevealTask = nil
        cameraPreviewOpenedForPreRoll = false
        cameraPreviewPinnedManually = false
        lastResolvedCameraDockSide = nil
        overlayContent.isCameraPreviewVisible = false

        removeCameraOwnerStoppedHook()
        removeCameraParentWindowObservers()

        if let previewPanel = cameraPreviewPanel {
            previewPanel.parent?.removeChildWindow(previewPanel)
            previewPanel.orderOut(nil)
            // Clear contentView synchronously so SwiftUI runs `dismantleNSView` immediately.
            previewPanel.contentView = nil
            cameraPreviewPanel = nil
        }

        if waitForTerminationDrain {
            cameraCoordinator.stopAll(reason: reason, waitForTerminationDrain: true)
        } else {
            cameraCoordinator.stop(owner: .prompterOverlay, reason: reason)
        }
    }

    func repositionCameraPreviewPanel(resetHysteresis: Bool = false) {
        guard let previewPanel = cameraPreviewPanel,
              let hostPanel = cameraHostPanel else { return }

        if resetHysteresis {
            lastResolvedCameraDockSide = nil
        }

        let settings = NotchSettings.shared
        let screen = hostPanel.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let fullScreenFrame = screen?.frame ?? visibleFrame

        let layout = CameraPreviewPanelLayoutPolicy.computeLayout(
            overlayMode: activeSessionOverlayMode,
            followCursorWhenUndocked: activeSessionFollowCursor,
            parentFrame: panel?.frame ?? hostPanel.frame,
            stopButtonFrame: stopButtonPanel?.frame,
            preferredSide: settings.framingPreviewDockSide,
            lastResolvedSide: lastResolvedCameraDockSide,
            sizePreset: settings.framingPreviewSizePreset,
            visibleFrame: visibleFrame,
            fullScreenFrame: fullScreenFrame
        )
        lastResolvedCameraDockSide = layout.resolvedSide
        let current = previewPanel.frame
        let changed = abs(current.origin.x - layout.frame.origin.x) > 0.5
            || abs(current.origin.y - layout.frame.origin.y) > 0.5
            || abs(current.size.width - layout.frame.size.width) > 0.5
            || abs(current.size.height - layout.frame.size.height) > 0.5
        if changed {
            previewPanel.setFrame(layout.frame, display: true, animate: false)
        }
    }

    func detachCameraPreviewPanelForScreenMove() -> NSPanel? {
        guard let previewPanel = cameraPreviewPanel else { return nil }
        previewPanel.parent?.removeChildWindow(previewPanel)
        return previewPanel
    }

    func reattachCameraPreviewPanelAfterScreenMove(_ detachedPanel: NSPanel?, on screen: NSScreen) {
        guard let previewPanel = detachedPanel,
              previewPanel === cameraPreviewPanel,
              let hostPanel = cameraHostPanel else { return }

        let settings = NotchSettings.shared
        let layout = CameraPreviewPanelLayoutPolicy.computeLayout(
            overlayMode: activeSessionOverlayMode,
            followCursorWhenUndocked: activeSessionFollowCursor,
            parentFrame: panel?.frame ?? hostPanel.frame,
            stopButtonFrame: stopButtonPanel?.frame,
            preferredSide: settings.framingPreviewDockSide,
            lastResolvedSide: nil,
            sizePreset: settings.framingPreviewSizePreset,
            visibleFrame: screen.visibleFrame,
            fullScreenFrame: screen.frame
        )
        lastResolvedCameraDockSide = layout.resolvedSide
        previewPanel.setFrame(layout.frame, display: true, animate: false)
        hostPanel.addChildWindow(previewPanel, ordered: .above)
    }

    func removeCameraParentWindowObservers() {
        for observer in cameraParentWindowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        cameraParentWindowObservers.removeAll()
    }

    func removeCameraOwnerStoppedHook() {
        if let token = cameraOwnerStoppedHookToken {
            cameraCoordinator.unregisterOwnerStoppedHook(token)
            cameraOwnerStoppedHookToken = nil
        }
    }

    private func installCameraOwnerStoppedHook() {
        removeCameraOwnerStoppedHook()
        cameraOwnerStoppedHookToken = cameraCoordinator.registerOwnerStoppedHook { [weak self] owner, reason in
            guard let self,
                  owner == .prompterOverlay,
                  self.cameraPreviewPanel != nil else { return }
            self.hideCameraPreview(reason: reason)
        }
    }

    private func installCameraParentWindowObservers(on hostPanel: NSPanel) {
        removeCameraParentWindowObservers()
        let center = NotificationCenter.default
        let moved = center.addObserver(
            forName: NSWindow.didMoveNotification,
            object: hostPanel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.repositionCameraPreviewPanel()
            }
        }
        let resized = center.addObserver(
            forName: NSWindow.didResizeNotification,
            object: hostPanel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.repositionCameraPreviewPanel()
            }
        }
        let screenChanged = center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.repositionCameraPreviewPanel(resetHysteresis: true)
            }
        }
        cameraParentWindowObservers = [moved, resized, screenChanged]
    }
}
