import CoreGraphics
import Foundation
import SwiftUI

/// Non-interactive amber camera focus/exposure reticle projecting
/// `FocusExposureState.normalizedDevicePoint` through `CameraPreviewCoordinateBridge`.
struct FocusReticleOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let state: FocusExposureState
    let coordinateBridge: CameraPreviewCoordinateBridge
    var topChromeClearance: CGFloat = 0
    @State private var isReticleVisible = false
    @State private var reticleScale: CGFloat = 1.0
    @State private var fadeTask: Task<Void, Never>?

    nonisolated static let topFlipThresholdY: CGFloat = 88

    nonisolated static func placesLockBadgeBelowReticle(
        reticleCenterY: CGFloat,
        topClearance: CGFloat = 0
    ) -> Bool {
        reticleCenterY < max(topFlipThresholdY, topClearance + 68)
    }

    private static let amberFill = Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)

    var body: some View {
        GeometryReader { geometry in
            // Observe geometryRevision so reticle re-projects cleanly across rotation/fold/gravity.
            let _ = coordinateBridge.geometryRevision
            let centerPoint = resolvedReticlePoint(in: geometry.size)

            if let centerPoint, (state.isLocked || isReticleVisible) {
                let placeBelow = Self.placesLockBadgeBelowReticle(
                    reticleCenterY: centerPoint.y,
                    topClearance: topChromeClearance
                )
                ZStack {
                    reticleSquare
                        .scaleEffect(reticleScale)
                        .position(centerPoint)

                    if state.isLocked {
                        lockBadge
                            .position(
                                x: min(max(64, centerPoint.x), max(64, geometry.size.width - 64)),
                                y: placeBelow ? centerPoint.y + 52 : centerPoint.y - 52
                            )
                    } else if abs(state.exposureBiasEV) > 0.05 {
                        evBadge(ev: state.exposureBiasEV)
                            .position(
                                x: min(max(52, centerPoint.x), max(52, geometry.size.width - 52)),
                                y: placeBelow ? centerPoint.y + 52 : centerPoint.y - 52
                            )
                    }
                }
                .opacity(state.isLocked ? 1.0 : (isReticleVisible ? 0.92 : 0))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: state.reticleRevision, initial: true) { _, revision in
            guard revision > 0,
                  state.normalizedDevicePoint != nil || state.previewNormalizedPoint != nil else {
                isReticleVisible = false
                return
            }
            triggerReticleAppearance()
        }
        .onChange(of: state.isLocked) { _, locked in
            if locked {
                fadeTask?.cancel()
                isReticleVisible = true
            } else if state.normalizedDevicePoint == nil {
                isReticleVisible = false
            }
        }
        .onDisappear {
            fadeTask?.cancel()
            fadeTask = nil
        }
    }

    private func resolvedReticlePoint(in size: CGSize) -> CGPoint? {
        if let devicePoint = state.normalizedDevicePoint,
           let projected = coordinateBridge.layerPoint(forDevicePoint: devicePoint) {
            return projected
        }
        #if DEBUG
        if let previewPoint = state.previewNormalizedPoint,
           size.width > 0, size.height > 0 {
            return CGPoint(x: previewPoint.x * size.width, y: previewPoint.y * size.height)
        }
        #endif
        return nil
    }

    private var reticleSquare: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Self.amberFill, lineWidth: state.isLocked ? 2.0 : 1.5)
                .frame(width: 72, height: 72)
                .shadow(color: .black.opacity(0.55), radius: 3)

            // Subtle inner cardinal ticks matching pro cinema camera reticles
            Path { path in
                let half: CGFloat = 36
                let tick: CGFloat = 6
                // Top
                path.move(to: CGPoint(x: half, y: 0))
                path.addLine(to: CGPoint(x: half, y: tick))
                // Bottom
                path.move(to: CGPoint(x: half, y: 72))
                path.addLine(to: CGPoint(x: half, y: 72 - tick))
                // Left
                path.move(to: CGPoint(x: 0, y: half))
                path.addLine(to: CGPoint(x: tick, y: half))
                // Right
                path.move(to: CGPoint(x: 72, y: half))
                path.addLine(to: CGPoint(x: 72 - tick, y: half))
            }
            .stroke(Self.amberFill, lineWidth: 1.5)
            .frame(width: 72, height: 72)
        }
    }

    private var lockBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "lock.fill")
                .font(.system(size: 9, weight: .bold))
            Text("AE/AF LOCK")
                .font(.system(size: 10, weight: .bold, design: .rounded))
        }
        .foregroundStyle(.black)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Self.amberFill, in: Capsule())
        .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
    }

    private func evBadge(ev: Float) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "sun.max.fill")
                .font(.system(size: 9, weight: .bold))
            Text(String(format: "%+.1f EV", ev))
                .font(.system(size: 10, weight: .bold).monospacedDigit())
        }
        .foregroundStyle(.black)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Self.amberFill, in: Capsule())
        .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
    }

    private func triggerReticleAppearance() {
        fadeTask?.cancel()
        isReticleVisible = true
        if reduceMotion {
            reticleScale = 1.0
        } else {
            reticleScale = 1.24
            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                reticleScale = 1.0
            }
        }
        guard !state.isLocked else { return }
        fadeTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2200))
            guard !Task.isCancelled, !state.isLocked else { return }
            if reduceMotion {
                isReticleVisible = false
            } else {
                withAnimation(.easeOut(duration: 0.3)) {
                    isReticleVisible = false
                }
            }
        }
    }
}
