//
//  TableReadTransportBar.swift
//  Dante for Creators
//
//  Shared cross-platform transport bar for Table Read (`#45`, `UX-1`, `UX-3`, `UX-6`, `PERF-2`):
//  - `.compact`: single-row Write dock (`38pt` macOS / `44pt` iOS), WPM/Voice popover,
//    in-place `"Paused after edit · Re-read from Here"` swap, and keyboard-focused slim pill on iOS.
//  - `.studio`: full Rehearse controls with WPM stepper, presets, and voice picker.
//  - Isolates 30 Hz `tableRead.clock` reads strictly inside `TableReadScrubberLeaf` so parent
//    views never redraw at 30 Hz.
//

import DanteSynthesisKit
import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct TableReadTransportBar: View {
    enum Style {
        case compact
        case studio
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let tableRead: TableReadController
    let style: Style
    let localeIdentifier: String
    @Binding var preferredProvider: String
    @Binding var selectedKokoroVoiceID: String
    @Binding var selectedAppleVoiceID: String
    var isKeyboardFocused: Bool = false
    var canStart: Bool = true
    var primaryButtonAccessibilityID: String? = nil
    var onStartRequested: () -> Void
    var onRereadFromHere: () -> Void
    var onVoiceChanged: (() -> Void)? = nil

    @State private var showCompactPopover: Bool = false

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }
    private var lifecycle: TableReadLifecycleState { tableRead.lifecycle }

    var body: some View {
        Group {
            if style == .compact && isKeyboardFocused {
                slimKeyboardPill
            } else if lifecycle.isEditPaused || lifecycle.isExternalReloadStale {
                editRecoveryBanner
            } else if style == .compact {
                compactDockRow
            } else {
                studioTransportPanel
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Table Read Controls")
    }

    // MARK: - Compact Write Dock (`38pt+` macOS / `44pt+` iOS)

    private var compactDockRow: some View {
        Group {
            if let error = lifecycle.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.statusDanger)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    stopButton(compact: true)
                }
            } else if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        playPauseButton(compact: true)
                        stopButton(compact: true)
                        Spacer(minLength: 4)
                        compactPaceAndVoiceButton
                    }
                    compactCenterContent
                }
                .padding(.vertical, 6)
            } else {
                HStack(spacing: 8) {
                    playPauseButton(compact: true)
                    stopButton(compact: true)
                    compactCenterContent
                    compactPaceAndVoiceButton
                }
            }
        }
        .padding(.horizontal, 10)
        #if os(macOS)
        .frame(minHeight: 38)
        #else
        .frame(minHeight: 44)
        .padding(.vertical, 2)
        #endif
        .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                    lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                )
        )
        .accessibilityIdentifier("tableReadCompactDock")
    }

    @ViewBuilder
    private var compactCenterContent: some View {
        if lifecycle.isSynthesizing && !lifecycle.isPlaying {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(lifecycle.statusMessage ?? "Preparing…")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            TableReadScrubberLeaf(
                tableRead: tableRead,
                compact: true
            )
        }
    }

    private var compactPaceAndVoiceButton: some View {
        Button {
            showCompactPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                Text("\(lifecycle.targetWPM) WPM")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.accentText)
                Image(systemName: "slider.horizontal.3")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
            }
            .padding(.horizontal, 8)
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            #else
            .padding(.vertical, 5)
            #endif
            .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Pace and Voice")
        .accessibilityValue("\(lifecycle.targetWPM) words per minute, \(lifecycle.activeVoiceLabel)")
        .popover(isPresented: $showCompactPopover) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Table Read Pace & Voice")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                wpmStepperControls
                SynthesisVoicePickerMenu(
                    localeIdentifier: localeIdentifier,
                    preferredProvider: $preferredProvider,
                    selectedKokoroVoiceID: $selectedKokoroVoiceID,
                    selectedAppleVoiceID: $selectedAppleVoiceID,
                    compact: false,
                    onSelectionChanged: onVoiceChanged
                )
            }
            .padding(14)
            .frame(minWidth: 250)
        }
    }

    private var slimKeyboardPill: some View {
        let synthesizing = lifecycle.isSynthesizing && !lifecycle.isPlaying
        let needsReread = !synthesizing && (lifecycle.isEditPaused || lifecycle.isExternalReloadStale)
        let statusIcon: String = {
            if lifecycle.isPlaying { return "speaker.wave.2.fill" }
            if synthesizing { return "waveform" }
            if needsReread { return "arrow.triangle.2.circlepath" }
            return "pause.circle.fill"
        }()
        let statusTitle: String = {
            if lifecycle.isPlaying { return "Table Read Playing" }
            if synthesizing { return "Preparing Table Read…" }
            if lifecycle.isExternalReloadStale { return "Script updated" }
            if lifecycle.isEditPaused { return "Paused after edit" }
            return "Table Read Paused"
        }()
        let actionTitle: String = {
            if lifecycle.isPlaying { return "Pause" }
            if synthesizing { return "Cancel" }
            if needsReread { return "Re-read" }
            return "Resume"
        }()
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: statusIcon)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                        Text(statusTitle)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        slimKeyboardPrimaryAction(title: actionTitle, needsReread: needsReread, isSynthesizing: synthesizing)
                        stopButton(compact: true)
                    }
                }
                .padding(.vertical, 6)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: statusIcon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accentText)
                    Text(statusTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    slimKeyboardPrimaryAction(title: actionTitle, needsReread: needsReread, isSynthesizing: synthesizing)
                    stopButton(compact: true)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(palette.elevatedSurface, in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                palette.borderStrong,
                lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
            )
        )
        .accessibilityIdentifier("tableReadKeyboardPill")
    }

    private func slimKeyboardPrimaryAction(title: String, needsReread: Bool, isSynthesizing: Bool) -> some View {
        Button {
            if lifecycle.isPlaying {
                tableRead.togglePlayPause()
                Self.postVoiceOverAfterHalt("Paused Table Read")
            } else if isSynthesizing {
                tableRead.stop()
                Self.postVoiceOverAfterHalt("Stopped Table Read")
            } else if needsReread {
                onRereadFromHere()
            } else {
                tableRead.togglePlayPause()
            }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.accentText)
                .padding(.horizontal, 8)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(needsReread && !canStart)
    }

    private var editRecoveryBanner: some View {
        let title = lifecycle.isExternalReloadStale ? "Script updated" : "Paused after edit"
        let rereadButton = Button {
            onRereadFromHere()
        } label: {
            Text("Re-read from Here")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.accentText)
                .padding(.horizontal, 10)
                #if os(iOS)
                .frame(minHeight: 44)
                #else
                .padding(.vertical, 5)
                #endif
                .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canStart)
        .opacity(canStart ? 1 : 0.45)
        .accessibilityIdentifier("tableReadRereadFromHereButton")

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                        Text(title)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        rereadButton
                        stopButton(compact: true)
                    }
                }
                .padding(.vertical, 6)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accentText)
                    Text(title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    rereadButton
                    stopButton(compact: true)
                }
            }
        }
        .padding(.horizontal, 10)
        #if os(macOS)
        .frame(minHeight: 38)
        #else
        .frame(minHeight: 44)
        #endif
        .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: colorSchemeContrast == .increased ? 1.5 : 1)
        )
    }

    // MARK: - Studio Rehearse Transport

    private var studioTransportPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        playPauseButton(compact: false)
                        stopButton(compact: false)
                    }
                    wpmStepperControls
                    SynthesisVoicePickerMenu(
                        localeIdentifier: localeIdentifier,
                        preferredProvider: $preferredProvider,
                        selectedKokoroVoiceID: $selectedKokoroVoiceID,
                        selectedAppleVoiceID: $selectedAppleVoiceID,
                        compact: false,
                        onSelectionChanged: onVoiceChanged
                    )
                }
            } else {
                // Single-row on macOS/iPad; clean 2-row reflow on narrow iPhone portrait (`B6`)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        playPauseButton(compact: false)
                        stopButton(compact: false)
                        Spacer(minLength: 4)
                        wpmStepperControls
                        SynthesisVoicePickerMenu(
                            localeIdentifier: localeIdentifier,
                            preferredProvider: $preferredProvider,
                            selectedKokoroVoiceID: $selectedKokoroVoiceID,
                            selectedAppleVoiceID: $selectedAppleVoiceID,
                            compact: true,
                            onSelectionChanged: onVoiceChanged
                        )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            playPauseButton(compact: false)
                            stopButton(compact: false)
                            Spacer(minLength: 4)
                            SynthesisVoicePickerMenu(
                                localeIdentifier: localeIdentifier,
                                preferredProvider: $preferredProvider,
                                selectedKokoroVoiceID: $selectedKokoroVoiceID,
                                selectedAppleVoiceID: $selectedAppleVoiceID,
                                compact: true,
                                onSelectionChanged: onVoiceChanged
                            )
                        }
                        wpmStepperControls
                    }
                }
            }

            if let error = lifecycle.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(palette.statusDanger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if lifecycle.isSynthesizing && !lifecycle.isPlaying {
                HStack(spacing: 8) {
                    ProgressView(value: lifecycle.synthesisProgress)
                        .tint(palette.accentText)
                    Text(lifecycle.statusMessage ?? "Preparing offline voice…")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
            } else {
                TableReadScrubberLeaf(
                    tableRead: tableRead,
                    compact: false
                )
            }
        }
        .padding(12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                    lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                )
        )
        .accessibilityIdentifier("tableReadStudioTransport")
    }

    private var wpmStepperControls: some View {
        HStack(spacing: 4) {
            Button {
                tableRead.adjustLiveTargetWPM(lifecycle.targetWPM - 10)
            } label: {
                Image(systemName: "minus")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.textPrimary)
                    #if os(iOS)
                    .frame(width: 44, height: 44)
                    #else
                    .frame(width: 24, height: 24)
                    #endif
                    .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(lifecycle.targetWPM <= SpeechRateCalibration.minTargetWPM)
            .accessibilityLabel("Decrease Table Read pace")

            Menu {
                ForEach([120, 140, 150, 165, 180, 210], id: \.self) { preset in
                    Button("\(preset) WPM") {
                        tableRead.adjustLiveTargetWPM(preset)
                    }
                }
            } label: {
                Text("\(lifecycle.targetWPM) WPM")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.accentText)
                    .padding(.horizontal, 6)
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #else
                    .padding(.vertical, 4)
                    #endif
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .accessibilityLabel("Target Words Per Minute")
            .accessibilityValue("\(lifecycle.targetWPM) words per minute")

            Button {
                tableRead.adjustLiveTargetWPM(lifecycle.targetWPM + 10)
            } label: {
                Image(systemName: "plus")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.textPrimary)
                    #if os(iOS)
                    .frame(width: 44, height: 44)
                    #else
                    .frame(width: 24, height: 24)
                    #endif
                    .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(lifecycle.targetWPM >= SpeechRateCalibration.maxTargetWPM)
            .accessibilityLabel("Increase Table Read pace")
        }
    }

    @ViewBuilder
    private func playPauseButton(compact: Bool) -> some View {
        let isPlaying = lifecycle.isPlaying
        let isPaused = lifecycle.isPaused
        let isBusy = lifecycle.isSynthesizing && !isPlaying
        let labelTitle: String = isPlaying ? "Pause" : (isPaused ? "Resume" : "Table Read")
        let iconName: String = isPlaying ? "pause.fill" : "play.fill"
        let disabled = (!isPlaying && !isPaused && !canStart) || isBusy

        let btn = Button {
            if isPlaying {
                tableRead.togglePlayPause()
                Self.postVoiceOverAfterHalt("Paused Table Read")
            } else if isPaused {
                // Never post VoiceOver announcement on Play/Resume so VoiceOver does not talk over narration (`UX-1`)
                tableRead.togglePlayPause()
            } else {
                onStartRequested()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: iconName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accentText)
                if !compact {
                    Text(labelTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, compact ? 8 : 12)
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            #else
            .frame(minWidth: compact ? 28 : 88, minHeight: 28)
            #endif
            .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.accentText.opacity(colorSchemeContrast == .increased ? 0.8 : 0.35), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .accessibilityLabel(labelTitle)

        if let id = primaryButtonAccessibilityID {
            btn.accessibilityIdentifier(id)
        } else {
            btn.accessibilityIdentifier("tableReadPlayPauseButton")
        }
    }

    private func stopButton(compact: Bool) -> some View {
        let canStop = lifecycle.isSessionVisible
        return Button {
            tableRead.stop()
            Self.postVoiceOverAfterHalt("Stopped Table Read")
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "stop.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(canStop ? palette.statusDanger : palette.textTertiary)
                if !compact {
                    Text("Stop")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(canStop ? palette.textPrimary : palette.textTertiary)
                }
            }
            .padding(.horizontal, compact ? 8 : 10)
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            #else
            .frame(minWidth: compact ? 28 : 56, minHeight: 28)
            #endif
            .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canStop)
        .opacity(canStop ? 1 : 0.45)
        .accessibilityLabel("Stop Table Read")
        .accessibilityIdentifier("tableReadStopButton")
    }

    static func postVoiceOverAfterHalt(_ message: String) {
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: message)
        #elseif os(macOS)
        guard let element: Any = NSApp?.mainWindow ?? NSApp else { return }
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
        #endif
    }
}

