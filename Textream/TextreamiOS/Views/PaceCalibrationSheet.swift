//
//  PaceCalibrationSheet.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Guided 30-second read-aloud personal WPM calibration modal (`#38`).
//  Supports iPhone & iPad adaptive layouts, Light & Dark mode via DantePalette,
//  Dynamic Type (AX1-AX5), VoiceOver without live mic feedback, leaf-isolated
//  20 Hz audio metering, and safe Swift 6 capture lifecycle.
//

import Foundation
import SwiftUI
import UIKit

private enum IOSPaceCalibrationPhase: Equatable {
    case ready
    case preparing
    case listening
    case paused
    case finishing
    case completed
    case insufficientSpeech
    case failed(String)

    var isActiveOrUnsaved: Bool {
        switch self {
        case .preparing, .listening, .finishing, .completed:
            return true
        case .ready, .paused, .insufficientSpeech, .failed:
            return false
        }
    }
}

/// Leaf-isolated 20 Hz iOS waveform view observing only `RambleAudioLevelStore`.
private struct IOSPaceCalibrationWaveformView: View {
    let store: RambleAudioLevelStore
    let isActive: Bool
    let palette: DantePalette

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(store.levels.enumerated()), id: \.offset) { _, level in
                let clamped = min(1.0, max(0.08, Double(level)))
                Capsule()
                    .fill(isActive ? palette.accent : palette.textTertiary.opacity(0.45))
                    .frame(width: 4, height: CGFloat(clamped) * 30.0)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
        .accessibilityHidden(true)
    }
}

/// Highlighted 80-word passage keyed on `recognizedCharacterCount` to avoid
/// unnecessary AttributedString rebuilds on unchanged ASR partials.
private struct IOSPaceCalibrationPassageView: View, Equatable {
    let script: PromptScript
    let recognizedCharacterCount: Int
    let palette: DantePalette

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.recognizedCharacterCount == rhs.recognizedCharacterCount
            && lhs.script.text == rhs.script.text
            && lhs.palette.colorScheme == rhs.palette.colorScheme
    }

    var body: some View {
        Text(buildAttributedPassage())
            .font(.body)
            .lineSpacing(6)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(16)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Calibration reading passage")
            .accessibilityValue(script.text)
            .accessibilityIdentifier("iosPaceCalibrationPassage")
    }

    private func buildAttributedPassage() -> AttributedString {
        var result = AttributedString()
        let text = script.text
        let totalWords = script.words.count

        var activeWordIndex: Int?
        for (idx, word) in script.words.enumerated() where !word.isAnnotation {
            if word.characterRange.upperBound > recognizedCharacterCount {
                activeWordIndex = idx
                break
            }
        }

        var cursor = text.startIndex
        for (idx, word) in script.words.enumerated() {
            let lower = text.index(text.startIndex, offsetBy: min(word.characterRange.lowerBound, text.count))
            let upper = text.index(text.startIndex, offsetBy: min(word.characterRange.upperBound, text.count))

            if cursor < lower {
                var spaceChunk = AttributedString(String(text[cursor..<lower]))
                spaceChunk.foregroundColor = palette.textPrimary
                result.append(spaceChunk)
            }

            var wordChunk = AttributedString(String(text[lower..<upper]))
            if word.characterRange.upperBound <= recognizedCharacterCount {
                wordChunk.foregroundColor = palette.textTertiary
            } else if idx == activeWordIndex {
                wordChunk.foregroundColor = palette.textPrimary
                wordChunk.inlinePresentationIntent = .stronglyEmphasized
                wordChunk.backgroundColor = palette.accentSubtle
                wordChunk.underlineStyle = .single
            } else {
                wordChunk.foregroundColor = palette.textPrimary
            }
            result.append(wordChunk)
            cursor = upper
            if idx == totalWords - 1 && cursor < text.endIndex {
                var tail = AttributedString(String(text[cursor..<text.endIndex]))
                tail.foregroundColor = palette.textPrimary
                result.append(tail)
            }
        }

        return result
    }
}

