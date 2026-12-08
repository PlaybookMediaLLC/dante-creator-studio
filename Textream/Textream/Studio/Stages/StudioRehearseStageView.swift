//
//  StudioRehearseStageView.swift
//  Dante for Creators
//
//  Stage 2 ("Rehearse") of the unified macOS Studio workflow (`#146` Phase 4 / D10, D29, UX-5, UX-6):
//  - Plain-English Speakability check ("Reads smoothly aloud" / "N lines are hard to say") with RTL-safe excerpt
//  - Table Read Aloud (`⌥⌘L`), Pronunciations (`⇧⌘P`), Rehearsal Studio, Speaking Pace Calibration (30s),
//    and Voiceover Studio (`⌥⌘V`)
//

import SwiftUI

struct StudioRehearseStageView: View {
    let scriptTitle: String
    let pages: [String]
    let activeHook: String?
    let localeIdentifier: String
    let tableRead: TableReadController
    @Bindable var settings: NotchSettings
    let speakabilitySummary: String
    let hardLineCount: Int
    let hasCalibratedPace: Bool
    let calibratedWPM: Int?
    let hasPlayableContent: Bool
    let isExternalFile: Bool
    let palette: DantePalette
    let onStartTableRead: () -> Void
    let onRereadFromHere: () -> Void
    let onEditInWriteAt: (Int, Int) -> Void
    let onVoicePreferenceChanged: () -> Void
    let onOpenPronunciations: () -> Void
    let onOpenRehearsalStudio: () -> Void
    let onOpenPaceCalibration: () -> Void
    let onOpenVoiceoverStudio: () -> Void
    let onFormatForTeleprompter: () -> Void
    let onAdvanceToFilm: () -> Void
    let onReturnToWrite: () -> Void
    var packagingSnapshot: PackagingReferenceSnapshot? = nil
    var thumbnailStore: ScriptThumbnailStore? = nil
    var thumbnailHydrationRevision: Int = 0
    var onEditPackaging: (() -> Void)? = nil
    var onRequestHydrateThumbnail: ((String) -> Void)? = nil
    var onRewriteHardLinesWithAI: (() -> Void)? = nil
    var onExtractPronunciationsWithAI: (() -> Void)? = nil
    var onCritiquePacingWithAI: (() -> Void)? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Rehearse")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(palette.textPrimary)
                        Text("Check how \"\(scriptTitle)\" sounds out loud, tune tricky pronunciations, and dial in your natural pace before rolling.")
                            .font(.callout)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    DanteStudioButton(
                        "Ready to Film →",
                        icon: "play.fill",
                        style: .primary,
                        isDisabled: !hasPlayableContent,
                        palette: palette
                    ) {
                        onAdvanceToFilm()
                    }
                    .accessibilityIdentifier("macRehearseAdvanceToFilmButton")
                    .help("Go to Film stage (⌘3)")
                }

                if !isExternalFile, let packagingSnapshot, packagingSnapshot.hasContent {
                    PackagingReferenceBanner(
                        snapshot: packagingSnapshot,
                        style: .preShootCard,
                        thumbnailStore: thumbnailStore,
                        hydrationRevision: thumbnailHydrationRevision,
                        palette: palette,
                        compact: false,
                        onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                        onAction: onEditPackaging,
                        actionLabel: "Edit"
                    )
                    .accessibilityIdentifier("macRehearsePackagingBanner")
                }

                // Embedded Primary Home for Audio Table Read (`#45`, `AGENTS.md §6.1`)
                TableReadStudioPanel(
                    tableRead: tableRead,
                    pages: pages,
                    activeHook: activeHook,
                    localeIdentifier: localeIdentifier,
                    canStart: hasPlayableContent,
                    primaryButtonAccessibilityID: "macRehearseTableReadButton",
                    preferredProvider: $settings.preferredSynthesisProvider,
                    selectedKokoroVoiceID: $settings.synthesisVoiceID,
                    selectedAppleVoiceID: $settings.appleSynthesisVoiceID,
                    onStartRequested: onStartTableRead,
                    onRereadFromHere: onRereadFromHere,
                    onEditInWrite: onEditInWriteAt,
                    onVoiceChanged: onVoicePreferenceChanged
                )

                // Plain-English Speakability card (`D29`)
                VStack(alignment: .leading, spacing: 10) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            speakabilityHeaderSummary
                            Spacer(minLength: 8)
                            speakabilityActionButtons
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            speakabilityHeaderSummary
                            HStack(spacing: 8) {
                                speakabilityActionButtons
                                Spacer(minLength: 0)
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

                // Rehearsal tools grid (Table Read lives above in `TableReadStudioPanel`; zero duplicate card `SIMP-5`)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    toolCard(
                        icon: "mic.and.signal.meter",
                        title: "Practice Rehearsal",
                        shortcut: nil,
                        detail: "Speak aloud against live mic feedback for turn-by-turn shadowing and pause coaching without saving a take.",
                        buttonTitle: "Open Rehearsal Studio",
                        isDisabled: !hasPlayableContent,
                        accessibilityID: "macRehearseStudioButton",
                        action: onOpenRehearsalStudio
                    )

                    toolCard(
                        icon: "character.phonetic",
                        title: "Pronunciations",
                        shortcut: "⇧⌘P",
                        detail: "Add phonetic guides for names, brands, and technical jargon so Table Read and takes stay crisp.",
                        buttonTitle: "Edit Pronunciations",
                        isDisabled: false,
                        accessibilityID: "macRehearsePronunciationsButton",
                        action: onOpenPronunciations
                    )

                    toolCard(
                        icon: "speedometer",
                        title: "Speaking Pace Calibration",
                        shortcut: "30s",
                        detail: hasCalibratedPace
                            ? "Calibrated baseline: \(calibratedWPM ?? 150) WPM. Recalibrate anytime to update your pacing presets."
                            : "Read a 30-second sample aloud so Dante tailors Classic scroll speed and duration budgets to your voice.",
                        buttonTitle: hasCalibratedPace ? "Recalibrate Pace" : "Calibrate Pace (30s)",
                        isDisabled: false,
                        accessibilityID: "macRehearsePaceCalibrationButton",
                        action: onOpenPaceCalibration
                    )

                    toolCard(
                        icon: "waveform.and.mic",
                        title: "Voiceover Studio",
                        shortcut: "⌥⌘V",
                        detail: "Generate clean spoken narration or timing guide tracks directly from your script pages.",
                        buttonTitle: "Open Voiceover Studio",
                        isDisabled: !hasPlayableContent,
                        accessibilityID: "macRehearseVoiceoverButton",
                        action: onOpenVoiceoverStudio
                    )

                    toolCard(
                        icon: "pencil.line",
                        title: "Back to Script Editor",
                        shortcut: "⌘1",
                        detail: isExternalFile
                            ? "Return to your external .dante script to revise wording or split pages."
                            : "Return to Write to tighten phrasing, adjust stage cues, or add opening hooks.",
                        buttonTitle: "Edit Script",
                        isDisabled: false,
                        accessibilityID: "macRehearseBackToWriteButton",
                        action: onReturnToWrite
                    )
                }
            }
            .padding(22)
        }
        .background(palette.canvasBackground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Rehearse stage")
        .accessibilityIdentifier("macStudioRehearseStage")
    }

    private func toolCard(
        icon: String,
        title: String,
        shortcut: String?,
        detail: String,
        buttonTitle: String,
        isDisabled: Bool,
        accessibilityID: String,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.accentText)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }

            Text(detail)
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            DanteStudioButton(
                buttonTitle,
                style: .secondary,
                compact: true,
                isDisabled: isDisabled,
                palette: palette,
                action: action
            )
            .accessibilityIdentifier(accessibilityID)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var speakabilityHeaderSummary: some View {
        HStack(spacing: 10) {
            Image(systemName: hardLineCount == 0 ? "checkmark.seal.fill" : "text.badge.checkmark")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(hardLineCount == 0 ? palette.statusSuccess : palette.statusWarningText)
            VStack(alignment: .leading, spacing: 2) {
                Text(speakabilitySummary)
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                Text("Speakability checks long sentences, dense clauses, and unconfigured terms before you film.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            }
        }
    }

    @ViewBuilder
    private var speakabilityActionButtons: some View {
        if let onRewriteHardLinesWithAI {
            DanteStudioButton(
                "Rewrite Hard Lines",
                icon: "sparkles",
                style: .secondary,
                compact: true,
                isDisabled: !hasPlayableContent,
                palette: palette
            ) {
                onRewriteHardLinesWithAI()
            }
            .accessibilityIdentifier("macRehearseAIRewriteButton")
            .help("Use Gemini AI to rewrite hard-to-say lines with a diff preview")
        }
        if let onExtractPronunciationsWithAI {
            DanteStudioButton(
                "Extract Pronunciations",
                icon: "character.phonetic",
                style: .secondary,
                compact: true,
                isDisabled: !hasPlayableContent,
                palette: palette
            ) {
                onExtractPronunciationsWithAI()
            }
            .accessibilityIdentifier("macRehearseAIExtractPronunciationsButton")
            .help("Extract tricky brand names and jargon into your Pronunciation Dictionary")
        }
        if let onCritiquePacingWithAI {
            DanteStudioButton(
                "Pacing Critique",
                icon: "metronome",
                style: .secondary,
                compact: true,
                isDisabled: !hasPlayableContent,
                palette: palette
            ) {
                onCritiquePacingWithAI()
            }
            .accessibilityIdentifier("macRehearseAIPacingCritiqueButton")
            .help("Get Gemini pre-shoot pacing and breath rhythm coaching notes")
        }
        DanteStudioButton(
            "Format for Teleprompter",
            style: .secondary,
            compact: true,
            isDisabled: !hasPlayableContent,
            palette: palette
        ) {
            onFormatForTeleprompter()
        }
        .help("Format for Teleprompter (⇧⌘F)")
    }
}
