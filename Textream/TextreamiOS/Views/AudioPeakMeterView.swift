import CoreGraphics
import Foundation
import SwiftUI

/// Compact leaf HUD pill observing `AudioMeterStore` directly so 15 Hz meter
/// updates never trigger body invalidation on `PromptSessionView`.
struct AudioRigHUDChip: View {
    let meterStore: AudioMeterStore
    let activeInput: AudioInputDevice?
    let showsMicName: Bool
    let onTap: () -> Void

    private static let clipBadgeRed = Color(red: 220.0 / 255.0, green: 38.0 / 255.0, blue: 38.0 / 255.0)
    private static let greenZone = Color(red: 34.0 / 255.0, green: 197.0 / 255.0, blue: 94.0 / 255.0)
    private static let amberZone = Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)
    private static let redZone = Color(red: 239.0 / 255.0, green: 68.0 / 255.0, blue: 68.0 / 255.0)

    var body: some View {
        let snapshot = meterStore.snapshot
        let micName = activeInput?.name ?? "Microphone"
        let iconName = activeInput?.kind.systemImage ?? "mic.fill"

        Button(action: onTap) {
            HStack(spacing: 6) {
                Image(systemName: iconName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(activeInput?.isExternal == true ? Self.amberZone : .white.opacity(0.92))
                    .accessibilityHidden(true)

                if showsMicName {
                    Text(micName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.94))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 86, alignment: .leading)
                }

                PeakMeterCanvas(
                    rmsNormalized: snapshot.rmsNormalized,
                    peakHoldNormalized: snapshot.peakHoldNormalized,
                    greenColor: Self.greenZone,
                    amberColor: Self.amberZone,
                    redColor: Self.redZone
                )
                .frame(width: 48, height: 8)
                .accessibilityHidden(true)

                if snapshot.isClippingLatched {
                    Text("CLIP")
                        .font(.system(size: 9, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Self.clipBadgeRed, in: Capsule())
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 30)
            .background(.black.opacity(0.46), in: Capsule())
            .glassEffect(.regular.tint(.black.opacity(0.24)).interactive(), in: .capsule)
            .overlay {
                Capsule()
                    .stroke(
                        snapshot.isClippingLatched ? Self.clipBadgeRed.opacity(0.9) : .white.opacity(0.16),
                        lineWidth: 1
                    )
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone: \(micName)")
        .accessibilityValue(snapshot.accessibilityLevelBucket)
        .accessibilityHint(
            snapshot.isClippingLatched
                ? "Double tap to open audio rig settings and clear clipping indicator"
                : "Double tap to select microphone and view audio levels"
        )
        .accessibilityIdentifier("audioRigHUDChip")
    }
}

/// Full-width studio dBFS peak/RMS meter bar used inside `CameraRigSettingsPanel`.
struct StudioAudioPeakMeterBar: View {
    let meterStore: AudioMeterStore
    let onResetClip: () -> Void

    private static let clipBadgeRed = Color(red: 220.0 / 255.0, green: 38.0 / 255.0, blue: 38.0 / 255.0)
    private static let clipReadoutText = Color(red: 252.0 / 255.0, green: 165.0 / 255.0, blue: 165.0 / 255.0)
    private static let greenZone = Color(red: 34.0 / 255.0, green: 197.0 / 255.0, blue: 94.0 / 255.0)
    private static let amberZone = Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)
    private static let redZone = Color(red: 239.0 / 255.0, green: 68.0 / 255.0, blue: 68.0 / 255.0)

    var body: some View {
        let snapshot = meterStore.snapshot

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                // Coarsely bucket VoiceOver level so 15 Hz numeric dB updates never spam speech output.
                HStack(spacing: 8) {
                    Text("LIVE LEVEL")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white.opacity(0.74))

                    Spacer()

                    Text(formattedDecibels(snapshot.peakDecibels))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(snapshot.isClippingLatched ? Self.clipReadoutText : .white.opacity(0.92))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Live microphone level")
                .accessibilityValue(snapshot.accessibilityLevelBucket)

                if snapshot.isClippingLatched {
                    Button(action: onResetClip) {
                        Text("CLIP · Reset")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Self.clipBadgeRed, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reset audio clipping indicator")
                    .accessibilityIdentifier("resetAudioClipButton")
                }
            }

            PeakMeterCanvas(
                rmsNormalized: snapshot.rmsNormalized,
                peakHoldNormalized: snapshot.peakHoldNormalized,
                greenColor: Self.greenZone,
                amberColor: Self.amberZone,
                redColor: Self.redZone
            )
            .frame(height: 12)
            .accessibilityHidden(true)

            HStack {
                Text("-60")
                Spacer()
                Text("-24")
                Spacer()
                Text("-12")
                Spacer()
                Text("-6")
                Spacer()
                Text("0 dB")
            }
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.65))
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
    }

    private func formattedDecibels(_ db: Double) -> String {
        if db <= AudioMeterSample.floorDecibels + 0.5 {
            return "-∞ dB"
        }
        return String(format: "%.1f dB", db)
    }
}

private struct PeakMeterCanvas: View {
    let rmsNormalized: CGFloat
    let peakHoldNormalized: CGFloat
    let greenColor: Color
    let amberColor: Color
    let redColor: Color

    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            let cornerRadius = size.height * 0.5
            let trackPath = Path(roundedRect: rect, cornerRadius: cornerRadius)
            context.fill(trackPath, with: .color(.white.opacity(0.14)))

            let clampedRMS = min(1.0, max(0.0, rmsNormalized))
            if clampedRMS > 0.005 {
                let fillWidth = max(size.height * 0.5, size.width * clampedRMS)
                let fillRect = CGRect(x: 0, y: 0, width: fillWidth, height: size.height)
                // -60..0 dBFS scale: green up to -12 dB (0.80), amber -12..-3 dB (0.95), red > -3 dB.
                let gradient = Gradient(stops: [
                    .init(color: greenColor, location: 0.0),
                    .init(color: greenColor, location: 0.78),
                    .init(color: amberColor, location: 0.84),
                    .init(color: amberColor, location: 0.93),
                    .init(color: redColor, location: 0.96),
                    .init(color: redColor, location: 1.0)
                ])
                context.clip(to: trackPath)
                context.fill(
                    Path(fillRect),
                    with: .linearGradient(
                        gradient,
                        startPoint: .zero,
                        endPoint: CGPoint(x: size.width, y: 0)
                    )
                )
            }

            let clampedPeak = min(1.0, max(0.0, peakHoldNormalized))
            if clampedPeak > 0.02 {
                let tickX = min(size.width - 2.0, max(1.0, size.width * clampedPeak))
                let tickRect = CGRect(x: tickX, y: 0.5, width: 2.0, height: max(1.0, size.height - 1.0))
                context.fill(Path(tickRect), with: .color(.white.opacity(0.95)))
            }
        }
    }
}
