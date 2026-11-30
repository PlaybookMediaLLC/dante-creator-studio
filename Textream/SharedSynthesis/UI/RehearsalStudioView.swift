//
//  RehearsalStudioView.swift
//  Dante for Creators
//
//  Accessible cross-platform (macOS + iOS) Rehearsal Studio sheet (`#98`, `#101b`):
//  - Zero-camera-friction practice workflow with mode selector, voice/rate controls,
//    illustrative-reference disclosure, neutral `Recognized Script Match (X%)`,
//    one-tap "Mark spoken & add ASR alias (`#39`)", non-causal `Pace Shift / Slower Segment`,
//    opt-in `#54` telemetry (default OFF), and "Start Production Shoot" handoff.
//  - Minimum 44x44pt touch targets, Dynamic Type, `accessibilityReduceMotion`,
//    and VoiceOver-safe turn transitions.
//

import DanteSynthesisKit
import SwiftUI

struct RehearsalStudioView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let scriptID: UUID
    let scriptTitle: String
    let pages: [String]
    let targetWPM: Int
    let dictionary: PronunciationDictionary
    let onAddPronunciationAlias: ((PronunciationEntry) -> Void)?
    let onStartProductionShoot: ((RehearsalProductionHandoff) -> Void)?

    @State private var coordinator = RehearsalCoordinator()
    @State private var selectedMode: RehearsalPracticeMode = .sentenceShadowing
    @State private var simulatedHumanTranscript: String = ""
    @State private var isTranscriptFieldFocused: Bool = false

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }
    private var canLaunch: Bool { RehearsalCoordinator.canLaunchRehearsal(pages: pages) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerBanner

                    if !canLaunch {
                        emptyStateCard
                    } else {
                        controlsCard
                        activePassageCard
                        if let metrics = coordinator.currentMetrics {
                            reviewMetricsCard(metrics)
                        }
                    }
                }
                .padding(20)
            }
            .background(palette.canvasBackground)
            .navigationTitle("Rehearsal Studio")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        coordinator.finishSession()
                        dismiss()
                    }
                }
                if let onStartProductionShoot {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Start Production Shoot") {
                            let handoff = coordinator.makeProductionShootHandoff()
                            dismiss()
                            onStartProductionShoot(handoff)
                        }
                        .accessibilityHint("Exits rehearsal and opens the live teleprompter at your target pace.")
                    }
                }
            }
            .onDisappear {
                coordinator.finishSession()
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 540)
        #endif
    }

    private var headerBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(scriptTitle)
                .font(.headline)
                .foregroundStyle(palette.textPrimary)
            Text(RehearsalTurnMetrics.referenceFramingNotice)
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let status = coordinator.statusBanner {
                Text(status)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.accent)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var emptyStateCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Script needs spoken lines or timed cues", systemImage: "text.badge.plus")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
            Text("Add at least one spoken line or a timed stage cue like [pause 3s] in the editor before starting a rehearsal.")
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var controlsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Practice Mode", selection: $selectedMode) {
                ForEach(RehearsalPracticeMode.allCases) { mode in
                    Text(mode.displayLabel).tag(mode)
                }
            }
            .pickerStyle(.menu)

            HStack(spacing: 12) {
                Text("Reference Speed: \(String(format: "%.2fx", coordinator.speakingRate))")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                Slider(value: $coordinator.speakingRate, in: 0.75...1.25, step: 0.05)
                    .accessibilityLabel("Reference playback speed")
            }

            Toggle("Opt-in Acoustic Cadence Telemetry (Dynamic Range & Steady-Cadence Span)", isOn: $coordinator.telemetryOptInEnabled)
                .font(.caption)
                .foregroundStyle(palette.textSecondary)

            HStack(spacing: 10) {
                Button {
                    _ = coordinator.startSession(
                        scriptID: scriptID,
                        scriptTitle: scriptTitle,
                        pages: pages,
                        mode: selectedMode,
                        dictionary: dictionary,
                        targetWPM: targetWPM
                    )
                } label: {
                    Label(coordinator.state.isActiveSession ? "Restart Passage" : "Start Rehearsal", systemImage: "play.fill")
                        .frame(minHeight: 44)
                        .padding(.horizontal, 14)
                }
                .buttonStyle(.borderedProminent)

                if coordinator.state.isActiveSession {
                    Button {
                        coordinator.nextPassage()
                    } label: {
                        Label("Next Passage", systemImage: "forward.fill")
                            .frame(minHeight: 44)
                            .padding(.horizontal, 12)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var activePassageCard: some View {
        if let passage = coordinator.currentPassage {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Passage \(coordinator.currentPassageIndex + 1) of \(coordinator.passages.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                    Spacer()
                    Text(stateBadgeLabel)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(palette.accentSubtle, in: Capsule())
                        .foregroundStyle(palette.accent)
                }

                Text(passage.rawText)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                if case .stageCueOnly(let cueLabel, let remaining) = coordinator.state {
                    Text("Stage cue hold: \(cueLabel) · \(String(format: "%.1fs", remaining)) remaining")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(palette.accent)
                }

                if coordinator.state == .awaitingHuman || coordinator.state == .referencePlaying {
                    Button {
                        Task {
                            if coordinator.state == .referencePlaying {
                                coordinator.handleReferencePlaybackCompletedAndDrained()
                            }
                            await coordinator.beginHumanTurn()
                        }
                    } label: {
                        Label("Take Your Turn", systemImage: "mic.fill")
                            .frame(minHeight: 44)
                            .padding(.horizontal, 14)
                    }
                    .buttonStyle(.bordered)
                } else if coordinator.state == .listening {
                    Button {
                        coordinator.completeHumanTurn(recognizedTranscript: simulatedHumanTranscript)
                    } label: {
                        Label("Finish Turn & Review", systemImage: "checkmark.circle.fill")
                            .frame(minHeight: 44)
                            .padding(.horizontal, 14)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(14)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
        }
    }

    private func reviewMetricsCard(_ metrics: RehearsalTurnMetrics) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Turn Review")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            HStack(spacing: 16) {
                VStack(alignment: .leading) {
                    Text(metrics.recognizedMatchLabel)
                        .font(.caption.weight(.semibold))
                    Text("\(metrics.observedWPM) WPM (target \(metrics.targetWPM) WPM)")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                Spacer()
                Button("Repeat Turn") {
                    coordinator.repeatHumanTurn()
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
            }

            if let telemetry = metrics.optInTelemetry {
                VStack(alignment: .leading, spacing: 4) {
                    Text(telemetry.dynamicRangeLabel).font(.caption)
                    Text(telemetry.steadyCadenceLabel).font(.caption)
                }
                .foregroundStyle(palette.textSecondary)
            }

            if !metrics.paceShifts.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(metrics.paceShifts) { shift in
                        Text(shift.label)
                            .font(.caption.weight(.semibold))
                        Text(shift.nonCausalityDisclaimer)
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                    }
                }
            }

            if !metrics.unmatchedWords.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Unmatched words (ASR may mishear specialized terms or accents):")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                    ForEach(metrics.unmatchedWords.prefix(8)) { word in
                        HStack {
                            Text(word.text)
                                .font(.caption.weight(.medium))
                            if word.likelyASRMiss {
                                Text("Likely ASR miss")
                                    .font(.caption2)
                                    .foregroundStyle(palette.textSecondary)
                            }
                            Spacer()
                            if !word.markedSpokenByUser {
                                Button("Mark spoken & add ASR alias") {
                                    if let entry = coordinator.markUnmatchedWordSpoken(wordID: word.id) {
                                        onAddPronunciationAlias?(entry)
                                    }
                                }
                                .font(.caption)
                                .buttonStyle(.bordered)
                                .frame(minHeight: 44)
                            } else {
                                Text("Marked spoken")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var stateBadgeLabel: String {
        switch coordinator.state {
        case .idle:              return "Ready"
        case .generating:        return "Synthesizing"
        case .stageCueOnly:      return "Stage Cue Hold"
        case .referencePlaying:  return "Reference Playback"
        case .awaitingHuman:     return "Your Turn"
        case .listening:         return "Listening"
        case .analyzing:         return "Analyzing"
        case .review:            return "Review"
        case .cancelled:         return "Cancelled"
        }
    }
}
