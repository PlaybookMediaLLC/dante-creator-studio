//
//  RambleCaptureSheet.swift
//  Dante for Creators (macOS)
//
//  Voice-first "Ramble -> Teleprompter Script" studio sheet:
//  - 100% offline speech capture (LocalSpeechEngine or Apple On-Device Speech)
//  - Leaf-isolated waveform & elapsed timer (zero 20 Hz editor invalidations)
//  - Side-by-side raw diff & editable HighlightingTextEditor with [bracket] cues
//  - O(1) target duration slider, undoable pass history, and optional AI tightening
//

import AppKit
import Foundation
import SwiftUI

struct RambleCaptureSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    @Bindable var settings: NotchSettings
    let initialPresetID: CreatorPresetID
    let previewTranscript: String?
    let onSaveScript: (_ title: String, _ text: String, _ preset: CreatorPreset, _ targetWPM: Int, _ startImmediately: Bool) -> Bool
    let onOpenSpeechModelsSettings: () -> Void
    let onDismiss: () -> Void

    @State private var dictation = DictationManager()
    @State private var phase: RambleCapturePhase = .idle
    @State private var committedPrefix: String = ""
    @State private var liveRawTranscript: String = ""
    @State private var accumulatedElapsedSeconds: TimeInterval = 0
    @State private var segmentStartedAt: Date?

    @State private var session: RambleDraftSession
    @State private var editorCaretPosition: Int = 0
    @State private var manualEditDebounceTask: Task<Void, Never>?
    @State private var startPollTask: Task<Void, Never>?

    @State private var refinementTask: Task<Void, Never>?
    @State private var refinementGeneration: Int = 0
    @State private var isRefining: Bool = false
    @State private var refinementError: String?

    @State private var showDiscardConfirmation: Bool = false
    @State private var pendingRecordAgainConfirmation: Bool = false

    private let refinementService = RambleRefinementService()

    init(
        settings: NotchSettings,
        initialPresetID: CreatorPresetID = .shortsReels,
        previewTranscript: String? = nil,
        onSaveScript: @escaping (_ title: String, _ text: String, _ preset: CreatorPreset, _ targetWPM: Int, _ startImmediately: Bool) -> Bool,
        onOpenSpeechModelsSettings: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.settings = settings
        self.initialPresetID = initialPresetID
        self.previewTranscript = previewTranscript
        self.onSaveScript = onSaveScript
        self.onOpenSpeechModelsSettings = onOpenSpeechModelsSettings
        self.onDismiss = onDismiss

        let initialFormat = RambleTargetFormat(
            presetID: initialPresetID,
            baselineWPM: settings.calibratedBaselineWPM
        )
        let initialOptions = RambleCleanupOptions(localeIdentifier: settings.speechLocale)
        let seeded = previewTranscript ?? ""
        _liveRawTranscript = State(initialValue: seeded)
        _committedPrefix = State(initialValue: seeded)
        _phase = State(initialValue: seeded.isEmpty ? .idle : .review)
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

    private var offlineStatus: DictationOfflineSpeechStatus {
        DictationManager.offlineSpeechStatus(for: settings)
    }

    private var appleAIAvailability: RambleAIAvailability {
        AppleIntelligenceAvailabilityFacade.checkAvailability(localeIdentifier: settings.speechLocale)
    }

    private var isLocalLLMReady: Bool {
        guard settings.rambleLocalLLMEnabled else { return false }
        let policy: LocalLLMEndpointPolicy = settings.rambleLocalLLMAllowLAN ? .loopbackAndPrivateLAN : .loopbackOnly
        if case .success = LocalLLMEndpointValidator.validate(settings.rambleLocalLLMEndpoint, policy: policy),
           case .success = LocalLLMEndpointValidator.validateModelName(settings.rambleLocalLLMModel) {
            return true
        }
        return false
    }

    private var isCaptureBusy: Bool {
        dictation.isRecording || dictation.isStarting || dictation.isFinalizing
    }

    private var hasUnsavedContent: Bool {
        !liveRawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || session.canSaveOrStart
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            targetControlBar

            if let bannerMessage = activeStatusBanner {
                statusBanner(bannerMessage)
            }

            Group {
                if phase == .review {
                    reviewDiffStage
                } else {
                    captureStage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            footerBar
        }
        .background(palette.canvasBackground)
        .frame(minWidth: 700, idealWidth: 820, maxWidth: 960, minHeight: 500, idealHeight: 600, maxHeight: 740)
        .preferredColorScheme(settings.appAppearance.colorScheme)
        .onDisappear {
            startPollTask?.cancel()
            refinementTask?.cancel()
            manualEditDebounceTask?.cancel()
            dictation.stop()
        }
        .confirmationDialog(
            "Discard this voice ramble?",
            isPresented: $showDiscardConfirmation,
            titleVisibility: .visible
        ) {
            Button("Discard Ramble", role: .destructive) {
                startPollTask?.cancel()
                refinementTask?.cancel()
                dictation.stop()
                onDismiss()
                dismiss()
            }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("Your recorded transcript and formatted draft haven't been saved to your library yet.")
        }
        .confirmationDialog(
            "Start a new voice ramble?",
            isPresented: $pendingRecordAgainConfirmation,
            titleVisibility: .visible
        ) {
            Button("Start Over", role: .destructive) {
                resetForNewRamble(autoRecord: true)
            }
            Button("Append More Voice") {
                resumeCaptureFromReview()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can replace your current draft or keep it and record additional voice notes.")
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.and.mic")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.accentText)
                Text("Studio")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                Text("Ramble → Script")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
            }

            // Offline engine badge
            HStack(spacing: 5) {
                Image(systemName: offlineStatus.isOfflineReady ? "lock.shield.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text(offlineStatus.badgeLabel)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(offlineStatus.isOfflineReady ? palette.accentText : palette.diffFillerText)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                offlineStatus.isOfflineReady ? palette.accentSubtle : palette.diffFillerBackground,
                in: Capsule()
            )

            Spacer()

            // Live runtime badge
            runtimePill

            Button {
                requestClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(palette.surface, in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
            .accessibilityLabel("Close Ramble to Script")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(palette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    private var runtimePill: some View {
        let est = session.runtime
        let (fg, bg): (Color, Color) = {
            switch est.fitStatus {
            case .empty:
                return (palette.textSecondary, palette.surfaceHover)
            case .fits:
                return (palette.statusSuccess, palette.statusSuccess.opacity(0.14))
            case .underTarget:
                return (palette.accentText, palette.accentSubtle)
            case .slightlyOver:
                return (palette.diffFillerText, palette.diffFillerBackground)
            case .overBudget:
                return (palette.diffFalseStartText, palette.diffFalseStartBackground)
            }
        }()

        return HStack(spacing: 5) {
            Image(systemName: est.fitStatus == .fits ? "checkmark.circle.fill" : "timer")
                .font(.system(size: 10, weight: .semibold))
            Text(est.badgeText)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(bg, in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(est.accessibilitySummary)
        .accessibilityIdentifier("rambleRuntimeBadge")
    }

    // MARK: - Target Format & Duration Bar

    private var targetControlBar: some View {
        HStack(spacing: 14) {
            Menu {
                ForEach(CreatorPreset.all) { preset in
                    Button {
                        session.selectPreset(preset.id, baselineWPM: settings.calibratedBaselineWPM)
                    } label: {
                        let defaultDur = RambleTargetFormat.formattedTargetLabel(
                            seconds: preset.targetDurationSeconds ?? RambleTargetFormat.defaultDurationSeconds(for: preset.id)
                        )
                        let effectiveWPM = settings.effectiveTargetWPM(for: preset)
                        Label("\(preset.name) · \(defaultDur) @ \(effectiveWPM) WPM", systemImage: preset.systemImage)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: session.format.preset.systemImage)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.accentText)
                    Text(session.format.pickerLabel)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.textPrimary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(palette.textTertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )

            HStack(spacing: 8) {
                Text("Target")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)

                Slider(
                    value: Binding(
                        get: { Double(session.format.targetDurationSeconds) },
                        set: { session.setTargetDuration(seconds: Int($0.rounded())) }
                    ),
                    in: Double(RambleTargetFormat.minDurationSeconds)...Double(RambleTargetFormat.maxDurationSeconds),
                    step: Double(RambleTargetFormat.durationStepSeconds)
                )
                .frame(minWidth: 130, maxWidth: 220)
                .accessibilityLabel("Target duration")
                .accessibilityValue(session.format.formattedTargetDuration)
                .accessibilityIdentifier("rambleTargetDurationSlider")

                Text(session.format.formattedTargetDuration)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.textPrimary)
                    .frame(width: 40, alignment: .leading)
            }

            Spacer()

            Text(session.runtime.detailSubtitle)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(palette.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(palette.sectionHeaderBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    // MARK: - Banners

    private var activeStatusBanner: String? {
        if let err = dictation.error { return err }
        if let err = refinementError { return err }
        if let notice = session.lastNotice { return notice }
        if session.runtime.hasUnbalancedBrackets {
            return "Tip: An unclosed [bracket] was detected in your script. Close it with ] so Smart Follow doesn't skip spoken words."
        }
        if !offlineStatus.isOfflineReady && phase == .idle {
            return "On-device Apple Speech isn't downloaded for \"\(settings.speechLocale)\". Download a free Local Speech Model in Settings → Speech Models, or paste a rough transcript below."
        }
        return nil
    }

    private func statusBanner(_ message: String) -> some View {
        let isError = dictation.error != nil || refinementError != nil
        return HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isError ? palette.diffFalseStartText : palette.diffFillerText)

            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(2)

            Spacer()

            if dictation.permissionSettingsURL != nil {
                Button("Open System Settings") {
                    dictation.openPermissionSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if !offlineStatus.isOfflineReady || dictation.isOnDeviceRecognitionUnavailable {
                Button("Speech Models Settings") {
                    startPollTask?.cancel()
                    dictation.stop()
                    onOpenSpeechModelsSettings()
                    onDismiss()
                    dismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if refinementError != nil {
                Button("Dismiss") {
                    refinementError = nil
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.textSecondary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(isError ? palette.diffFalseStartBackground : palette.diffFillerBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    // MARK: - Phase 1: Capture / Input Stage

    private var captureStage: some View {
        VStack(spacing: 16) {
            // Mic + Waveform + Elapsed Timer card
            HStack(spacing: 18) {
                Button {
                    toggleRecordOrPause()
                } label: {
                    HStack(spacing: 8) {
                        if dictation.isStarting || dictation.isFinalizing {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: phase == .recording ? "pause.fill" : "mic.fill")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        Text(recordButtonTitle)
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        phase == .recording ? palette.recordActionFill : palette.accent,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .disabled(dictation.isStarting || dictation.isFinalizing || (!offlineStatus.isOfflineReady && phase != .recording))
                .accessibilityIdentifier("rambleRecordButton")

                RambleMacWaveformRow(
                    dictation: dictation,
                    isRecording: phase == .recording,
                    reduceMotion: reduceMotion,
                    palette: palette
                )

                RambleElapsedTimerLabel(
                    accumulatedSeconds: accumulatedElapsedSeconds,
                    segmentStartedAt: phase == .recording ? segmentStartedAt : nil,
                    palette: palette
                )

                if phase == .recording || phase == .paused || !liveRawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        finishAndFormat()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 12, weight: .semibold))
                            Text(dictation.isFinalizing ? "Formatting…" : "Finish & Format")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(palette.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(dictation.isFinalizing || liveRawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(14)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )

            // Live raw transcript (editable while idle/paused for pasting or keyboard testing)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(phase == .recording ? "LIVE RAW TRANSCRIPT" : "RAW RAMBLE TRANSCRIPT")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                    Spacer()
                    let liveWords = liveRawTranscript.split(whereSeparator: \.isWhitespace).count
                    Text("\(liveWords) raw words")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.textTertiary)
                }

                ZStack(alignment: .topLeading) {
                    if liveRawTranscript.isEmpty {
                        Text("Press Record and speak freely for 1–3 minutes—or paste rough notes here. Dante strips filler words, collapses false starts, and formats breathable teleprompter lines 100% offline.")
                            .font(.system(size: 13.5))
                            .foregroundStyle(palette.textTertiary)
                            .padding(12)
                            .allowsHitTesting(false)
                    }

                    TextEditor(text: $liveRawTranscript)
                        .font(.system(size: 14))
                        .foregroundStyle(palette.textPrimary)
                        .scrollContentBackground(.hidden)
                        .disabled(phase == .recording || phase == .finalizing)
                        .padding(8)
                        .onChange(of: liveRawTranscript) { _, updated in
                            if phase == .idle || phase == .paused {
                                session.loadCapturedTranscript(updated)
                            }
                        }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
            }
        }
        .padding(18)
    }

    // MARK: - Phase 2: Side-by-Side Diff & Polish Stage

    private var reviewDiffStage: some View {
        VStack(spacing: 0) {
            reviewToolbar

            HSplitView {
                // Left pane: Raw transcript with AA diff highlights
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("RAW TRANSCRIPT DIFF")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.textTertiary)
                        Spacer()
                        diffLegend
                    }

                    ScrollView {
                        Text(rawDiffAttributedString)
                            .font(.system(size: 13.5))
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .padding(12)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Raw transcript with cleanup highlights")
                            .accessibilityValue(accessibleDiffDescription)
                            .accessibilityAction(named: "Restore raw transcript") {
                                session.restoreRaw()
                            }
                            .accessibilityIdentifier("rambleRawDiffView")
                    }
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
                .padding(.leading, 18)
                .padding(.trailing, 8)
                .padding(.vertical, 12)
                .frame(minWidth: 260)

                // Right pane: Editable title + formatted teleprompter script
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("TELEPROMPTER SCRIPT")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.textTertiary)
                        Spacer()
                        Text("\(session.transformation.summary.lineCount) lines")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(palette.textTertiary)
                    }

                    TextField("Script title", text: Binding(
                        get: { session.title },
                        set: {
                            session.title = $0
                            session.hasUserEditedTitle = true
                        }
                    ))
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                    .accessibilityLabel("Script title")

                    HighlightingTextEditor(
                        text: Binding(
                            get: { session.editableText },
                            set: { updated in
                                session.applyManualEdit(updated)
                                scheduleManualEditCommit()
                            }
                        ),
                        font: .systemFont(ofSize: 14, weight: .regular),
                        caretPosition: .constant(nil),
                        editorCaretPosition: $editorCaretPosition,
                        accessibilityLabel: "Formatted teleprompter script",
                        accessibilityIdentifier: "rambleFormattedEditor"
                    )
                    .padding(.horizontal, 6)
                    .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
                .padding(.leading, 8)
                .padding(.trailing, 18)
                .padding(.vertical, 12)
                .frame(minWidth: 320)
            }
        }
    }

    private var reviewToolbar: some View {
        HStack(spacing: 8) {
            cleanupTogglePill(
                title: "Fillers",
                isOn: session.options.stripFillerWords,
                accessibilityLabel: "Strip filler words",
                id: "rambleToggleFillers"
            ) {
                var opts = session.options
                opts.stripFillerWords.toggle()
                session.updateCleanupOptions(opts, changeLabel: opts.stripFillerWords ? "Strip Fillers" : "Keep Fillers")
            }

            cleanupTogglePill(
                title: "False Starts",
                isOn: session.options.collapseFalseStarts,
                accessibilityLabel: "Collapse false starts",
                id: "rambleToggleFalseStarts"
            ) {
                var opts = session.options
                opts.collapseFalseStarts.toggle()
                session.updateCleanupOptions(opts, changeLabel: opts.collapseFalseStarts ? "Collapse False Starts" : "Keep False Starts")
            }

            cleanupTogglePill(
                title: "Line Breaks",
                isOn: session.options.breakIntoTeleprompterLines,
                accessibilityLabel: "Teleprompter line breaks",
                id: "rambleToggleLineBreaks"
            ) {
                var opts = session.options
                opts.breakIntoTeleprompterLines.toggle()
                session.updateCleanupOptions(opts, changeLabel: opts.breakIntoTeleprompterLines ? "Format Lines" : "Unwrap Lines")
            }

            cleanupTogglePill(
                title: "Stage Cues",
                isOn: session.options.insertStageCues,
                accessibilityLabel: "Insert stage cues",
                id: "rambleToggleCues"
            ) {
                var opts = session.options
                opts.insertStageCues.toggle()
                session.updateCleanupOptions(opts, changeLabel: opts.insertStageCues ? "Insert Stage Cues" : "Remove Auto Cues")
            }

            Spacer()

            // Undo Pass / Redo Pass / Restore Raw (keeps Cmd+Z for NSTextView inline typing)
            Button {
                session.undoPass()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!session.history.canUndo && !session.hasUncommittedManualEdits)
            .keyboardShortcut("z", modifiers: [.option, .command])
            .help(session.history.undoLabel.map { "Undo Pass: \($0) (⌥⌘Z)" } ?? "Undo Pass (⌥⌘Z)")
            .accessibilityLabel(session.history.undoLabel.map { "Undo pass: \($0)" } ?? "Undo pass")
            .accessibilityIdentifier("rambleUndoButton")

            Button {
                session.redoPass()
            } label: {
                Image(systemName: "arrow.uturn.forward")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!session.history.canRedo)
            .keyboardShortcut("z", modifiers: [.option, .shift, .command])
            .help(session.history.redoLabel.map { "Redo Pass: \($0) (⌥⇧⌘Z)" } ?? "Redo Pass (⌥⇧⌘Z)")
            .accessibilityLabel(session.history.redoLabel.map { "Redo pass: \($0)" } ?? "Redo pass")
            .accessibilityIdentifier("rambleRedoButton")

            Button("Restore Raw") {
                session.restoreRaw()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(session.history.isAtRaw && !session.hasUncommittedManualEdits)
            .accessibilityIdentifier("rambleRestoreRawButton")

            // Tighten Menu (Deterministic + optional Apple Intelligence + optional Local LLM)
            if isRefining {
                Button("Cancel AI") {
                    refinementTask?.cancel()
                    isRefining = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Menu {
                    Button {
                        refinementError = nil
                        _ = session.applyDeterministicTighten()
                    } label: {
                        Label("Deterministic Tighten (Offline)", systemImage: "scissors")
                    }

                    Divider()

                    Button {
                        runAppleIntelligenceTighten()
                    } label: {
                        Label(
                            appleAIAvailability.isAvailable
                                ? "Tighten with Apple Intelligence (On-Device)"
                                : "Apple Intelligence Unavailable",
                            systemImage: "sparkles"
                        )
                    }
                    .disabled(!appleAIAvailability.isAvailable)

                    if settings.rambleLocalLLMEnabled {
                        Button {
                            runLocalLLMTighten()
                        } label: {
                            Label(
                                isLocalLLMReady
                                    ? "Tighten with Local LLM (\(settings.rambleLocalLLMModel))"
                                    : "Configure Local LLM in Speech Models…",
                                systemImage: "cpu"
                            )
                        }
                        .disabled(!isLocalLLMReady)
                    }

                    if settings.geminiEnabled {
                        Button {
                            runGeminiTighten()
                        } label: {
                            Label(
                                "Tighten with Gemini AI (\(settings.geminiProviderMode.shortLabel))",
                                systemImage: "sparkles.rectangle.stack"
                            )
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Tighten")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                }
                .menuStyle(.button)
                .controlSize(.small)
                .fixedSize()
                .disabled(!session.canSaveOrStart)
                .accessibilityIdentifier("rambleTightenButton")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(palette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    private func cleanupTogglePill(
        title: String,
        isOn: Bool,
        accessibilityLabel: String,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(isOn ? palette.accentText : palette.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(isOn ? palette.accentSubtle : palette.surfaceHover, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
        .accessibilityIdentifier(id)
    }

    private var diffLegend: some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                Image(systemName: "waveform.slash")
                    .font(.system(size: 9, weight: .semibold))
                Text("\(session.transformation.summary.fillersRemovedCount) fillers")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            }
            .foregroundStyle(palette.diffFillerText)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.diffFillerBackground, in: Capsule())

            HStack(spacing: 3) {
                Image(systemName: "arrow.uturn.backward.circle")
                    .font(.system(size: 9, weight: .semibold))
                Text("\(session.transformation.summary.falseStartsCollapsedCount) restarts")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            }
            .foregroundStyle(palette.diffFalseStartText)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.diffFalseStartBackground, in: Capsule())
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            if phase == .review {
                Button {
                    pendingRecordAgainConfirmation = true
                } label: {
                    Label("Record Again", systemImage: "mic")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .disabled(isRefining || dictation.isFinalizing)
            } else if !liveRawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button("Review Diff") {
                    finishAndFormat()
                }
                .buttonStyle(.bordered)
                .disabled(dictation.isFinalizing)
            }

            Spacer()

            Button("Save to Library") {
                commitAndClose(startImmediately: false)
            }
            .buttonStyle(.bordered)
            .disabled(!session.canSaveOrStart || dictation.isFinalizing || isRefining)
            .accessibilityIdentifier("rambleSaveButton")

            Button {
                commitAndClose(startImmediately: true)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Load & Start Prompter")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    session.canSaveOrStart && !dictation.isFinalizing && !isRefining
                        ? palette.accent
                        : palette.accent.opacity(0.4),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled(!session.canSaveOrStart || dictation.isFinalizing || isRefining)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityIdentifier("rambleLoadAndStartButton")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(palette.surface)
        .overlay(alignment: .top) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    // MARK: - Diff Rendering & Accessibility

    private var rawDiffAttributedString: AttributedString {
        var result = AttributedString()
        for segment in session.transformation.rawDiffSegments {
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
                part.swiftUI.underlineStyle = Text.LineStyle(pattern: .dot, color: palette.diffFalseStartText)
            }
            result.append(part)
        }
        return result
    }

    private var accessibleDiffDescription: String {
        let s = session.transformation.summary
        var prefix = "\(s.fillersRemovedCount) fillers and \(s.falseStartsCollapsedCount) false starts removed. "
        for segment in session.transformation.rawDiffSegments {
            switch segment.status {
            case .kept, .normalized:
                prefix.append(segment.text)
            case .removedFiller:
                let cleaned = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    prefix.append(" (removed filler: \(cleaned)) ")
                }
            case .removedFalseStart:
                let cleaned = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    prefix.append(" (removed false start: \(cleaned)) ")
                }
            }
        }
        return prefix
    }

    // MARK: - Actions & Capture State Machine

    private var recordButtonTitle: String {
        if dictation.isStarting { return "Starting…" }
        if dictation.isFinalizing { return "Finishing…" }
        switch phase {
        case .recording: return "Pause"
        case .paused: return "Resume"
        default: return "Record Ramble"
        }
    }

    private func resolveOfflineSpeechEngine() -> (SpeechEngine, Bool) {
        switch offlineStatus {
        case .localModelReady:
            return (.local, true)
        case .appleOnDeviceReady:
            return (.apple, true)
        case .localModelMissing(_, let fallback):
            return (fallback != nil ? .apple : .local, true)
        case .appleOnDeviceUnavailable(_, let installed):
            return (installed != nil ? .local : .apple, true)
        }
    }

    private func toggleRecordOrPause() {
        if phase == .recording {
            pauseCapture()
        } else {
            startOrResumeCapture()
        }
    }

    private func startOrResumeCapture() {
        guard !dictation.isStarting, !dictation.isFinalizing else { return }
        startPollTask?.cancel()
        refinementTask?.cancel()
        refinementError = nil
        committedPrefix = liveRawTranscript
        let prefixSnapshot = committedPrefix
        dictation.onTextUpdate = { segmentText in
            liveRawTranscript = RambleTranscriptAccumulator.joined(prefixSnapshot, segmentText)
        }
        let (engine, requireOnDevice) = resolveOfflineSpeechEngine()
        phase = .starting
        segmentStartedAt = Date()
        dictation.start(engine: engine, requireOnDevice: requireOnDevice)
        // Track startup polling so intervening Pause/Stop/Reset cancels it cleanly.
        startPollTask = Task { @MainActor in
            while dictation.isStarting {
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled else { return }
            }
            guard !Task.isCancelled else { return }
            if dictation.isRecording {
                phase = .recording
                segmentStartedAt = Date()
            } else if phase == .starting {
                phase = liveRawTranscript.isEmpty ? .idle : .paused
                segmentStartedAt = nil
            }
        }
    }

    private func pauseCapture() {
        startPollTask?.cancel()
        if let started = segmentStartedAt {
            accumulatedElapsedSeconds += max(0, Date().timeIntervalSince(started))
            segmentStartedAt = nil
        }
        phase = .finalizing
        dictation.stopAndFinalize(keepLocalModelLoaded: true) {
            committedPrefix = liveRawTranscript
            if !liveRawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                session.loadCapturedTranscript(liveRawTranscript)
            }
            phase = .paused
        }
    }

    private func finishAndFormat() {
        startPollTask?.cancel()
        if phase == .recording || dictation.isRecording {
            if let started = segmentStartedAt {
                accumulatedElapsedSeconds += max(0, Date().timeIntervalSince(started))
                segmentStartedAt = nil
            }
            phase = .finalizing
            dictation.stopAndFinalize(keepLocalModelLoaded: false) {
                committedPrefix = liveRawTranscript
                session.loadCapturedTranscript(liveRawTranscript)
                phase = .review
            }
        } else {
            dictation.stop()
            session.loadCapturedTranscript(liveRawTranscript)
            phase = .review
        }
    }

    private func resumeCaptureFromReview() {
        session.commitManualEditsIfNeeded()
        phase = .paused
        startOrResumeCapture()
    }

    private func resetForNewRamble(autoRecord: Bool) {
        startPollTask?.cancel()
        refinementTask?.cancel()
        refinementGeneration &+= 1
        isRefining = false
        refinementError = nil
        dictation.stop()
        accumulatedElapsedSeconds = 0
        segmentStartedAt = nil
        committedPrefix = ""
        liveRawTranscript = ""
        session = RambleDraftSession(
            rawTranscript: "",
            format: session.format,
            options: session.options
        )
        phase = .idle
        if autoRecord {
            startOrResumeCapture()
        }
    }

    private func scheduleManualEditCommit() {
        manualEditDebounceTask?.cancel()
        manualEditDebounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            session.commitManualEditsIfNeeded()
        }
    }

    private func runAppleIntelligenceTighten() {
        session.commitManualEditsIfNeeded()
        refinementTask?.cancel()
        refinementGeneration &+= 1
        let expectedGen = refinementGeneration
        let inputText = session.editableText
        let format = session.format
        let options = session.options
        isRefining = true
        refinementError = nil

        refinementTask = Task {
            do {
                let refined = try await refinementService.tightenWithAppleIntelligence(
                    text: inputText,
                    format: format,
                    options: options
                )
                await MainActor.run {
                    guard refinementGeneration == expectedGen else { return }
                    isRefining = false
                    _ = session.applyRefinedScript(
                        refined,
                        label: "Apple Intelligence Tighten",
                        source: .appleIntelligence
                    )
                }
            } catch is CancellationError {
                await MainActor.run {
                    if refinementGeneration == expectedGen { isRefining = false }
                }
            } catch {
                await MainActor.run {
                    guard refinementGeneration == expectedGen else { return }
                    isRefining = false
                    refinementError = error.localizedDescription
                }
            }
        }
    }

    private func runLocalLLMTighten() {
        session.commitManualEditsIfNeeded()
        refinementTask?.cancel()
        refinementGeneration &+= 1
        let expectedGen = refinementGeneration
        let inputText = session.editableText
        let format = session.format
        let options = session.options
        let config = RambleRefinementService.LocalLLMConfiguration(
            endpointURL: settings.rambleLocalLLMEndpoint,
            modelName: settings.rambleLocalLLMModel,
            allowLAN: settings.rambleLocalLLMAllowLAN
        )
        isRefining = true
        refinementError = nil

        refinementTask = Task {
            do {
                let refined = try await refinementService.tightenWithLocalLLM(
                    text: inputText,
                    format: format,
                    options: options,
                    configuration: config
                )
                await MainActor.run {
                    guard refinementGeneration == expectedGen else { return }
                    isRefining = false
                    _ = session.applyRefinedScript(
                        refined,
                        label: "Local LLM Tighten",
                        source: .localLLM
                    )
                }
            } catch is CancellationError {
                await MainActor.run {
                    if refinementGeneration == expectedGen { isRefining = false }
                }
            } catch {
                await MainActor.run {
                    guard refinementGeneration == expectedGen else { return }
                    isRefining = false
                    refinementError = error.localizedDescription
                }
            }
        }
    }

    private func runGeminiTighten() {
        session.commitManualEditsIfNeeded()
        refinementTask?.cancel()
        refinementGeneration &+= 1
        let expectedGen = refinementGeneration
        let inputText = session.editableText
        let format = session.format
        let options = session.options
        let snapshot = settings.geminiSettingsSnapshot
        isRefining = true
        refinementError = nil

        refinementTask = Task {
            do {
                let refined = try await refinementService.tightenWithGemini(
                    text: inputText,
                    format: format,
                    options: options,
                    snapshot: snapshot
                )
                await MainActor.run {
                    guard refinementGeneration == expectedGen else { return }
                    isRefining = false
                    _ = session.applyRefinedScript(
                        refined,
                        label: "Gemini AI Tighten",
                        source: .gemini
                    )
                }
            } catch is CancellationError {
                await MainActor.run {
                    if refinementGeneration == expectedGen { isRefining = false }
                }
            } catch {
                await MainActor.run {
                    guard refinementGeneration == expectedGen else { return }
                    isRefining = false
                    refinementError = error.localizedDescription
                }
            }
        }
    }

    private func commitAndClose(startImmediately: Bool) {
        startPollTask?.cancel()
        refinementTask?.cancel()
        manualEditDebounceTask?.cancel()
        session.commitManualEditsIfNeeded()

        let finalizeAction = {
            if phase != .review {
                session.loadCapturedTranscript(liveRawTranscript)
            }
            guard session.canSaveOrStart else { return }
            let finalTitle = session.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? RambleScriptEngine.deriveTitle(from: session.editableText)
                : session.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let didSave = onSaveScript(
                finalTitle,
                session.editableText,
                session.format.preset,
                session.format.targetWPM,
                startImmediately
            )
            if didSave {
                onDismiss()
                dismiss()
            } else {
                phase = .review
            }
        }

        if dictation.isRecording || dictation.isFinalizing {
            phase = .finalizing
            dictation.stopAndFinalize(keepLocalModelLoaded: false) {
                finalizeAction()
            }
        } else {
            dictation.stop()
            finalizeAction()
        }
    }

    private func requestClose() {
        if hasUnsavedContent || isCaptureBusy {
            showDiscardConfirmation = true
        } else {
            startPollTask?.cancel()
            refinementTask?.cancel()
            dictation.stop()
            onDismiss()
            dismiss()
        }
    }
}

// MARK: - Leaf Redraw-Isolated Subviews (macOS)

private struct RambleMacWaveformRow: View {
    let dictation: DictationManager
    let isRecording: Bool
    let reduceMotion: Bool
    let palette: DantePalette

    var body: some View {
        Group {
            if reduceMotion {
                let peak = dictation.audioLevels.last ?? 0
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(palette.surfaceHover)
                        Capsule()
                            .fill(isRecording ? palette.accent : palette.textTertiary.opacity(0.4))
                            .frame(width: max(8, geo.size.width * min(1, peak)))
                    }
                }
                .frame(height: 10)
            } else {
                AudioWaveformView(
                    levels: dictation.audioLevels,
                    color: isRecording ? palette.accent : palette.textTertiary.opacity(0.4)
                )
                .frame(height: 30)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityHidden(true)
    }
}

private struct RambleElapsedTimerLabel: View {
    let accumulatedSeconds: TimeInterval
    let segmentStartedAt: Date?
    let palette: DantePalette

    var body: some View {
        Group {
            if let segmentStartedAt {
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    let live = max(0, context.date.timeIntervalSince(segmentStartedAt))
                    timerText(totalSeconds: Int((accumulatedSeconds + live).rounded(.down)), isLive: true)
                }
            } else {
                timerText(totalSeconds: Int(accumulatedSeconds.rounded(.down)), isLive: false)
            }
        }
    }

    private func timerText(totalSeconds: Int, isLive: Bool) -> some View {
        Text(ScriptMetrics.formattedDuration(seconds: totalSeconds))
            .font(.system(size: 13, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(isLive ? palette.textPrimary : palette.textSecondary)
            .frame(minWidth: 46, alignment: .trailing)
            .accessibilityLabel("Recording duration")
            .accessibilityValue(spokenElapsed(totalSeconds))
    }

    private func spokenElapsed(_ seconds: Int) -> String {
        let mins = seconds / 60
        let secs = seconds % 60
        if mins == 0 { return "\(secs) seconds" }
        return "\(mins) minutes, \(secs) seconds"
    }
}
