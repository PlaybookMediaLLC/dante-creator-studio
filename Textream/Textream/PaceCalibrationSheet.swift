//
//  PaceCalibrationSheet.swift
//  Dante for Creators (macOS)
//
//  Guided 30-second read-aloud personal WPM calibration modal (`#38`).
//  Reuses DictationManager (Apple Speech & Local Models), PromptMatcher,
//  and PacingCoachEngine (excluding pauses > 2.0s) with leaf-isolated
//  20 Hz metering and WCAG AA DantePalette styling.
//

import AppKit
import AVFoundation
import Foundation
import Speech
import SwiftUI

private enum MacPaceCalibrationPhase: Equatable {
    case ready
    case preparing
    case listening
    case finishing
    case completed
    case insufficientSpeech
    case failed(String, settingsURL: URL? = nil)

    var isActiveCapture: Bool {
        switch self {
        case .preparing, .listening, .finishing:
            return true
        case .ready, .completed, .insufficientSpeech, .failed:
            return false
        }
    }
}

private struct MacCalibrationEnginePlan: Equatable {
    let engine: SpeechEngine
    let requireOnDevice: Bool
    let privacyBadge: String
    let notice: String?
    let noticeIsWarning: Bool
}

/// Leaf-isolated 20 Hz macOS waveform bar meter (no per-bar implicit animations)
/// so live mic metering never invalidates the calibration/onboarding passage view.
struct PaceCalibrationMacWaveformView: View {
    let dictation: DictationManager
    let isActive: Bool
    let reduceMotion: Bool
    let palette: DantePalette