private struct IOSPaceCalibrationPresetPreviewStrip: View, Equatable {
    let baselineWPM: Int
    let palette: DantePalette
    let isAccessibilitySize: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.baselineWPM == rhs.baselineWPM
            && lhs.palette.colorScheme == rhs.palette.colorScheme
            && lhs.isAccessibilitySize == rhs.isAccessibilitySize
    }

    var body: some View {
        let previews = PaceCalibrationPolicy.presetPreviews(forBaseline: baselineWPM)
        let columns = isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.flexible()), GridItem(.flexible())]

        VStack(alignment: .leading, spacing: 8) {
            Text("Preset targets with your \(baselineWPM) WPM baseline")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(previews) { item in
                    HStack(spacing: 6) {
                        Image(systemName: item.systemImage)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                        Text(item.shortName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        Spacer(minLength: 4)
                        Text("\(item.targetWPM) WPM")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(palette.accentText)
                        Text(item.wasClamped ? "Clamped" : item.offsetLabel)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(palette.textTertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
            }
        }
    }
}

struct PaceCalibrationSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    @Bindable var model: AppModel

    @State private var capture = IOSPaceCalibrationCaptureController()
    @State private var engine = PaceCalibrationEngine()
    @State private var snapshot = PaceCalibrationEngine().currentSnapshot()
    @State private var phase: IOSPaceCalibrationPhase = .ready
    @State private var elapsedSeconds: Int = 0
    @State private var recordingStartedUptime: TimeInterval?
    @State private var tickTimer: Timer?
    @State private var preflightOnDeviceSupported: Bool = false

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var calibrationLocale: String {
        PaceCalibrationPolicy.calibrationLocaleIdentifier(preferredLocaleIdentifier: model.speechLocaleIdentifier)
    }

    private var isNonEnglishUserLocale: Bool {
        PaceCalibrationPolicy.isNonEnglishPreferredLocale(model.speechLocaleIdentifier)
    }

    private var remainingSeconds: Int {
        max(0, PaceCalibrationPolicy.targetDurationSeconds - elapsedSeconds)
    }

    private var isStalledWithoutWords: Bool {
        phase == .listening && elapsedSeconds >= 8 && snapshot.spokenWordsCompleted == 0
    }

    private var privacyBadgeText: String {
        let onDevice = (phase == .listening || phase == .completed)
            ? capture.usesOnDeviceRecognition
            : preflightOnDeviceSupported
        return onDevice
            ? "On-Device · Audio stays on this device"
            : "Apple Speech · Audio may be processed by Apple"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        headerSection

                        if isNonEnglishUserLocale {
                            infoBanner(
                                icon: "globe",
                                text: "This calibration passage is in English; temporarily recognizing in \(calibrationLocale) without changing your saved speech language.",
                                isWarning: false
                            )
                        }

                        IOSPaceCalibrationPassageView(
                            script: engine.script,
                            recognizedCharacterCount: snapshot.recognizedCharacterCount,
                            palette: palette
                        )

                        metricsSection

                        if phase == .listening || phase == .preparing {
                            IOSPaceCalibrationWaveformView(
                                store: capture.audioLevels,
                                isActive: phase == .listening,
                                palette: palette
                            )
                        }

                        statusSection

                        if let wpm = snapshot.displayWPM {
                            IOSPaceCalibrationPresetPreviewStrip(
                                baselineWPM: wpm,
                                palette: palette,
                                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
                            )
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
                }

                footerSection
            }
            .background(palette.canvasBackground.ignoresSafeArea())
            .navigationTitle("Calibrate My Pace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        Task {
                            await tearDownImmediately()
                            dismiss()
                        }
                    }
                    .accessibilityIdentifier("iosPaceCalibrationCancelButton")
                }
            }
        }
        .preferredColorScheme(model.appAppearance.colorScheme)
        .interactiveDismissDisabled(phase.isActiveOrUnsaved)
        .task {
            preflightOnDeviceSupported = IOSPaceCalibrationCaptureController.supportsOnDeviceRecognition(
                localeIdentifier: calibrationLocale
            )
        }
        .onChange(of: capture.state) { _, newState in
            switch newState {
            case .recording:
                if phase == .preparing {
                    recordingStartedUptime = ProcessInfo.processInfo.systemUptime
                    phase = .listening
                    startCountdownTimer()
                    announceMilestone("Calibration started. Read the passage aloud.")
                }
            case .paused:
                if phase == .listening || phase == .preparing {
                    stopTimerOnly()
                    phase = .paused
                }
            case .error(let message):
                stopTimerOnly()
                phase = .failed(message)
            case .idle, .starting, .finalizing:
                break
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            // Explicitly ignore .inactive (which fires during system Mic/Speech permission prompts).
            if newPhase == .background && (phase == .listening || phase == .preparing) {
                stopTimerOnly()
                Task {
                    await capture.pauseForInterruption()
                }
            }
        }
        .onDisappear {
            stopTimerOnly()
            capture.onTranscriptUpdate = nil
            capture.onPauseInterval = nil
            Task {
                await capture.cancel()
            }
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Read the 80-word passage aloud at your natural speaking pace. Pauses over 2 seconds are ignored automatically.")
                .font(.subheadline)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Label(privacyBadgeText, systemImage: "lock.shield")
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.textTertiary)
        }
    }

    @ViewBuilder
    private var metricsSection: some View {
        let tiles = Group {
            metricCard(
                title: "TIME LEFT",
                value: phase == .ready ? "\(PaceCalibrationPolicy.targetDurationSeconds)s" : "\(remainingSeconds)s",
                accent: phase == .listening
            )
            metricCard(
                title: "WORDS",
                value: "\(snapshot.spokenWordsCompleted)/\(snapshot.totalSpokenWords)",
                accent: false
            )
            metricCard(
                title: "NATURAL PACE",
                value: snapshot.displayWPM.map { "\($0) WPM" } ?? "— WPM",
                accent: snapshot.canSave
            )
        }

        VStack(alignment: .leading, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 8) { tiles }
            } else {
                HStack(spacing: 8) { tiles }
            }

            if snapshot.metrics.excludedPauseCount > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "pause.circle.fill")
                        .font(.caption.weight(.semibold))
                    Text(
                        snapshot.metrics.excludedPauseCount == 1
                            ? "1 pause ignored (>2s)"
                            : "\(snapshot.metrics.excludedPauseCount) pauses ignored (>2s)"
                    )
                    .font(.caption.weight(.medium))
                }
                .foregroundStyle(palette.statusWarningText)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.diffFillerBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func metricCard(title: String, value: String, accent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(palette.textTertiary)
            Text(value)
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(accent ? palette.accentText : palette.textPrimary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var statusSection: some View {
        switch phase {
        case .ready:
            infoBanner(
                icon: "mic.fill",
                text: "Tap Start 30s Test when you are ready. Your microphone is not active yet.",
                isWarning: false
            )
        case .preparing:
            HStack(spacing: 10) {
                ProgressView()
                Text("Starting microphone and speech recognition…")
                    .font(.subheadline)
                    .foregroundStyle(palette.textSecondary)
            }
        case .listening:
            if isStalledWithoutWords {
                infoBanner(
                    icon: "exclamationmark.triangle.fill",
                    text: capture.heardAnyAudio
                        ? "Voice heard, but the passage is not matching yet—read aloud from the highlighted word."
                        : "Not hearing speech yet—check your microphone or speak closer to the mic.",
                    isWarning: true
                )
            } else {
                Text(snapshot.readinessHint)
                    .font(.caption)
                    .foregroundStyle(snapshot.canSave ? palette.accentText : palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .paused:
            infoBanner(
                icon: "pause.circle.fill",
                text: "Calibration paused after an audio interruption or background switch. Tap Try Again for a clean 30-second pass.",
                isWarning: true
            )
        case .finishing:
            HStack(spacing: 10) {
                ProgressView()
                Text("Finalizing your pace measurement…")
                    .font(.subheadline)
                    .foregroundStyle(palette.textSecondary)
            }
        case .completed:
            if let wpm = snapshot.displayWPM {
                let pauseNote = snapshot.metrics.excludedPauseCount > 0
                    ? " (\(snapshot.metrics.excludedPauseCount) pause\(snapshot.metrics.excludedPauseCount == 1 ? "" : "s") >2s excluded)"
                    : ""
                infoBanner(
                    icon: "checkmark.circle.fill",
                    text: "Measured natural pace: \(wpm) WPM across \(snapshot.metrics.measuredWords) words\(pauseNote). Save to update default script runtimes and Pacing Coach targets.",
                    isWarning: false
                )
            }
        case .insufficientSpeech:
            let message: String = {
                if !capture.heardAnyAudio && snapshot.spokenWordsCompleted == 0 {
                    return "No audio input detected. Make sure your microphone is not muted, then try again."
                }
                if snapshot.spokenWordsCompleted == 0 {
                    return "Voice was detected, but none of the calibration passage matched. Read the passage aloud from the beginning."
                }
                return "Only \(snapshot.metrics.measuredWords) steady spoken words were measured (need at least \(PacingCoachEngine.minimumCalibrationWords) words and \(Int(PacingCoachEngine.minimumCalibrationActiveSeconds))s). Try again at your natural rhythm."
            }()
            infoBanner(icon: "exclamationmark.triangle.fill", text: message, isWarning: true)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 10) {
                infoBanner(icon: "exclamationmark.octagon.fill", text: message, isWarning: true)
                if let settingsURL = capture.permissionSettingsURL {
                    Button {
                        openURL(settingsURL)
                    } label: {
                        Label("Open iOS Settings", systemImage: "gear")
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private func infoBanner(icon: String, text: String, isWarning: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isWarning ? palette.statusWarningText : palette.accentText)
            Text(text)
                .font(.caption)
                .foregroundStyle(isWarning ? palette.statusWarningText : palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isWarning ? palette.diffFillerBackground : palette.surface,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var footerSection: some View {
        VStack(spacing: 10) {
            switch phase {
            case .ready:
                Button {
                    startCalibration()
                } label: {
                    Label("Start 30s Test", systemImage: "mic.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.glassProminent)
                .tint(palette.accent)
                .accessibilityIdentifier("iosPaceCalibrationStartButton")

            case .preparing, .finishing:
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 48)

            case .listening:
                let buttons = Group {
                    Button {
                        restartCalibration()
                    } label: {
                        Text("Try Again")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        finishCalibration(freezeAt: ProcessInfo.processInfo.systemUptime)
                    } label: {
                        Text(snapshot.canSave ? "Finish & Review" : "Stop")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(palette.accent)
                    .accessibilityIdentifier("iosPaceCalibrationFinishButton")
                }

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 10) { buttons }
                } else {
                    HStack(spacing: 10) { buttons }
                }

            case .completed:
                if let wpm = snapshot.displayWPM {
                    let buttons = Group {
                        Button {
                            restartCalibration()
                        } label: {
                            Text("Try Again")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 46)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            Task {
                                await tearDownImmediately()
                                model.applyCalibratedBaselineWPM(wpm)
                                dismiss()
                            }
                        } label: {
                            Text("Save \(wpm) WPM Baseline")
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 46)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(palette.accent)
                        .accessibilityIdentifier("iosPaceCalibrationSaveButton")
                    }

                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(spacing: 10) { buttons }
                    } else {
                        HStack(spacing: 10) { buttons }
                    }
                }

            case .paused, .insufficientSpeech, .failed:
                Button {
                    restartCalibration()
                } label: {
                    Text("Try Again")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.glassProminent)
                .tint(palette.accent)
                .accessibilityIdentifier("iosPaceCalibrationRetryButton")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(palette.surface)
        .overlay(alignment: .top) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    // MARK: - Capture Control

    private func startCalibration() {
        stopTimerOnly()
        engine.reset()
        snapshot = engine.currentSnapshot()
        elapsedSeconds = 0
        recordingStartedUptime = nil
        phase = .preparing

        capture.onTranscriptUpdate = { transcript, timestamp in
            let wasReady = snapshot.canSave
            let updated = engine.processTranscript(transcript, at: timestamp)
            snapshot = updated
            if !wasReady && updated.canSave {
                announceMilestone("Minimum words reached. You can finish anytime or keep reading.")
            }
            if updated.isPassageComplete && phase == .listening {
                finishCalibration(freezeAt: timestamp)
            }
        }
        capture.onPauseInterval = {
            engine.pauseInterval()
        }

        let locale = calibrationLocale
        let preferredInput = model.preferredAudioInputUID
        Task {
            await capture.start(
                localeIdentifier: locale,
                preferredAudioInputUID: preferredInput
            )
        }
    }

    private func restartCalibration() {
        Task {
            await tearDownImmediately()
            startCalibration()
        }
    }

    private func startCountdownTimer() {
        stopTimerOnly()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            Task { @MainActor in
                guard phase == .listening, let started = recordingStartedUptime else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let elapsed = max(0, now - started)
                let wholeSeconds = min(PaceCalibrationPolicy.targetDurationSeconds, Int(elapsed.rounded(.down)))
                if wholeSeconds != elapsedSeconds {
                    elapsedSeconds = wholeSeconds
                }
                if elapsed >= Double(PaceCalibrationPolicy.targetDurationSeconds) {
                    finishCalibration(freezeAt: now)
                }
            }
        }
    }

    private func finishCalibration(freezeAt stopTimestamp: TimeInterval) {
        guard phase == .listening else { return }
        stopTimerOnly()
        engine.freezeCaptureTimestamp(at: stopTimestamp)
        phase = .finishing

        Task {
            await capture.stopAndFinalize()
            capture.onTranscriptUpdate = nil
            capture.onPauseInterval = nil
            snapshot = engine.currentSnapshot()
            if let wpm = snapshot.displayWPM {
                phase = .completed
                announceMilestone("Calibration complete. Natural speaking pace measured at \(wpm) words per minute.")
            } else {
                phase = .insufficientSpeech
                announceMilestone("Not enough steady speech detected. Try again.")
            }
        }
    }

    private func stopTimerOnly() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    private func tearDownImmediately() async {
        stopTimerOnly()
        capture.onTranscriptUpdate = nil
        capture.onPauseInterval = nil
        await capture.cancel()
    }

    private func announceMilestone(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

/// Reusable Settings section extracted to keep iOS SettingsView concise.
struct PaceCalibrationSettingsSection: View {
    @Bindable var model: AppModel
    @State private var isShowingCalibration = false

    var body: some View {
        Section {
            LabeledContent("Personal Baseline") {
                Text(
                    model.hasCalibratedPace
                        ? "\(model.effectiveBaselineWPM) WPM · Calibrated"
                        : "\(model.effectiveBaselineWPM) WPM · Default"
                )
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(model.hasCalibratedPace ? Color.accentColor : .secondary)
            }

            if let calibrated = model.calibratedBaselineWPM {
                let shorts = CreatorPreset.preset(for: .shortsReels).targetWPM(forBaseline: calibrated)
                let podcast = CreatorPreset.preset(for: .podcastInterview).targetWPM(forBaseline: calibrated)
                let keynote = CreatorPreset.preset(for: .keynoteLive).targetWPM(forBaseline: calibrated)
                Text("Preset targets: YouTube \(calibrated) · Shorts \(shorts) · Podcast \(podcast) · Keynote \(keynote) WPM")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Button {
                isShowingCalibration = true
            } label: {
                Label(
                    model.hasCalibratedPace ? "Recalibrate My Pace (30s)" : "Calibrate My Pace (30s)",
                    systemImage: "gauge.with.needle"
                )
            }
            .disabled(model.isShowingSession)
            .accessibilityIdentifier("settingsCalibratePaceButton")

            if model.hasCalibratedPace {
                Button("Reset to 150 WPM Default", role: .destructive) {
                    model.applyCalibratedBaselineWPM(nil)
                }
                .accessibilityIdentifier("settingsResetPaceCalibrationButton")
            }
        } header: {
            Text("Personal Speaking Pace")
        } footer: {
            Text("Complete a guided 30-second read-aloud so Dante calibrates default script duration estimates and Pacing Coach targets to your natural speed. Resetting reverts default-target scripts while keeping manually customized targets.")
        }
        .sheet(isPresented: $isShowingCalibration) {
            PaceCalibrationSheet(model: model)
        }
    }
}