// MARK: - Isolated 30 Hz Leaf Scrubber (`PERF-2`, `MNT-4`, `UX-1`)

private struct TableReadScrubberLeaf: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let tableRead: TableReadController
    let compact: Bool

    @State private var isDragging: Bool = false
    @State private var dragSeconds: Double = 0

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }
    private var clock: TableReadPlaybackClock { tableRead.clock }
    private var lifecycle: TableReadLifecycleState { tableRead.lifecycle }

    private var totalDuration: Double {
        max(0.01, max(lifecycle.totalSeconds, lifecycle.bufferedSeconds))
    }

    private var maxSeekableSeconds: Double {
        lifecycle.isStreaming ? lifecycle.bufferedSeconds : lifecycle.totalSeconds
    }

    private var displayedSeconds: Double {
        isDragging ? dragSeconds : clock.currentSeconds
    }

    var body: some View {
        let isHighContrast = colorSchemeContrast == .increased
        let unfilledTrackColor = palette.textTertiary.opacity(isHighContrast ? 0.55 : 0.35)
        let bufferedTrackColor = palette.textSecondary.opacity(isHighContrast ? 0.78 : 0.52)

        HStack(spacing: 8) {
            Text(Self.formatTime(displayedSeconds))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .frame(minWidth: 34, alignment: .trailing)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let progressFrac = min(1, max(0, displayedSeconds / totalDuration))
                let bufferedFrac = min(1, max(0, lifecycle.bufferedSeconds / totalDuration))

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(unfilledTrackColor)
                        .frame(height: isHighContrast ? 6 : 5)
                    Capsule()
                        .fill(bufferedTrackColor)
                        .frame(width: width * bufferedFrac, height: isHighContrast ? 6 : 5)
                    Capsule()
                        .fill(palette.accentText)
                        .frame(width: width * progressFrac, height: isHighContrast ? 6 : 5)
                    Circle()
                        .fill(palette.accentText)
                        .frame(width: compact ? 11 : 13, height: compact ? 11 : 13)
                        .offset(x: max(0, min(width - (compact ? 11 : 13), width * progressFrac - (compact ? 5.5 : 6.5))))
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !isDragging {
                                isDragging = true
                                tableRead.beginScrub()
                            }
                            let frac = min(1, max(0, value.location.x / width))
                            let sec = min(maxSeekableSeconds, frac * totalDuration)
                            dragSeconds = sec
                            tableRead.updateScrub(toSeconds: sec)
                        }
                        .onEnded { value in
                            let frac = min(1, max(0, value.location.x / width))
                            let sec = min(maxSeekableSeconds, frac * totalDuration)
                            isDragging = false
                            tableRead.commitScrub(toSeconds: sec)
                        }
                )
            }
            .environment(\.layoutDirection, .leftToRight)
            #if os(iOS)
            .frame(minHeight: 44)
            #else
            .frame(height: 24)
            #endif
            .accessibilityElement()
            .accessibilityLabel("Table Read Timeline")
            .accessibilityValue("\(Self.formatTime(displayedSeconds)) of \(Self.formatTime(lifecycle.totalSeconds))")
            .accessibilityAdjustableAction { direction in
                let delta: Double = direction == .increment ? 5.0 : -5.0
                let target = max(0, min(maxSeekableSeconds, clock.currentSeconds + delta))
                tableRead.seek(toSeconds: target)
            }
            .accessibilityIdentifier("tableReadTimelineScrubber")

            Text(Self.formatTime(lifecycle.totalSeconds))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(palette.textTertiary)
                .lineLimit(1)
                .frame(minWidth: 34, alignment: .leading)
        }
        .animation(reduceMotion ? nil : .linear(duration: 0.05), value: isDragging)
    }

    private static func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
