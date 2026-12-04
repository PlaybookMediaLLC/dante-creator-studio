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
    let scriptText: String
    let speakabilitySummary: String
    let hardLineCount: Int
    let isTableReadPlaying: Bool
    let hasCalibratedPace: Bool
    let calibratedWPM: Int?
    let hasPlayableContent: Bool
    let isExternalFile: Bool
    let palette: DantePalette
    let onToggleTableRead: () -> Void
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
                    Button {
                        onAdvanceToFilm()
                    } label: {
                        Label("Ready to Film →", systemImage: "play.fill")
                            .font(.callout.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasPlayableContent)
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

                // Plain-English Speakability card (`D29`)
                VStack(alignment: .leading, spacing: 10) {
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
                        Spacer()
                        Button("Format for Teleprompter") {
                            onFormatForTeleprompter()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!hasPlayableContent)
                        .help("Format for Teleprompter (⇧⌘F)")
                    }

                    if !scriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let excerpt = String(scriptText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220))
                        let isRTL = PromptTextDirection.inferred(from: excerpt) == .rightToLeft
                        Text(excerpt)
                            .font(.callout)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                    }
                }
                .padding(14)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )

                // Rehearsal tools grid
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    toolCard(
                        icon: isTableReadPlaying ? "stop.circle.fill" : "speaker.wave.2.fill",
                        title: isTableReadPlaying ? "Stop Table Read" : "Table Read Aloud",
                        shortcut: "⌥⌘L",
                        detail: "Listen to your script read aloud with synchronized word highlighting to catch awkward phrasing.",
                        buttonTitle: isTableReadPlaying ? "Stop Playback" : "Listen Aloud",
                        isDisabled: !hasPlayableContent,
                        accessibilityID: "macRehearseTableReadButton",
                        action: onToggleTableRead
                    )

                    toolCard(
                        icon: "mic.and.signal.meter",
                        title: "Practice Rehearsal",
                        shortcut: nil,
                        detail: "Run a full spoken dry-run with live pace feedback and pause detection without saving a final take.",
                        buttonTitle: "Open Rehearsal Studio",
                        isDisabled: !hasPlayableContent,
                        accessibilityID: "macRehearseStudioButton",
                        action: onOpenRehearsalStudio
                    )

                    toolCard(
                        icon: "character.phonetic",
                        title: "Pronunciations",
                        shortcut: "⇧⌘P",
                        detail: "Add phonetic guides for names, brands, and technical jargon so they display cleanly during takes.",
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
                            ? "Return to your external .dante document to revise wording or split pages."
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

            Button(buttonTitle, action: action)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isDisabled)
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
}
