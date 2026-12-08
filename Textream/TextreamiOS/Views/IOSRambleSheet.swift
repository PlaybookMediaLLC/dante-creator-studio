//
//  IOSRambleSheet.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Voice-first "Ramble -> Teleprompter Script" studio sheet for iOS & iPadOS:
//  - 100% offline on-device voice capture via IOSRambleCaptureController
//  - Leaf-isolated 20 Hz waveform & non-spammy elapsed timer
//  - Adaptive layout: side-by-side diff on iPad/landscape (>= 680pt non-AX),
//    segmented Formatted/Diff/Raw on compact iPhone, and hinge-aware PromptFoldLayout
//  - WCAG 2.1 AA diff highlighting with non-color strikethrough & VoiceOver summaries
//  - O(1) target duration slider, pinned-raw undoable pass history, and optional
//    on-device Apple Intelligence tightening on iOS 26
//

import Foundation
import SwiftUI
import UIKit

enum IOSRambleReviewPane: String, CaseIterable, Identifiable {
    case formatted
    case diff
    case raw

    var id: String { rawValue }

    var label: String {
        switch self {
        case .formatted: return "Script"
        case .diff: return "Diff"
        case .raw: return "Raw"
        }
    }
}

struct IOSRambleSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss

    @Bindable var model: AppModel
    let initialPresetID: CreatorPresetID
    let initialSeedText: String
    let previewInitialTranscript: String?
    let onRequestStartSession: (() -> Void)?

    @State private var capture = IOSRambleCaptureController()
    @State private var phase: RambleCapturePhase
    @State private var session: RambleDraftSession
    @State private var selectedPane: IOSRambleReviewPane
    @State private var isEditorFocused = false
    @State private var manualEditDebounceTask: Task<Void, Never>?

    @State private var refinementTask: Task<Void, Never>?
    @State private var refinementGeneration = 0
    @State private var isRefining = false
    @State private var refinementError: String?

    @State private var showDiscardConfirmation = false
    @State private var showRecordAgainConfirmation = false
    @State private var isSavingOrStarting = false
    @State private var foldLayout: PromptFoldLayout?

    private let refinementService = RambleRefinementService()

    init(
        model: AppModel,
        initialPresetID: CreatorPresetID? = nil,
        initialSeedText: String = "",
        previewInitialTranscript: String? = nil,
        previewInitialPane: IOSRambleReviewPane = .formatted,
        onRequestStartSession: (() -> Void)? = nil
    ) {
        self.model = model
        let resolvedPreset = initialPresetID ?? model.activePreset?.id ?? .shortsReels
        self.initialPresetID = resolvedPreset
        self.initialSeedText = initialSeedText
        self.previewInitialTranscript = previewInitialTranscript
        self.onRequestStartSession = onRequestStartSession

        let seeded = (previewInitialTranscript ?? initialSeedText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let initialFormat = RambleTargetFormat(
            presetID: resolvedPreset,
            baselineWPM: model.calibratedBaselineWPM
        )
        let initialOptions = RambleCleanupOptions(localeIdentifier: model.speechLocaleIdentifier)

        _phase = State(initialValue: seeded.isEmpty ? .idle : .review)
        _selectedPane = State(initialValue: previewInitialPane)
        _session = State(
            initialValue: RambleDraftSession(
                rawTranscript: seeded,
                format: initialFormat,
                options: initialOptions
            )
        )
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var onDeviceSpeechReady: Bool {
        IOSRambleCaptureController.supportsOnDeviceRecognition(
            localeIdentifier: model.speechLocaleIdentifier
        )
    }

    private var appleAIAvailability: RambleAIAvailability {
        AppleIntelligenceAvailabilityFacade.checkAvailability(
            localeIdentifier: model.speechLocaleIdentifier
        )
    }

    private var hasUnsavedDraft: Bool {
        !capture.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || session.canSaveOrStart
    }

    private var isCaptureBusy: Bool {
        capture.isRecording || capture.isStarting || capture.isFinalizing || isSavingOrStarting
    }

    var body: some View {
        GeometryReader { geometry in
            let useSideBySide = geometry.size.width >= 680 && !dynamicTypeSize.isAccessibilitySize

            Group {
                if let fold = foldLayout {
                    foldedContent(fold, useSideBySide: useSideBySide)
                } else {
                    standardContent(useSideBySide: useSideBySide)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvasBackground.ignoresSafeArea())
        }
        .background {
            // Measure folding hinge ignoring keyboard so the split stays stable while editing.
            GeometryReader { proxy in
                let fold = PromptFoldLayout.current(in: proxy)
                Color.clear
                    .onChange(of: fold, initial: true) { _, nextFold in
                        foldLayout = nextFold
                    }
            }
            .ignoresSafeArea(.keyboard)
        }
        .preferredColorScheme(model.appAppearance.colorScheme)
        .interactiveDismissDisabled(capture.isStarting || capture.isRecording || capture.isFinalizing || hasUnsavedDraft)
        .onChange(of: scenePhase) { _, newPhase in
            // Pause ONLY on .background — never on .inactive, which fires during
            // system Microphone / Speech Recognition permission alerts.
            if newPhase == .background, capture.isRecording {
                Task { @MainActor in
                    await capture.pause()
                    phase = .paused
                }
            }
        }
        .onChange(of: selectedPane) { _, _ in
            // Keep keyboard unfocused across segment switches so diff inspection isn't occluded.
            isEditorFocused = false
        }
        .onDisappear {
            refinementTask?.cancel()
            manualEditDebounceTask?.cancel()
            // Only tear down if this sheet still owns an active capture session so
            // dismissing into PromptSessionView never deactivates CaptureController's AVAudioSession.
            if capture.state.isActiveSession {
                Task { @MainActor in
                    await capture.cancel()
                }
            }
        }
        .confirmationDialog(
            "Discard this voice ramble?",
            isPresented: $showDiscardConfirmation,
            titleVisibility: .visible
        ) {
            Button("Discard Ramble", role: .destructive) {
                refinementTask?.cancel()
                manualEditDebounceTask?.cancel()
                Task { @MainActor in
                    await capture.cancel()
                    dismiss()
                }
            }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("Your recorded transcript and formatted draft haven't been saved to your library yet.")
        }
        .confirmationDialog(
            "Start a new voice ramble?",
            isPresented: $showRecordAgainConfirmation,
            titleVisibility: .visible
        ) {
            Button("Start Over", role: .destructive) {
                Task { @MainActor in
                    await resetForFreshTake(autoStart: true)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Starting over will replace the current ramble transcript and formatted script.")
        }
    }

    // MARK: - Standard & Foldable Layout Shells

    private func standardContent(useSideBySide: Bool) -> some View {
        VStack(spacing: 0) {
            headerBar
            targetControlBar

            if let banner = activeStatusBanner {
                statusBanner(banner)
            }

            Group {
                if phase == .review {
                    reviewStage(useSideBySide: useSideBySide)
                } else {
                    captureStage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            footerBar
        }
    }

    private func foldedContent(_ fold: PromptFoldLayout, useSideBySide: Bool) -> some View {
        ZStack {
            switch fold.posture {
            case .tabletop:
                VStack(spacing: 0) {
                    headerBar
                    if phase == .review {
                        reviewStage(useSideBySide: useSideBySide)
                    } else {
                        captureStage
                    }
                }
                .frame(width: fold.stage.width, height: fold.stage.height)
                .position(x: fold.stage.midX, y: fold.stage.midY)

                VStack(spacing: 0) {
                    ScrollView {
                        VStack(spacing: 0) {
                            targetControlBar
                            if let banner = activeStatusBanner {
                                statusBanner(banner)
                            }
                        }
                    }
                    footerBar
                }
                .frame(width: fold.controls.width, height: fold.controls.height)
                .position(x: fold.controls.midX, y: fold.controls.midY)

            case .book:
                VStack(spacing: 0) {
                    headerBar
                    if phase == .review {
                        rawDiffCard
                            .padding(12)
                    } else {
                        captureStage
                    }
                }
                .frame(width: fold.stage.width, height: fold.stage.height)
                .position(x: fold.stage.midX, y: fold.stage.midY)

                VStack(spacing: 0) {
                    targetControlBar
                    if let banner = activeStatusBanner {
                        statusBanner(banner)
                    }
                    if phase == .review {
                        cleanupToolbar
                        formattedEditorCard
                            .padding(12)
                    } else {
                        Spacer(minLength: 0)
                    }
                    footerBar
                }
                .frame(width: fold.controls.width, height: fold.controls.height)
                .position(x: fold.controls.midX, y: fold.controls.midY)
            }
        }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.and.mic")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accentText)
                Text("Ramble to Script")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                Circle()
                    .fill(onDeviceSpeechReady ? palette.statusSuccess : palette.statusWarning)
                    .frame(width: 7, height: 7)
                Text(onDeviceSpeechReady ? "On-Device" : "Offline Setup")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(onDeviceSpeechReady ? palette.statusSuccess : palette.statusWarning)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(palette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.borderSubtle, lineWidth: 1))
            .accessibilityLabel(onDeviceSpeechReady
                                ? "100 percent offline on-device speech recognition ready"
                                : "On-device speech model needs download in iOS Settings")

            Button {
                handleCloseTapped()
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 30, height: 30)
                    .background(palette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(palette.borderSubtle, lineWidth: 1))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Ramble to Script")
            .accessibilityIdentifier("iosRambleCloseButton")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(palette.elevatedSurface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    // MARK: - Target Preset & O(1) Runtime Estimator Bar

    private var targetControlBar: some View {
        let estimate = session.runtime
        let preset = session.format.preset

        return VStack(spacing: 10) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(CreatorPreset.all) { item in
                        Button {
                            session.selectPreset(item.id, baselineWPM: model.calibratedBaselineWPM)
                        } label: {
                            let effectiveWPM = model.effectiveTargetWPM(for: item)
                            Label(
                                "\(item.name) · \(RambleTargetFormat.formattedTargetLabel(seconds: RambleTargetFormat.defaultDurationSeconds(for: item.id))) @ \(effectiveWPM) WPM",
                                systemImage: item.systemImage
                            )
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: preset.systemImage)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                        Text(preset.shortName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(palette.textTertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(minHeight: 44)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
                .accessibilityLabel("Creator preset: \(preset.name)")
                .accessibilityIdentifier("iosRamblePresetPicker")

                Spacer(minLength: 6)

                runtimeStatusPill(estimate)
            }

            VStack(spacing: 4) {
                HStack {
                    Text("Target \(RambleTargetFormat.formattedTargetLabel(seconds: session.format.targetDurationSeconds))")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(palette.textSecondary)

                    Spacer()

                    Text(estimate.detailSubtitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(1)
                }

                Slider(
                    value: Binding(
                        get: { Double(session.format.targetDurationSeconds) },
                        set: { session.setTargetDuration(seconds: Int($0.rounded())) }
                    ),
                    in: 15...600,
                    step: 15
                )
                .tint(palette.accent)
                .accessibilityLabel("Target duration")
                .accessibilityValue(RambleTargetFormat.formattedTargetLabel(seconds: session.format.targetDurationSeconds))
                .accessibilityIdentifier("iosRambleTargetSlider")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(palette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    private func runtimeStatusPill(_ estimate: RambleRuntimeEstimate) -> some View {
        let style: (fg: Color, bg: Color, border: Color, icon: String) = {
            switch estimate.fitStatus {
            case .empty:
                return (palette.textSecondary, palette.surfaceHover, palette.borderSubtle, "clock")
            case .underTarget:
                return (palette.accentText, palette.accentSubtle, palette.accent.opacity(0.4), "checkmark.circle")
            case .fits:
                return (palette.statusSuccess, palette.surfaceHover, palette.statusSuccess.opacity(0.45), "checkmark.circle.fill")
            case .slightlyOver:
                return (palette.diffFillerText, palette.diffFillerBackground, palette.diffFillerText.opacity(0.35), "exclamationmark.triangle.fill")
            case .overBudget:
                return (palette.diffFalseStartText, palette.diffFalseStartBackground, palette.diffFalseStartText.opacity(0.35), "exclamationmark.octagon.fill")
            }
        }()

        return HStack(spacing: 5) {
            Image(systemName: style.icon)
                .font(.caption.weight(.semibold))
            Text(estimate.badgeText)
                .font(.caption.monospacedDigit().weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(style.fg)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(style.bg, in: Capsule())
        .overlay(Capsule().strokeBorder(style.border, lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(estimate.accessibilitySummary)
        .accessibilityIdentifier("iosRambleRuntimeBadge")
    }

    // MARK: - Status Banner

    private var activeStatusBanner: (message: String, isError: Bool)? {
        if let err = capture.errorMessage {
            return (err, true)
        }
        if let err = refinementError {
            return (err, true)
        }
        if !onDeviceSpeechReady && phase != .review {
            return (
                "Offline speech recognition isn't downloaded for \(model.speechLocaleIdentifier). Download it in iOS Settings › General › Keyboard › Dictation Languages, or paste a draft below.",
                false
            )
        }
        return nil
    }

    private func statusBanner(_ banner: (message: String, isError: Bool)) -> some View {
        HStack(spacing: 8) {
            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.subheadline)
                .foregroundStyle(banner.isError ? palette.diffFalseStartText : palette.diffFillerText)
            Text(banner.message)
                .font(.caption)
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if refinementError != nil {
                Button("Dismiss") {
                    refinementError = nil
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.accentText)
                .frame(minWidth: 44, minHeight: 44)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(banner.isError ? palette.diffFalseStartBackground : palette.diffFillerBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    // MARK: - Phase 1: Offline Voice Capture Stage

    private var captureStage: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 10) {
                    IOSRambleWaveformView(
                        audioLevels: capture.audioLevels,
                        isRecording: capture.isRecording,
                        accentColor: capture.isRecording ? palette.recordActionFill : palette.accent,
                        borderColor: palette.borderSubtle,
                        reduceMotion: reduceMotion
                    )
                    .frame(height: 64)
                    .padding(.horizontal, 8)

                    HStack(spacing: 10) {
                        IOSRambleElapsedTimerLabel(
                            capture: capture,
                            palette: palette
                        )

                        if let inputName = capture.activeInputName, !inputName.isEmpty {
                            Label(inputName, systemImage: "mic.fill")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    captureActionButtons
                }
                .padding(16)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )

                // Live transcript card
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(capture.isRecording ? "LIVE TRANSCRIPT (ON-DEVICE)" : "VOICE NOTES")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(palette.textTertiary)
                        Spacer()
                        let wordCount = capture.liveTranscript.split(whereSeparator: \.isWhitespace).count
                        if wordCount > 0 {
                            Text("\(wordCount) words")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(palette.textTertiary)
                        }
                    }

                    if capture.liveTranscript.isEmpty {
                        Text("Speak naturally — pauses, filler words, and restarts are fine. Dante cleans your ramble into an easy-to-read teleprompter script 100% offline.")
                            .font(.body)
                            .foregroundStyle(palette.textTertiary)
                            .frame(maxWidth: .infinity, minHeight: 110, alignment: .topLeading)
                    } else {
                        Text(capture.liveTranscript)
                            .font(.body)
                            .foregroundStyle(palette.textPrimary)
                            .frame(maxWidth: .infinity, minHeight: 110, alignment: .topLeading)
                            .textSelection(.enabled)
                    }
                }
                .padding(16)
                .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )

                if !capture.isRecording && !capture.isStarting && !capture.isFinalizing {
                    Button {
                        if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !clip.isEmpty {
                            session.loadCapturedTranscript(clip)
                            phase = .review
                        } else {
                            phase = .review
                            selectedPane = .formatted
                        }
                    } label: {
                        Label("Format Clipboard or Type Draft Instead", systemImage: "doc.on.clipboard")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.accentText)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("iosRamblePasteDraftButton")
                }
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var captureActionButtons: some View {
        HStack(spacing: 12) {
            if capture.isRecording {
                Button {
                    Task { @MainActor in
                        await capture.pause()
                        phase = .paused
                    }
                } label: {
                    Label("Pause", systemImage: "pause.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("iosRamblePauseButton")

                Button {
                    Task { @MainActor in
                        await finishCaptureAndFormat()
                    }
                } label: {
                    Label("Finish & Format", systemImage: "wand.and.stars")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(palette.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("iosRambleFinishButton")
            } else if capture.isPaused {
                Button {
                    Task { @MainActor in
                        await capture.resume()
                        if capture.isRecording {
                            phase = .recording
                        }
                    }
                } label: {
                    Label("Resume", systemImage: "mic.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(palette.recordActionFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("iosRambleResumeButton")

                Button {
                    Task { @MainActor in
                        await finishCaptureAndFormat()
                    }
                } label: {
                    Label("Format Script", systemImage: "wand.and.stars")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(palette.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(capture.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(capture.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.5 : 1)
                .accessibilityIdentifier("iosRambleFormatPausedButton")
            } else if capture.isStarting || capture.isFinalizing {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(capture.isFinalizing ? "Finalizing offline transcript…" : "Starting on-device microphone…")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                }
                .frame(maxWidth: .infinity, minHeight: 48)
            } else {
                Button {
                    Task { @MainActor in
                        await startCapture()
                    }
                } label: {
                    Label("Start Voice Ramble", systemImage: "mic.fill")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(palette.recordActionFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("iosRambleStartButton")
            }
        }
    }

    // MARK: - Phase 2: Review, Diff & Refine Stage

    private func reviewStage(useSideBySide: Bool) -> some View {
        VStack(spacing: 0) {
            cleanupToolbar

            if useSideBySide {
                HStack(spacing: 12) {
                    rawDiffCard
                    formattedEditorCard
                }
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    Picker("Review View", selection: $selectedPane) {
                        ForEach(IOSRambleReviewPane.allCases) { pane in
                            Text(pane.label).tag(pane)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .accessibilityIdentifier("iosRamblePanePicker")

                    Group {
                        switch selectedPane {
                        case .formatted:
                            formattedEditorCard
                        case .diff:
                            rawDiffCard
                        case .raw:
                            rawTranscriptCard
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private var cleanupToolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                cleanupToggleChip(
                    title: "Fillers",
                    isOn: session.options.stripFillerWords,
                    id: "iosRambleToggleFillers"
                ) {
                    var next = session.options
                    next.stripFillerWords.toggle()
                    session.updateCleanupOptions(next, changeLabel: next.stripFillerWords ? "Removed Fillers" : "Kept Fillers")
                }

                cleanupToggleChip(
                    title: "False Starts",
                    isOn: session.options.collapseFalseStarts,
                    id: "iosRambleToggleFalseStarts"
                ) {
                    var next = session.options
                    next.collapseFalseStarts.toggle()
                    session.updateCleanupOptions(next, changeLabel: next.collapseFalseStarts ? "Collapsed False Starts" : "Kept False Starts")
                }

                cleanupToggleChip(
                    title: "Line Breaks",
                    isOn: session.options.breakIntoTeleprompterLines,
                    id: "iosRambleToggleLineBreaks"
                ) {
                    var next = session.options
                    next.breakIntoTeleprompterLines.toggle()
                    session.updateCleanupOptions(next, changeLabel: next.breakIntoTeleprompterLines ? "Applied Teleprompter Wrapping" : "Removed Line Wrapping")
                }

                cleanupToggleChip(
                    title: "[cues]",
                    isOn: session.options.insertStageCues,
                    id: "iosRambleToggleCues"
                ) {
                    var next = session.options
                    next.insertStageCues.toggle()
                    session.updateCleanupOptions(next, changeLabel: next.insertStageCues ? "Added Pacing Cues" : "Removed Pacing Cues")
                }

                Divider().frame(height: 22)

                Button {
                    isEditorFocused = false
                    session.undoPass()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle((session.history.canUndo || session.hasUncommittedManualEdits) ? palette.textPrimary : palette.textTertiary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!session.history.canUndo && !session.hasUncommittedManualEdits)
                .accessibilityLabel("Undo cleanup pass")
                .accessibilityIdentifier("iosRambleUndoPassButton")

                Button {
                    isEditorFocused = false
                    session.redoPass()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(session.history.canRedo ? palette.textPrimary : palette.textTertiary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!session.history.canRedo)
                .accessibilityLabel("Redo cleanup pass")
                .accessibilityIdentifier("iosRambleRedoPassButton")

                Button {
                    isEditorFocused = false
                    session.restoreRaw()
                } label: {
                    Text("Raw")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(session.rawTranscript.isEmpty || session.history.isAtRaw)
                .accessibilityLabel("Restore raw transcript")
                .accessibilityIdentifier("iosRambleRestoreRawButton")

                tightenMenuButton
            }
            .padding(.horizontal, 14)
        }
        .padding(.vertical, 4)
        .background(palette.elevatedSurface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    private func cleanupToggleChip(
        title: String,
        isOn: Bool,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.caption)
                Text(title)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(isOn ? palette.accentText : palette.textSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isOn ? palette.accentSubtle : palette.surface, in: Capsule())
            .overlay(
                Capsule().strokeBorder(isOn ? palette.accent.opacity(0.45) : palette.borderSubtle, lineWidth: 1)
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityIdentifier(id)
    }

    private var tightenMenuButton: some View {
        Menu {
            Button {
                isEditorFocused = false
                _ = session.applyDeterministicTighten()
            } label: {
                Label("Deterministic Tighten (Offline)", systemImage: "scissors")
            }

            if appleAIAvailability == .available {
                Button {
                    isEditorFocused = false
                    runAppleIntelligenceTighten()
                } label: {
                    Label("Apple Intelligence Tighten (On-Device)", systemImage: "sparkles")
                }
            }

            if model.geminiEnabled {
                Button {
                    isEditorFocused = false
                    runGeminiTighten()
                } label: {
                    Label("Gemini AI Tighten (\(model.geminiProviderMode.shortLabel))", systemImage: "sparkles.rectangle.stack")
                }
            }
        } label: {
            HStack(spacing: 5) {
                if isRefining {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "wand.and.stars")
                        .font(.caption.weight(.semibold))
                }
                Text(isRefining ? "Tightening…" : "Tighten")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(palette.accentText)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(palette.accentSubtle, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.accent.opacity(0.45), lineWidth: 1))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .disabled(isRefining || !session.canSaveOrStart)
        .accessibilityIdentifier("iosRambleTightenMenu")
    }

    // MARK: - Cards (Diff, Formatted Editor, Raw)

    private var rawDiffCard: some View {
        let summary = session.transformation.summary
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("CLEANUP DIFF")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.textTertiary)
                Spacer()
                diffLegendBadge(
                    icon: "waveform.slash",
                    label: "\(summary.fillersRemovedCount) fillers",
                    textColor: palette.diffFillerText,
                    bgColor: palette.diffFillerBackground,
                    underlined: false
                )
                diffLegendBadge(
                    icon: "arrow.uturn.backward.circle",
                    label: "\(summary.falseStartsCollapsedCount) restarts",
                    textColor: palette.diffFalseStartText,
                    bgColor: palette.diffFalseStartBackground,
                    underlined: true
                )
            }

            ScrollView {
                if session.transformation.rawDiffSegments.isEmpty {
                    Text("Record a ramble to preview removed filler words and collapsed false starts.")
                        .font(.body)
                        .foregroundStyle(palette.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(buildAccessibleDiffAttributedString(session.transformation.rawDiffSegments))
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .accessibilityLabel("Cleanup diff")
                        .accessibilityValue(buildVoiceOverDiffSummary(summary: summary, segments: session.transformation.rawDiffSegments))
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func diffLegendBadge(
        icon: String,
        label: String,
        textColor: Color,
        bgColor: Color,
        underlined: Bool
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
            Text(label)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .strikethrough(true, color: textColor)
                .underline(underlined, color: textColor)
        }
        .foregroundStyle(textColor)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(bgColor, in: Capsule())
    }

    private var formattedEditorCard: some View {
        let draftBinding = Binding<String>(
            get: { session.editableText },
            set: { updated in
                session.applyManualEdit(updated)
                scheduleManualEditHistoryCommit()
            }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("TELEPROMPTER SCRIPT")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.textTertiary)
                Spacer()
                Text(session.history.currentRevision.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
            }

            BracketHighlightingTextEditor(
                text: draftBinding,
                isFocused: $isEditorFocused,
                accessibilityLabel: "Formatted teleprompter script",
                accessibilityIdentifier: "iosRambleFormattedEditor"
            )
            .frame(maxWidth: .infinity, minHeight: 220, maxHeight: .infinity)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var rawTranscriptCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("RAW TRANSCRIPT (PINNED BASELINE)")
                .font(.caption2.weight(.bold))
                .foregroundStyle(palette.textTertiary)

            ScrollView {
                Text(session.rawTranscript.isEmpty ? "No raw transcript recorded yet." : session.rawTranscript)
                    .font(.body)
                    .foregroundStyle(session.rawTranscript.isEmpty ? palette.textTertiary : palette.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func buildAccessibleDiffAttributedString(_ segments: [RambleRawSegment]) -> AttributedString {
        var result = AttributedString()
        for segment in segments {
            var part = AttributedString(segment.text)
            switch segment.status {
            case .kept:
                part.foregroundColor = palette.textPrimary
            case .normalized:
                part.foregroundColor = palette.accentText
            case .removedFiller:
                part.foregroundColor = palette.diffFillerText
                part.backgroundColor = palette.diffFillerBackground
                part.swiftUI.strikethroughStyle = .single
            case .removedFalseStart:
                part.foregroundColor = palette.diffFalseStartText
                part.backgroundColor = palette.diffFalseStartBackground
                part.swiftUI.strikethroughStyle = .single
                part.swiftUI.underlineStyle = .single
            }
            result.append(part)
        }
        return result
    }

    private func buildVoiceOverDiffSummary(
        summary: RambleEditSummary,
        segments: [RambleRawSegment]
    ) -> String {
        let header = "Removed \(summary.fillersRemovedCount) fillers and \(summary.falseStartsCollapsedCount) false starts. "
        let detail = segments.map { segment -> String in
            switch segment.status {
            case .kept, .normalized:
                return segment.text
            case .removedFiller:
                return " [removed filler: \(segment.text)] "
            case .removedFalseStart:
                return " [removed false start: \(segment.text)] "
            }
        }.joined()
        return header + detail
    }

    // MARK: - Footer Action Bar

    private var footerBar: some View {
        let canCommit = session.canSaveOrStart && !isCaptureBusy && !isRefining

        return HStack(spacing: 10) {
            if phase == .review {
                Button {
                    isEditorFocused = false
                    showRecordAgainConfirmation = true
                } label: {
                    Image(systemName: "mic.badge.plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 44, height: 44)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(isCaptureBusy || isRefining)
                .accessibilityLabel("Record again")
                .accessibilityIdentifier("iosRambleRecordAgainButton")
            }

            Button {
                Task { @MainActor in
                    await saveAndOptionallyStart(startImmediately: false)
                }
            } label: {
                Text("Save Draft")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(canCommit ? palette.textPrimary : palette.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canCommit)
            .accessibilityIdentifier("iosRambleSaveDraftButton")

            Button {
                Task { @MainActor in
                    await saveAndOptionallyStart(startImmediately: true)
                }
            } label: {
                Label("Load & Start", systemImage: "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(
                        canCommit ? palette.accent : palette.accent.opacity(0.35),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canCommit)
            .accessibilityIdentifier("iosRambleLoadAndStartButton")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(palette.elevatedSurface)
        .overlay(alignment: .top) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    // MARK: - Actions

    private func startCapture() async {
        isEditorFocused = false
        refinementError = nil
        phase = .recording
        await capture.start(
            localeIdentifier: model.speechLocaleIdentifier,
            preferredAudioInputUID: model.preferredAudioInputUID
        )
        if !capture.isRecording {
            phase = .idle
        }
    }

    private func finishCaptureAndFormat() async {
        phase = .finalizing
        let raw = await capture.stopAndFinalize(notifyOthers: true)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            session.loadCapturedTranscript(trimmed)
            phase = .review
        } else {
            phase = .idle
        }
    }

    private func resetForFreshTake(autoStart: Bool) async {
        refinementTask?.cancel()
        manualEditDebounceTask?.cancel()
        refinementError = nil
        await capture.reset()
        session = RambleDraftSession(
            rawTranscript: "",
            format: session.format,
            options: session.options
        )
        phase = .idle
        if autoStart {
            await startCapture()
        }
    }

    private func runAppleIntelligenceTighten() {
        refinementTask?.cancel()
        refinementGeneration &+= 1
        let expectedGeneration = refinementGeneration
        let draftSnapshot = session.editableText
        let formatSnapshot = session.format
        let optionsSnapshot = session.options

        isRefining = true
        refinementError = nil

        refinementTask = Task { @MainActor in
            defer {
                if refinementGeneration == expectedGeneration {
                    isRefining = false
                }
            }
            do {
                let tightened = try await refinementService.tightenWithAppleIntelligence(
                    text: draftSnapshot,
                    format: formatSnapshot,
                    options: optionsSnapshot
                )
                guard !Task.isCancelled, refinementGeneration == expectedGeneration else { return }
                let applied = session.applyRefinedScript(
                    tightened,
                    label: "Apple Intelligence Tighten",
                    source: .appleIntelligence
                )
                if !applied {
                    refinementError = "Apple Intelligence returned the same draft without shortening it."
                }
            } catch {
                guard !Task.isCancelled, refinementGeneration == expectedGeneration else { return }
                refinementError = error.localizedDescription
            }
        }
    }

    private func runGeminiTighten() {
        session.commitManualEditsIfNeeded()
        refinementTask?.cancel()
        refinementGeneration &+= 1
        let expectedGeneration = refinementGeneration
        let draftSnapshot = session.editableText
        let formatSnapshot = session.format
        let optionsSnapshot = session.options
        let geminiSnapshot = model.geminiSettingsSnapshot

        isRefining = true
        refinementError = nil

        refinementTask = Task { @MainActor in
            defer {
                if refinementGeneration == expectedGeneration {
                    isRefining = false
                }
            }
            do {
                let tightened = try await refinementService.tightenWithGemini(
                    text: draftSnapshot,
                    format: formatSnapshot,
                    options: optionsSnapshot,
                    snapshot: geminiSnapshot
                )
                guard !Task.isCancelled, refinementGeneration == expectedGeneration else { return }
                let applied = session.applyRefinedScript(
                    tightened,
                    label: "Gemini AI Tighten",
                    source: .gemini
                )
                if !applied {
                    refinementError = "Gemini returned the same draft without shortening it."
                }
            } catch {
                guard !Task.isCancelled, refinementGeneration == expectedGeneration else { return }
                refinementError = error.localizedDescription
            }
        }
    }

    private func scheduleManualEditHistoryCommit() {
        manualEditDebounceTask?.cancel()
        manualEditDebounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            session.commitManualEditsIfNeeded()
        }
    }

    private func saveAndOptionallyStart(startImmediately: Bool) async {
        guard session.canSaveOrStart, !isSavingOrStarting else { return }
        isSavingOrStarting = true
        isEditorFocused = false
        refinementTask?.cancel()
        manualEditDebounceTask?.cancel()
        session.commitManualEditsIfNeeded()

        // Guarantee complete audio teardown BEFORE PromptSessionView / CaptureController starts.
        if capture.state.isActiveSession {
            _ = await capture.stopAndFinalize(notifyOthers: !startImmediately)
        } else {
            await capture.cancel()
        }

        let finalText = session.editableText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RambleRuntimeEstimate.measure(text: finalText, format: session.format).spokenWordCount > 0 else {
            isSavingOrStarting = false
            return
        }

        let title = RambleScriptEngine.deriveTitle(from: finalText)
        let preset = session.format.preset
        let customWPM = session.format.targetWPM

        model.createNewScript(
            title: title,
            text: finalText,
            presetID: preset.id,
            targetWPM: customWPM
        )

        if startImmediately {
            model.apply(preset: preset, preserveScriptTargetWPM: true)
            onRequestStartSession?()
        }

        dismiss()
    }

    private func handleCloseTapped() {
        isEditorFocused = false
        if hasUnsavedDraft {
            showDiscardConfirmation = true
        } else {
            Task { @MainActor in
                await capture.cancel()
                dismiss()
            }
        }
    }
}

// MARK: - Isolated 20 Hz Leaf Subviews

private struct IOSRambleWaveformView: View {
    let audioLevels: RambleAudioLevelStore
    let isRecording: Bool
    let accentColor: Color
    let borderColor: Color
    let reduceMotion: Bool

    var body: some View {
        Group {
            if reduceMotion {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accentColor.opacity(isRecording ? max(0.25, Double(audioLevels.peakLevel)) : 0.14))
                    .frame(height: 16)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(borderColor, lineWidth: 1)
                    )
            } else {
                GeometryReader { proxy in
                    let levels = audioLevels.levels
                    let count = max(1, levels.count)
                    let spacing: CGFloat = 3
                    let barWidth = max(2, (proxy.size.width - CGFloat(count - 1) * spacing) / CGFloat(count))
                    HStack(alignment: .center, spacing: spacing) {
                        ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                            let height = max(6, CGFloat(level) * proxy.size.height)
                            Capsule()
                                .fill(isRecording ? accentColor : accentColor.opacity(0.32))
                                .frame(width: barWidth, height: height)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct IOSRambleElapsedTimerLabel: View {
    let capture: IOSRambleCaptureController
    let palette: DantePalette

    private var formattedTime: String {
        let total = max(0, capture.displayedElapsedSeconds)
        let minutes = total / 60
        let seconds = total % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(capture.isRecording ? palette.recordActionFill : (capture.isPaused ? palette.statusWarning : palette.textTertiary.opacity(0.45)))
                .frame(width: 8, height: 8)
            Text(formattedTime)
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(palette.textPrimary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(capture.isRecording ? "Recording elapsed \(formattedTime)" : (capture.isPaused ? "Paused at \(formattedTime)" : "Ready to record"))
    }
}