    var body: some View {
        let levels = dictation.audioLevels
        let latestLevel = min(1.0, max(0.0, Double(levels.last ?? 0)))

        Group {
            if reduceMotion {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(palette.surface)
                        Capsule()
                            .fill(isActive ? palette.accent : palette.textTertiary.opacity(0.45))
                            .frame(width: max(8, proxy.size.width * CGFloat(isActive ? latestLevel : 0.08)))
                    }
                }
                .frame(height: 8)
                .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .center)
            } else {
                let barCount = min(32, levels.count)
                let slice = levels.suffix(barCount)

                HStack(spacing: 3) {
                    ForEach(Array(slice.enumerated()), id: \.offset) { _, level in
                        let clamped = min(1.0, max(0.08, Double(level)))
                        Capsule()
                            .fill(isActive ? palette.accent : palette.textTertiary.opacity(0.45))
                            .frame(width: 4, height: CGFloat(clamped) * 28.0)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Highlighted live-followed reading passage keyed on `recognizedCharacterCount` so
/// unchanged ASR partials never trigger CoreText/AttributedString rebuilds.
struct PaceCalibrationPassageView: View, Equatable {
    let script: PromptScript
    let languageCode: String
    let recognizedCharacterCount: Int
    let palette: DantePalette
    var minHeight: CGFloat = 168
    var accessibilityID: String = "macPaceCalibrationPassage"

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.recognizedCharacterCount == rhs.recognizedCharacterCount
            && lhs.script.text == rhs.script.text
            && lhs.languageCode == rhs.languageCode
            && lhs.palette.colorScheme == rhs.palette.colorScheme
            && lhs.minHeight == rhs.minHeight
            && lhs.accessibilityID == rhs.accessibilityID
    }

    var body: some View {
        let rendered = buildAttributedPassage()
        Text(rendered)
            .font(.system(size: 16, weight: .regular))
            .lineSpacing(6)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
            .padding(14)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Reading passage")
            .accessibilityValue(Text(localizedAccessibilityPassage))
            .accessibilityIdentifier(accessibilityID)
    }

    private var localizedAccessibilityPassage: AttributedString {
        var value = AttributedString(script.text)
        value.languageIdentifier = languageCode
        return value
    }

    private func buildAttributedPassage() -> AttributedString {
        var result = AttributedString()
        let text = script.text
        let textCount = text.count
        let totalWords = script.words.count

        // Identify the active upcoming word index for non-color-reliant tracking cue.
        var activeWordIndex: Int?
        for (idx, word) in script.words.enumerated() where !word.isAnnotation {
            if word.characterRange.upperBound > recognizedCharacterCount {
                activeWordIndex = idx
                break
            }
        }

        // Advance String.Index linearly in O(N) rather than scanning from startIndex per word.
        var cursor = text.startIndex
        var cursorOffset = 0
        for (idx, word) in script.words.enumerated() {
            let clampedLower = min(max(cursorOffset, word.characterRange.lowerBound), textCount)
            let clampedUpper = min(max(clampedLower, word.characterRange.upperBound), textCount)
            let lower = text.index(cursor, offsetBy: clampedLower - cursorOffset)
            let upper = text.index(lower, offsetBy: clampedUpper - clampedLower)

            if cursor < lower {
                var spaceChunk = AttributedString(String(text[cursor..<lower]))
                spaceChunk.swiftUI.foregroundColor = palette.textPrimary
                result.append(spaceChunk)
            }

            var wordChunk = AttributedString(String(text[lower..<upper]))
            if word.characterRange.upperBound <= recognizedCharacterCount {
                wordChunk.swiftUI.foregroundColor = palette.textTertiary
            } else if idx == activeWordIndex {
                wordChunk.swiftUI.foregroundColor = palette.textPrimary
                wordChunk.swiftUI.font = .system(size: 16, weight: .bold)
                wordChunk.swiftUI.backgroundColor = palette.accentSubtle
                wordChunk.swiftUI.underlineStyle = .single
            } else {
                wordChunk.swiftUI.foregroundColor = palette.textPrimary
            }
            result.append(wordChunk)
            cursor = upper
            cursorOffset = clampedUpper
            if idx == totalWords - 1 && cursor < text.endIndex {
                var tail = AttributedString(String(text[cursor..<text.endIndex]))
                tail.swiftUI.foregroundColor = palette.textPrimary
                result.append(tail)
            }
        }

        return result
    }
}

/// Compact 4-preset preview strip keyed on integer `baselineWPM` so SwiftUI skips
/// redraws when calibrated WPM does not change between partials.
private struct PaceCalibrationPresetPreviewGrid: View, Equatable {
    let baselineWPM: Int
    let palette: DantePalette

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.baselineWPM == rhs.baselineWPM
            && lhs.palette.colorScheme == rhs.palette.colorScheme
    }

    var body: some View {
        let previews = PaceCalibrationPolicy.presetPreviews(forBaseline: baselineWPM)
        VStack(alignment: .leading, spacing: 6) {
            Text("Preset targets with your \(baselineWPM) WPM baseline")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.textSecondary)

            HStack(spacing: 8) {
                ForEach(previews) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Image(systemName: item.systemImage)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.accentText)
                            Text(item.shortName)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                        }
                        HStack(spacing: 4) {
                            Text("\(item.targetWPM) WPM")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.accentText)
                            Text(item.wasClamped ? "Max/Min" : item.offsetLabel)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(palette.textTertiary)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

struct PaceCalibrationSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Bindable var settings: NotchSettings
    var onSaveBaselineWPM: (Int) -> Void

    @State private var dictation = DictationManager()
    @State private var activeSelection: PaceCalibrationPassageSelection
    @State private var engine: PaceCalibrationEngine
    @State private var snapshot: PaceCalibrationSnapshot
    @State private var phase: MacPaceCalibrationPhase = .ready
    @State private var elapsedSeconds: Int = 0
    @State private var recordingStartedUptime: TimeInterval?
    @State private var heardAnyAudio = false
    @State private var cachedPlan: MacCalibrationEnginePlan?
    @State private var activeRunEngine: SpeechEngine = .apple
    @State private var fallbackNotice: String?
    @State private var fallbackNoticeIsWarning = false
    @State private var countdownTask: Task<Void, Never>?
    @State private var flushTimeoutTask: Task<Void, Never>?

    init(settings: NotchSettings, onSaveBaselineWPM: @escaping (Int) -> Void) {
        self.settings = settings
        self.onSaveBaselineWPM = onSaveBaselineWPM
        let selection = PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: settings.speechLocale)
        let initialEngine = PaceCalibrationEngine(passage: selection.passage)
        _activeSelection = State(initialValue: selection)
        _engine = State(initialValue: initialEngine)
        _snapshot = State(initialValue: initialEngine.currentSnapshot())
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var calibrationLocale: String {
        activeSelection.recognitionLocaleIdentifier
    }

    private var usesEnglishFallback: Bool {
        activeSelection.usedEnglishFallback
    }

    private func computeEnginePlan() -> MacCalibrationEnginePlan {
        let appleSupportsOnDevice = SFSpeechRecognizer(locale: Locale(identifier: calibrationLocale))?
            .supportsOnDeviceRecognition ?? false

        if settings.speechEngine == .local {
            let filename = settings.localModelFilename
            let modelExists = !filename.isEmpty
                && LocalSpeechModelStore.shared.model(named: filename) != nil
            if modelExists {
                return MacCalibrationEnginePlan(
                    engine: .local,
                    requireOnDevice: true,
                    privacyBadge: "On-Device · Local Speech Model (Audio stays on this Mac)",
                    notice: nil,
                    noticeIsWarning: false
                )
            }
            if appleSupportsOnDevice {
                return MacCalibrationEnginePlan(
                    engine: .apple,
                    requireOnDevice: true,
                    privacyBadge: "On-Device · Apple Speech (Audio stays on this Mac)",
                    notice: "Selected local speech model is not installed; using on-device Apple Speech for calibration.",
                    noticeIsWarning: false
                )
            }
            return MacCalibrationEnginePlan(
                engine: .apple,
                requireOnDevice: false,
                privacyBadge: "Apple Speech · Audio may be processed by Apple",
                notice: "Selected local speech model is not installed; calibration will use Apple Speech and audio may be processed by Apple.",
                noticeIsWarning: true
            )
        }

        if appleSupportsOnDevice {
            return MacCalibrationEnginePlan(
                engine: .apple,
                requireOnDevice: true,
                privacyBadge: "On-Device · Apple Speech (Audio stays on this Mac)",
                notice: nil,
                noticeIsWarning: false
            )
        }

        return MacCalibrationEnginePlan(
            engine: .apple,
            requireOnDevice: false,
            privacyBadge: "Apple Speech · Audio may be processed by Apple",
            notice: nil,
            noticeIsWarning: false
        )
    }

    private var activePlan: MacCalibrationEnginePlan {
        cachedPlan ?? MacCalibrationEnginePlan(
            engine: .apple,
            requireOnDevice: true,
            privacyBadge: "Preparing speech recognition status…",
            notice: nil,
            noticeIsWarning: false
        )
    }

    private var remainingSeconds: Int {
        max(0, PaceCalibrationPolicy.targetDurationSeconds - elapsedSeconds)
    }

    private var isStalledWithoutWords: Bool {
        phase == .listening && elapsedSeconds >= 8 && snapshot.spokenWordsCompleted == 0
    }

    var body: some View {
        let plan = activePlan

        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerRow(privacyBadge: plan.privacyBadge)

                    if let activeNotice = fallbackNotice ?? plan.notice {
                        let isWarn = fallbackNotice != nil ? fallbackNoticeIsWarning : plan.noticeIsWarning
                        infoBanner(
                            icon: isWarn ? "exclamationmark.triangle.fill" : "info.circle.fill",
                            text: activeNotice,
                            isWarning: isWarn
                        )
                    }

                    if usesEnglishFallback {
                        infoBanner(
                            icon: "globe",
                            text: "No built-in calibration passage for your speech language yet; using English (\(calibrationLocale)) without changing your saved speech language.",
                            isWarning: false
                        )
                    }

                    PaceCalibrationPassageView(
                        script: engine.script,
                        languageCode: activeSelection.languageCode,
                        recognizedCharacterCount: snapshot.recognizedCharacterCount,
                        palette: palette
                    )
                    .equatable()

                    metricsStrip

                    if phase == .listening || phase == .preparing {
                        PaceCalibrationMacWaveformView(
                            dictation: dictation,
                            isActive: phase == .listening,
                            reduceMotion: reduceMotion,
                            palette: palette
                        )
                    }

                    statusBannerSection

                    if let wpm = snapshot.displayWPM {
                        PaceCalibrationPresetPreviewGrid(
                            baselineWPM: wpm,
                            palette: palette
                        )
                        .equatable()
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            footerBar
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(palette.surface)
        }
        .frame(minWidth: 580, idealWidth: 620, minHeight: 540, idealHeight: 620)
        .background(palette.canvasBackground)
        .task {
            cachedPlan = computeEnginePlan()
        }
        .onChange(of: settings.speechEngine) { _, _ in
            cachedPlan = computeEnginePlan()
        }
        .onChange(of: settings.localModelFilename) { _, _ in
            cachedPlan = computeEnginePlan()
        }
        .onChange(of: settings.speechLocale) { _, _ in
            if phase == .ready {
                let updatedSelection = PaceCalibrationPolicy.resolvedPassage(
                    forPreferredLocale: settings.speechLocale
                )
                activeSelection = updatedSelection
                let updatedEngine = PaceCalibrationEngine(passage: updatedSelection.passage)
                engine = updatedEngine
                snapshot = updatedEngine.currentSnapshot()
                cachedPlan = computeEnginePlan()
            }
        }
        .onChange(of: dictation.isRecording) { _, recording in
            if recording && phase == .preparing {
                recordingStartedUptime = ProcessInfo.processInfo.systemUptime
                phase = .listening
                startCountdownTask()
            } else if !recording && dictation.isStarting && phase == .listening {
                // DictationManager is rebuilding the audio graph (e.g. AVAudioEngineConfigurationChange):
                // re-anchor calibration so the rebuild gap never distorts WPM or kills the session.
                engine.pauseInterval()
            } else if !recording && !dictation.isFinalizing && !dictation.isStarting && phase == .listening {
                let err = dictation.error ?? "Microphone capture was interrupted. Try again."
                let settingsURL = dictation.permissionSettingsURL
                tearDownImmediately()
                phase = .failed(err, settingsURL: settingsURL)
            }
        }
        .onChange(of: dictation.error) { _, newError in
            guard let newError, !newError.isEmpty else { return }
            // Only abort during active capture setup/listening; during `.finishing`, preserve
            // any valid `snapshot.canSave` measurement via `completeEvaluation()`.
            guard phase == .preparing || phase == .listening else { return }
            let settingsURL = dictation.permissionSettingsURL
            tearDownImmediately()
            phase = .failed(newError, settingsURL: settingsURL)
        }
        .onDisappear {
            tearDownImmediately()
        }
    }

    private func headerRow(privacyBadge: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.accentSubtle)
                    .frame(width: 40, height: 40)
                Image(systemName: phase == .listening ? "waveform.circle.fill" : "gauge.with.needle")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(palette.accentText)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Calibrate My Pace")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(palette.textPrimary)
                Text("Read the 80-word passage aloud at your natural studio rhythm. Pauses over 2 seconds are ignored automatically.")
                    .font(.callout)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 10, weight: .semibold))
                    Text(privacyBadge)
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(palette.textTertiary)
                .padding(.top, 2)
            }
        }
    }

    private var metricsStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                metricTile(
                    title: "TIME LEFT",
                    value: phase == .ready
                        ? "\(PaceCalibrationPolicy.targetDurationSeconds)s"
                        : "\(remainingSeconds)s",
                    accent: phase == .listening
                )

                metricTile(
                    title: "WORDS READ",
                    value: "\(snapshot.spokenWordsCompleted)/\(snapshot.totalSpokenWords)",
                    accent: false
                )

                metricTile(
                    title: "NATURAL PACE",
                    value: snapshot.displayWPM.map { "\($0) WPM" } ?? "— WPM",
                    accent: snapshot.canSave
                )
            }

            if snapshot.metrics.excludedPauseCount > 0 {
                HStack(spacing: 5) {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(
                        snapshot.metrics.excludedPauseCount == 1
                            ? "1 pause ignored (>2s)"
                            : "\(snapshot.metrics.excludedPauseCount) pauses ignored (>2s)"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                }
                .foregroundStyle(palette.statusWarningText)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(palette.diffFillerBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func metricTile(title: String, value: String, accent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(palette.textTertiary)
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(accent ? palette.accentText : palette.textPrimary)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var statusBannerSection: some View {
        switch phase {
        case .ready:
            infoBanner(
                icon: "mic.fill",
                text: "Click Start 30s Test when you are ready. Your microphone is not active yet.",
                isWarning: false
            )
        case .preparing:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Starting microphone and speech recognition…")
                    .font(.callout)
                    .foregroundStyle(palette.textSecondary)
            }
        case .listening:
            if isStalledWithoutWords {
                infoBanner(
                    icon: "exclamationmark.triangle.fill",
                    text: heardAnyAudio
                        ? "Voice heard, but the passage is not matching yet—read aloud from the highlighted word."
                        : "Not hearing speech yet—check your selected microphone or speak closer to the mic.",
                    isWarning: true
                )
            } else {
                Text(snapshot.readinessHint)
                    .font(.caption)
                    .foregroundStyle(snapshot.canSave ? palette.accentText : palette.textSecondary)
            }
        case .finishing:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Finalizing your pace measurement…")
                    .font(.callout)
                    .foregroundStyle(palette.textSecondary)
            }
        case .completed:
            if let wpm = snapshot.displayWPM {
                let pauseNote = snapshot.metrics.excludedPauseCount > 0
                    ? " (\(snapshot.metrics.excludedPauseCount) pause\(snapshot.metrics.excludedPauseCount == 1 ? "" : "s") >2s excluded)"
                    : ""
                infoBanner(
                    icon: "checkmark.circle.fill",
                    text: "Measured natural pace: \(wpm) WPM across \(snapshot.metrics.measuredWords) words\(pauseNote). Save to update default script runtimes, Pacing Coach targets, and Classic auto-scroll speed.",
                    isWarning: false
                )
            }
        case .insufficientSpeech:
            let message: String = {
                if snapshot.metrics.hasHighExclusionRatio && activeRunEngine == .local {
                    return "Local speech model updates arrived slower than 2s per chunk, filtering out most words. Try Again or switch to Apple Speech in Settings → Guidance."
                }
                if !heardAnyAudio && snapshot.spokenWordsCompleted == 0 {
                    return "No audio input detected. Check that your microphone is unmuted and selected in Settings → Guidance, then try again."
                }
                if snapshot.spokenWordsCompleted == 0 {
                    return "Audio was detected, but none of the calibration passage matched. Read the passage aloud from the beginning and try again."
                }
                return "Only \(snapshot.metrics.measuredWords) steady spoken words were measured (need at least \(PacingCoachEngine.minimumCalibrationWords) words and \(Int(PacingCoachEngine.minimumCalibrationActiveSeconds))s). Try again at your natural speaking pace."
            }()
            infoBanner(icon: "exclamationmark.triangle.fill", text: message, isWarning: true)
        case .failed(let message, let settingsURL):
            VStack(alignment: .leading, spacing: 8) {
                infoBanner(icon: "exclamationmark.octagon.fill", text: message, isWarning: true)
                if let settingsURL {
                    Button("Open System Settings") {
                        NSWorkspace.shared.open(settingsURL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private func infoBanner(icon: String, text: String, isWarning: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isWarning ? palette.statusWarningText : palette.accentText)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(isWarning ? palette.statusWarningText : palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isWarning ? palette.diffFillerBackground : palette.surface,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button("Cancel") {
                tearDownImmediately()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("macPaceCalibrationCancelButton")

            Spacer()

            switch phase {
            case .ready:
                Button("Start 30s Test") {
                    startCalibration()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("macPaceCalibrationStartButton")

            case .preparing:
                Button("Starting…") {}
                    .disabled(true)

            case .listening:
                Button("Try Again") {
                    restartCalibration()
                }
                Button(snapshot.canSave ? "Finish & Review" : "Stop") {
                    finishCalibration(freezeAt: ProcessInfo.processInfo.systemUptime)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("macPaceCalibrationFinishButton")

            case .finishing:
                Button("Finalizing…") {}
                    .disabled(true)

            case .completed:
                Button("Try Again") {
                    restartCalibration()
                }
                if let wpm = snapshot.displayWPM {
                    Button("Save \(wpm) WPM Baseline") {
                        tearDownImmediately()
                        onSaveBaselineWPM(wpm)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("macPaceCalibrationSaveButton")
                }

            case .insufficientSpeech, .failed:
                Button("Try Again") {
                    restartCalibration()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("macPaceCalibrationRetryButton")
            }
        }
    }

    // MARK: - Capture Lifecycle

    private func startCalibration() {
        stopTimersOnly()
        DictationManager.stopAllActive()
        let latestSelection = PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: settings.speechLocale)
        if latestSelection != activeSelection || engine.script.text != latestSelection.passage {
            activeSelection = latestSelection
            engine = PaceCalibrationEngine(passage: latestSelection.passage)
        } else {
            engine.reset()
        }
        snapshot = engine.currentSnapshot()
        elapsedSeconds = 0
        recordingStartedUptime = nil
        heardAnyAudio = false

        let plan = computeEnginePlan()
        cachedPlan = plan
        activeRunEngine = plan.engine
        fallbackNotice = plan.notice
        fallbackNoticeIsWarning = plan.noticeIsWarning
        phase = .preparing

        dictation.onTextUpdate = { text in
            guard phase == .listening || phase == .finishing else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let updated = engine.processTranscript(text, at: now)
            snapshot = updated
            if updated.isPassageComplete && phase == .listening {
                finishCalibration(freezeAt: now)
            }
        }

        dictation.start(
            engine: plan.engine,
            requireOnDevice: plan.requireOnDevice,
            localeIdentifier: calibrationLocale
        )

        // Reconcile synchronous transitions immediately so repeated denied-permission or
        // closed-gate errors on "Try Again" never leave the modal stuck in `.preparing`.
        if let immediateError = dictation.error, !immediateError.isEmpty {
            let settingsURL = dictation.permissionSettingsURL
            tearDownImmediately()
            phase = .failed(immediateError, settingsURL: settingsURL)
        } else if dictation.isRecording {
            recordingStartedUptime = ProcessInfo.processInfo.systemUptime
            phase = .listening
            startCountdownTask()
        } else if !dictation.isStarting {
            tearDownImmediately()
            phase = .failed("Unable to start microphone capture. Try again.")
        }
    }

    private func restartCalibration() {
        tearDownImmediately()
        startCalibration()
    }

    private func startCountdownTask() {
        stopTimersOnly()
        countdownTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, phase == .listening, let started = recordingStartedUptime else {
                    return
                }
                let now = ProcessInfo.processInfo.systemUptime
                let elapsed = max(0, now - started)
                let wholeSeconds = min(PaceCalibrationPolicy.targetDurationSeconds, Int(elapsed.rounded(.down)))
                if wholeSeconds != elapsedSeconds {
                    elapsedSeconds = wholeSeconds
                }
                if !heardAnyAudio && (dictation.audioLevels.last ?? 0) > 0.08 {
                    heardAnyAudio = true
                }
                if elapsed >= Double(PaceCalibrationPolicy.targetDurationSeconds) {
                    finishCalibration(freezeAt: now)
                    return
                }
            }
        }
    }

    private func finishCalibration(freezeAt stopTimestamp: TimeInterval) {
        guard phase == .listening else { return }
        stopTimersOnly()
        engine.freezeCaptureTimestamp(at: stopTimestamp)
        phase = .finishing

        // Bounded flush (<= 1.0s) so trailing mid-sentence words settle without blocking 30s on local models.
        flushTimeoutTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, phase == .finishing else { return }
            dictation.stop()
            completeEvaluation()
        }

        dictation.stopAndFinalize {
            Task { @MainActor in
                guard phase == .finishing else { return }
                flushTimeoutTask?.cancel()
                flushTimeoutTask = nil
                completeEvaluation()
            }
        }
    }

    private func completeEvaluation() {
        dictation.onTextUpdate = nil
        snapshot = engine.currentSnapshot()
        if snapshot.canSave {
            phase = .completed
        } else {
            phase = .insufficientSpeech
        }
    }

    private func stopTimersOnly() {
        countdownTask?.cancel()
        countdownTask = nil
        flushTimeoutTask?.cancel()
        flushTimeoutTask = nil
    }

    private func tearDownImmediately() {
        stopTimersOnly()
        dictation.onTextUpdate = nil
        dictation.stop()
    }
}

/// Compact Settings row extracted from SettingsView to avoid monolith bloat.
struct PaceCalibrationSettingsRow: View {
    let settings: NotchSettings
    let isPrompterActive: Bool
    let palette: DantePalette
    let onCalibrate: () -> Void
    let onReset: () -> Void

    var body: some View {
        let subtitle: String = {
            if isPrompterActive {
                return "Stop the active teleprompter before running a 30-second pace calibration."
            }
            if let calibrated = settings.calibratedBaselineWPM {
                let shorts = CreatorPreset.preset(for: .shortsReels).targetWPM(forBaseline: calibrated)
                let podcast = CreatorPreset.preset(for: .podcastInterview).targetWPM(forBaseline: calibrated)
                return "Calibrated baseline: \(calibrated) WPM (Shorts \(shorts), Podcast \(podcast)). Resetting reverts default script targets and Classic auto-scroll speed while preserving custom overrides."
            }
            return "Using generic 150 WPM default. Complete a 30-second read-aloud to calibrate script duration estimates, Pacing Coach targets, and Classic auto-scroll speed."
        }()

        SettingsRow(
            title: "Personal speaking pace",
            subtitle: subtitle,
            icon: "gauge.with.needle",
            iconColor: settings.hasCalibratedPace ? palette.accent : palette.textSecondary,
            palette: palette
        ) {
            VStack(alignment: .trailing, spacing: 6) {
                SettingsStatusPill(
                    label: settings.hasCalibratedPace
                        ? "\(settings.effectiveBaselineWPM) WPM · Calibrated"
                        : "\(settings.effectiveBaselineWPM) WPM · Default",
                    color: settings.hasCalibratedPace ? palette.statusSuccess : palette.textSecondary,
                    palette: palette
                )

                HStack(spacing: 8) {
                    if settings.hasCalibratedPace {
                        SettingsActionButton("Reset", palette: palette) {
                            onReset()
                        }
                        .help("Reset personal baseline to 150 WPM default")
                        .accessibilityIdentifier("macSettingsResetPaceCalibrationButton")
                    }

                    SettingsActionButton(
                        settings.hasCalibratedPace ? "Recalibrate" : "Calibrate My Pace",
                        icon: "waveform",
                        isProminent: !settings.hasCalibratedPace,
                        isDisabled: isPrompterActive,
                        palette: palette
                    ) {
                        onCalibrate()
                    }
                    .accessibilityIdentifier("macSettingsCalibratePaceButton")
                }
            }
        }
    }
}
