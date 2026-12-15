//
//  StudioRehearseStageView.swift
//  Dante for Creators
//
//  Stage 2 ("Rehearse") of the unified macOS Studio workflow (`#146` Phase 4 / D10, D29, UX-5, UX-6):
//  - Uses shared `SettingsSection`, `SettingsCard`, `SettingsRowDivider`, `StudioStageHeader`,
//    and `StudioActionDock` on `palette.settingsCanvasBackground`
//  - Preserves Table Read (`⌥⌘L`), Speakability, Practice Rehearsal, Pronunciations (`⇧⌘P`),
//    Speaking Pace Calibration (30s), Voiceover Studio (`⌥⌘V`), and all accessibility IDs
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
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: true) {
                HStack {
                    Spacer(minLength: 0)
                    VStack(alignment: .leading, spacing: DanteSpacing.spaceXL) {
                        StudioStageHeader(
                            title: "Rehearse",
                            subtitle: scriptTitle,
                            palette: palette
                        ) {
                            SettingsStatusPill(
                                label: settings.listeningMode.label,
                                color: settings.listeningMode == .classic ? palette.accent : palette.statusSuccess,
                                palette: palette
                            )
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

                        // Plain-English Speakability Section (`D29`)
                        SettingsSection(title: "Speakability", palette: palette) {
                            VStack(alignment: .leading, spacing: DanteSpacing.spaceMD) {
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: DanteSpacing.spaceMD) {
                                        speakabilityHeaderSummary
                                        Spacer(minLength: DanteSpacing.spaceSM)
                                        speakabilityActionButtons
                                    }

                                    VStack(alignment: .leading, spacing: DanteSpacing.spaceSM) {
                                        speakabilityHeaderSummary
                                        ViewThatFits(in: .horizontal) {
                                            HStack(spacing: DanteSpacing.spaceSM) {
                                                speakabilityActionButtons
                                                Spacer(minLength: 0)
                                            }
                                            VStack(alignment: .leading, spacing: DanteSpacing.spaceSM) {
                                                if onRewriteHardLinesWithAI != nil || onExtractPronunciationsWithAI != nil {
                                                    HStack(spacing: DanteSpacing.spaceSM) {
                                                        speakabilityPrimaryAIButtons
                                                        Spacer(minLength: 0)
                                                    }
                                                }
                                                HStack(spacing: DanteSpacing.spaceSM) {
                                                    speakabilitySecondaryButtons
                                                    Spacer(minLength: 0)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(DanteSpacing.spaceLG)
                        }

                        // Rehearsal Tools Section (grouped SettingsCard rows; zero duplicate Table Read card `SIMP-5`)
                        SettingsSection(
                            title: "Rehearsal Tools",
                            subtitle: "Dial in pacing, pronunciations, and voiceover guides before rolling.",
                            palette: palette
                        ) {
                            rehearsalToolRow(
                                icon: "mic.and.signal.meter",
                                title: "Practice Rehearsal",
                                subtitle: "Speak aloud against live mic feedback for turn-by-turn shadowing without saving a take.",
                                shortcut: nil,
                                buttonTitle: "Open Studio",
                                isDisabled: !hasPlayableContent,
                                accessibilityID: "macRehearseStudioButton",
                                action: onOpenRehearsalStudio
                            )

                            SettingsRowDivider(palette: palette)

                            rehearsalToolRow(
                                icon: "character.phonetic",
                                title: "Pronunciations",
                                subtitle: "Add phonetic guides for names, brands, and technical terms so Table Read stays crisp.",
                                shortcut: "⇧⌘P",
                                buttonTitle: "Edit Dictionary",
                                isDisabled: false,
                                accessibilityID: "macRehearsePronunciationsButton",
                                action: onOpenPronunciations
                            )

                            SettingsRowDivider(palette: palette)

                            rehearsalToolRow(
                                icon: "speedometer",
                                title: "Speaking Pace Calibration",
                                subtitle: hasCalibratedPace
                                    ? "Calibrated baseline: \(calibratedWPM ?? 150) WPM. Recalibrate anytime to update pacing presets."
                                    : "Read a 30-second sample aloud so Dante tailors scroll speed and runtime budgets to your voice.",
                                shortcut: "30s",
                                buttonTitle: hasCalibratedPace ? "Recalibrate" : "Calibrate (30s)",
                                isDisabled: false,
                                accessibilityID: "macRehearsePaceCalibrationButton",
                                action: onOpenPaceCalibration
                            )

                            SettingsRowDivider(palette: palette)

                            rehearsalToolRow(
                                icon: "waveform.and.mic",
                                title: "Voiceover Studio",
                                subtitle: "Generate clean spoken narration or timing guide tracks directly from your script pages.",
                                shortcut: "⌥⌘V",
                                buttonTitle: "Open Voiceover",
                                isDisabled: !hasPlayableContent,
                                accessibilityID: "macRehearseVoiceoverButton",
                                action: onOpenVoiceoverStudio
                            )
                        }
                    }
                    .frame(maxWidth: DanteLayout.stageContentMaxWidth, alignment: .leading)
                    .padding(.horizontal, DanteSpacing.space2XL)
                    .padding(.top, DanteSpacing.space2XL)
                    .padding(.bottom, DanteSpacing.spaceXL)
                    Spacer(minLength: 0)
                }
            }

            // Aligned Bottom Action Dock
            HStack {
                Spacer(minLength: 0)
                StudioActionDock(palette: palette, maxWidth: DanteLayout.stageContentMaxWidth) {
                    HStack(spacing: DanteSpacing.spaceSM) {
                        Text(hasCalibratedPace ? "\(calibratedWPM ?? 150) WPM baseline" : "150 WPM default")
                            .font(DanteTypography.metadataMono)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)

                        Text("·")
                            .foregroundStyle(palette.textTertiary)

                        Text(speakabilitySummary)
                            .font(DanteTypography.metadata)
                            .foregroundStyle(hardLineCount == 0 ? palette.statusSuccess : palette.statusWarningText)
                            .lineLimit(1)
                    }

                    Spacer(minLength: DanteSpacing.spaceSM)

                    DanteStudioButton(
                        "Edit Script",
                        icon: "pencil.line",
                        style: .secondary,
                        compact: true,
                        palette: palette,
                        action: onReturnToWrite
                    )
                    .accessibilityIdentifier("macRehearseBackToWriteButton")
                    .help("Return to Write stage (⌘1)")

                    DanteStudioButton(
                        "Ready to Film",
                        icon: "play.fill",
                        shortcutBadge: "⌘3",
                        style: .primary,
                        compact: true,
                        isDisabled: !hasPlayableContent,
                        palette: palette,
                        action: onAdvanceToFilm
                    )
                    .accessibilityIdentifier("macRehearseAdvanceToFilmButton")
                    .help("Go to Film stage (⌘3)")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DanteSpacing.space2XL)
            .padding(.top, DanteSpacing.spaceSM)
            .padding(.bottom, DanteSpacing.spaceMD)
        }
        .background(palette.settingsCanvasBackground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Rehearse stage")
        .accessibilityIdentifier("macStudioRehearseStage")
    }

    private func rehearsalToolRow(
        icon: String,
        title: String,
        subtitle: String,
        shortcut: String?,
        buttonTitle: String,
        isDisabled: Bool,
        accessibilityID: String,
        action: @escaping () -> Void
    ) -> some View {
        SettingsRow(
            title: title,
            subtitle: subtitle,
            icon: icon,
            iconColor: palette.accentText,
            palette: palette
        ) {
            HStack(spacing: DanteSpacing.spaceSM) {
                if let shortcut {
                    DanteKeycapBadge(label: shortcut, palette: palette)
                }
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
        }
    }

    private var speakabilityHeaderSummary: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: DanteRadius.button, style: .continuous)
                    .fill(palette.surface)
                    .frame(width: 34, height: 34)
                RoundedRectangle(cornerRadius: DanteRadius.button, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    .frame(width: 34, height: 34)
                Image(systemName: hardLineCount == 0 ? "checkmark.seal.fill" : "text.badge.checkmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(hardLineCount == 0 ? palette.statusSuccess : palette.statusWarningText)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(speakabilitySummary)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text("Checks long sentences, dense clauses, and unconfigured terms before you film.")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var speakabilityPrimaryAIButtons: some View {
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
    }

    @ViewBuilder
    private var speakabilitySecondaryButtons: some View {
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

    @ViewBuilder
    private var speakabilityActionButtons: some View {
        speakabilityPrimaryAIButtons
        speakabilitySecondaryButtons
    }
}
