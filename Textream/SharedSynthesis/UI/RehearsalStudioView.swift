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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let scriptID: UUID
    let scriptTitle: String
    let pages: [String]
    let targetWPM: Int
    let dictionary: PronunciationDictionary
    let onAddPronunciationAlias: ((PronunciationEntry) -> Void)?
    let onStartProductionShoot: ((RehearsalProductionHandoff) -> Void)?

    @State private var coordinator = RehearsalCoordinator()
    @State private var selectedMode: RehearsalPracticeMode = .sentenceShadowing
    @State private var turnTranscriptInput: String = ""
    @State private var aliasDrafts: [String: String] = [:]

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
            .onAppear {
                coordinator.configureContext(
                    scriptID: scriptID,
                    scriptTitle: scriptTitle,
                    targetWPM: targetWPM,
                    dictionary: dictionary
                )
            }
            .onChange(of: dictionary) { _, updated in
                coordinator.updateDictionary(updated)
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
                Label(status, systemImage: "info.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.accent)
                    .fixedSize(horizontal: false, vertical: true)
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
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var controlsCard: some View {
        let rateText = String(format: "%.2fx", coordinator.speakingRate)
        return VStack(alignment: .leading, spacing: 12) {
            Picker("Practice Mode", selection: $selectedMode) {
                ForEach(RehearsalPracticeMode.allCases) { mode in
                    Text(mode.displayLabel).tag(mode)
                }
            }
            .pickerStyle(.menu)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Text("Reference Speed: \(rateText)")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                    Slider(value: $coordinator.speakingRate, in: 0.75...1.25, step: 0.05)
                        .accessibilityLabel("Reference playback speed")
                        .accessibilityValue(rateText)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Reference Speed: \(rateText)")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                    Slider(value: $coordinator.speakingRate, in: 0.75...1.25, step: 0.05)
                        .accessibilityLabel("Reference playback speed")
                        .accessibilityValue(rateText)
                }
            }

            Toggle("Opt-in Acoustic Cadence Telemetry (Dynamic Range & Steady-Cadence Span)", isOn: $coordinator.telemetryOptInEnabled)
                .font(.caption)
                .foregroundStyle(palette.textSecondary)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    startRestartButton
                    if coordinator.state.isActiveSession {
                        nextPassageButton
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    startRestartButton
                    if coordinator.state.isActiveSession {
                        nextPassageButton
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

    private var startRestartButton: some View {
        Button {
            turnTranscriptInput = ""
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
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 14)
        }
        .buttonStyle(.borderedProminent)
    }

    private var nextPassageButton: some View {
        Button {
            turnTranscriptInput = ""
            coordinator.nextPassage()
        } label: {
            Label("Next Passage", systemImage: "forward.fill")
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 12)
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder
    private var activePassageCard: some View {
        if let passage = coordinator.currentPassage {
            let isRTL = PromptTextDirection.inferred(from: passage.rawText) == .rightToLeft
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("Passage \(coordinator.currentPassageIndex + 1) of \(coordinator.passages.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        stateBadge
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Passage \(coordinator.currentPassageIndex + 1) of \(coordinator.passages.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        stateBadge
                    }
                }

                Text(passage.rawText)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .multilineTextAlignment(isRTL ? .trailing : .leading)
                    .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                    .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
                    .fixedSize(horizontal: false, vertical: true)

                if case .stageCueOnly(let cueLabel, let remaining) = coordinator.state {
                    Label("Stage cue hold: \(cueLabel) · \(String(format: "%.1fs", remaining)) remaining", systemImage: "timer")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(palette.accent)
                }

                if coordinator.state == .referencePlaying || coordinator.state == .generating {
                    Button {
                        coordinator.interruptReferenceAndDrainForHumanTurn()
                    } label: {
                        Label("Take Your Turn", systemImage: "mic.fill")
                            .frame(minWidth: 44, minHeight: 44)
                            .padding(.horizontal, 14)
                    }
                    .buttonStyle(.bordered)
                } else if coordinator.state == .awaitingHuman {
                    Button {
                        Task {
                            await coordinator.beginHumanTurn()
                        }
                    } label: {
                        Label("Take Your Turn", systemImage: "mic.fill")
                            .frame(minWidth: 44, minHeight: 44)
                            .padding(.horizontal, 14)
                    }
                    .buttonStyle(.bordered)
                } else if coordinator.state == .listening {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Spoken Turn Transcript")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        TextField("Speak aloud or paste/enter recognized turn text", text: $turnTranscriptInput, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(2...5)
                        Button {
                            let captured = turnTranscriptInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            coordinator.completeHumanTurn(recognizedTranscript: captured)
                        } label: {
                            Label("Finish Turn & Review", systemImage: "checkmark.circle.fill")
                                .frame(minWidth: 44, minHeight: 44)
                                .padding(.horizontal, 14)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(14)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
            .accessibilityElement(children: .contain)
        }
    }

    private var stateBadge: some View {
        Label(stateBadgeLabel, systemImage: stateBadgeIcon)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(palette.accentSubtle, in: Capsule())
            .foregroundStyle(palette.accent)
            .accessibilityHidden(!coordinator.state.allowsVoiceOverSpeechAnnouncement)
    }

    private func reviewMetricsCard(_ metrics: RehearsalTurnMetrics) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Turn Review")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    metricsSummaryHeader(metrics)
                    Spacer()
                    repeatTurnButton
                }
                VStack(alignment: .leading, spacing: 10) {
                    metricsSummaryHeader(metrics)
                    repeatTurnButton
                }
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
                        Label(shift.label, systemImage: "speedometer")
                            .font(.caption.weight(.semibold))
                        Text(shift.nonCausalityDisclaimer)
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if !metrics.unmatchedWords.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Unmatched words (ASR may mishear specialized terms or accents):")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(metrics.unmatchedWords.prefix(8)) { word in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text(word.text)
                                    .font(.caption.weight(.medium))
                                if word.likelyASRMiss {
                                    Label("Likely ASR miss", systemImage: "ear.trianglebadge.exclamationmark")
                                        .font(.caption2)
                                        .foregroundStyle(palette.textSecondary)
                                }
                                Spacer()
                                if word.markedSpokenByUser {
                                    Label("Marked spoken", systemImage: "checkmark.circle.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(palette.accent)
                                }
                            }
                            if !word.markedSpokenByUser {
                                HStack(spacing: 8) {
                                    TextField(
                                        "Optional ASR heard text (e.g. \(word.text.lowercased()))",
                                        text: Binding(
                                            get: { aliasDrafts[word.id] ?? "" },
                                            set: { aliasDrafts[word.id] = $0 }
                                        )
                                    )
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)

                                    Button {
                                        let draft = aliasDrafts[word.id]
                                        if let entry = coordinator.markUnmatchedWordSpoken(wordID: word.id, spokenAlias: draft) {
                                            onAddPronunciationAlias?(entry)
                                        }
                                    } label: {
                                        Text("Mark spoken")
                                            .font(.caption)
                                            .frame(minWidth: 44, minHeight: 44)
                                            .padding(.horizontal, 10)
                                    }
                                    .buttonStyle(.bordered)
                                }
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

    private func metricsSummaryHeader(_ metrics: RehearsalTurnMetrics) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(metrics.recognizedMatchLabel)
                .font(.caption.weight(.semibold))
            Text("\(metrics.observedWPM) WPM (target \(metrics.targetWPM) WPM)")
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
        }
    }

    private var repeatTurnButton: some View {
        Button {
            turnTranscriptInput = ""
            coordinator.repeatHumanTurn()
        } label: {
            Text("Repeat Turn")
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 12)
        }
        .buttonStyle(.bordered)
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

    private var stateBadgeIcon: String {
        switch coordinator.state {
        case .idle:              return "circle"
        case .generating:        return "waveform"
        case .stageCueOnly:      return "timer"
        case .referencePlaying:  return "speaker.wave.2.fill"
        case .awaitingHuman:     return "hand.raised.fill"
        case .listening:         return "mic.fill"
        case .analyzing:         return "sparkles"
        case .review:            return "checkmark.seal.fill"
        case .cancelled:         return "xmark.circle.fill"
        }
    }
}
