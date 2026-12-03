//
//  PrompterErrorBannerView.swift
//  Dante for Creators
//
//  Readable, non-truncated prompter error banner shared by Notch and Floating
//  overlays (`#146` D5, UX-1, PERF-5) plus leaf-isolated 20 Hz waveform view.
//

import SwiftUI

struct PrompterErrorBannerView: View {
    let headline: String
    let message: String
    let showOpenSettings: Bool
    let availableWidth: CGFloat
    let palette: DantePalette
    let onOpenSettings: () -> Void
    let onContinueInClassic: () -> Void

    private var isCompactWidth: Bool {
        availableWidth < 340
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.statusDanger)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    Text(headline)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if isCompactWidth {
                VStack(alignment: .leading, spacing: 6) {
                    actionButtons
                }
            } else {
                HStack(spacing: 8) {
                    actionButtons
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.elevatedSurface.opacity(0.96), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.statusDanger.opacity(0.45), lineWidth: 1)
        )
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("macPrompterErrorBanner")
    }

    @ViewBuilder
    private var actionButtons: some View {
        if showOpenSettings {
            Button {
                onOpenSettings()
            } label: {
                Text("Open Settings")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: isCompactWidth ? .infinity : nil)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("macPrompterErrorOpenSettingsButton")
        }

        Button {
            onContinueInClassic()
        } label: {
            Text("Continue in Classic")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
                .frame(maxWidth: isCompactWidth ? .infinity : nil)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.borderStrong, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("macPrompterErrorClassicFallbackButton")
    }
}

/// Leaf subview isolating 20 Hz `speechRecognizer.audioLevels` observation so waveform
/// animation never invalidates `WordFlowLayout` or `SpeechScrollView` (`#146` PERF-5).
struct OverlayWaveformLeaf: View {
    let speechRecognizer: SpeechRecognizer
    let progress: Double
    let activeColor: Color
    let inactiveColor: Color
    let maxBars: Int

    var body: some View {
        AudioWaveformProgressView(
            levels: speechRecognizer.audioLevels,
            progress: progress,
            activeColor: activeColor,
            inactiveColor: inactiveColor,
            maxBars: maxBars
        )
    }
}
