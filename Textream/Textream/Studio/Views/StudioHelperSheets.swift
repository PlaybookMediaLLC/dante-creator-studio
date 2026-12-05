//
//  StudioHelperSheets.swift
//  Dante for Creators
//
//  Focused helper sheets for `#146` Phases 4–5:
//  - `KeyboardShortcutsSheetView` (`⌘/`, D20 — 100% preserved shortcuts + new stage/panel shortcuts)
//  - `WhatMovedSheetView` (one-time upgrade orientation, strictly suppressed under BENCHMARK/XCTest)
//  - `FeatureGuideSheetView` ("Help → What can Dante do?" 8-journey launcher `J1–J8`)
//

import SwiftUI

struct KeyboardShortcutsSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }

    private struct ShortcutItem: Identifiable {
        let id = UUID()
        let keys: String
        let action: String
    }

    private var sections: [(title: String, items: [ShortcutItem])] {
        [
            ("Stages & Panels", [
                ShortcutItem(keys: "⌘1", action: "Write Stage"),
                ShortcutItem(keys: "⌘2", action: "Rehearse Stage"),
                ShortcutItem(keys: "⌘3", action: "Film Stage"),
                ShortcutItem(keys: "⌘4", action: "Review Stage"),
                ShortcutItem(keys: "⌥⌘S", action: "Toggle Sidebar"),
                ShortcutItem(keys: "⌥⌘I", action: "Toggle Script Inspector"),
                ShortcutItem(keys: "⌘0", action: "Show Studio Window"),
                ShortcutItem(keys: "⌘/", action: "Keyboard Shortcuts Cheat Sheet"),
            ]),
            ("Writing & Scripts", [
                ShortcutItem(keys: "⌘K", action: "Search & Command Palette"),
                ShortcutItem(keys: "⌘N", action: "New Script"),
                ShortcutItem(keys: "⌘O", action: "Import Script or Presentation"),
                ShortcutItem(keys: "⇧⌘U", action: "Import from URL"),
                ShortcutItem(keys: "⌥⌘O", action: "Link Local Markdown File"),
                ShortcutItem(keys: "⇧⌘R", action: "Ramble Idea to Script"),
                ShortcutItem(keys: "⇧⌘F", action: "Format for Teleprompter"),
                ShortcutItem(keys: "⌘Z", action: "Undo Edit or Restore Deleted Page"),
            ]),
            ("Rehearsal, Filming & Export", [
                ShortcutItem(keys: "⌘↩", action: "Start / Stop Prompter"),
                ShortcutItem(keys: "⌥⌘K", action: "Toggle Framing Preview (Camera / Continuity Camera)"),
                ShortcutItem(keys: "⌘E", action: "Edit Current Line Inline (while filming)"),
                ShortcutItem(keys: "⌥⌘L", action: "Table Read (Play / Pause)"),
                ShortcutItem(keys: "⇧⌥⌘L", action: "Stop Table Read"),
                ShortcutItem(keys: "⇧⌘P", action: "Pronunciations Dictionary"),
                ShortcutItem(keys: "⌥⌘V", action: "Voiceover Studio"),
                ShortcutItem(keys: "⇧⌘T", action: "Takes History / Review"),
                ShortcutItem(keys: "⌘,", action: "Settings"),
            ])
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Keyboard Shortcuts")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(palette.textPrimary)
                    Text("All studio navigation, editing, rehearsal, and teleprompter shortcuts.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .padding(18)
            .background(palette.surface)

            Rectangle().fill(palette.borderSubtle).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(sections, id: \.title) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(section.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.accentText)

                            VStack(spacing: 0) {
                                ForEach(Array(section.items.enumerated()), id: \.element.id) { idx, item in
                                    HStack {
                                        Text(item.action)
                                            .font(.callout)
                                            .foregroundStyle(palette.textPrimary)
                                        Spacer()
                                        Text(item.keys)
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(palette.textPrimary)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
                                            )
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    if idx < section.items.count - 1 {
                                        Rectangle().fill(palette.borderSubtle).frame(height: 1)
                                    }
                                }
                            }
                            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
                            )
                        }
                    }
                }
                .padding(18)
            }
        }
        .frame(width: 520, height: 540)
        .background(palette.canvasBackground)
        .accessibilityIdentifier("macKeyboardShortcutsSheet")
    }
}

struct WhatMovedSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Welcome to the Streamlined Studio")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(palette.textPrimary)
                Text("Everything you use is still here—organized around the 4 stages of making a video, with all your keyboard shortcuts preserved.")
                    .font(.callout)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                movedRow(icon: "pencil.line", title: "Write (⌘1) & Inspector (⌥⌘I)", detail: "Preset, WPM, Project, Tags, and Hooks moved into the collapsible right-hand Script Inspector so your script canvas stays distraction-free.")
                movedRow(icon: "waveform.badge.mic", title: "Rehearse (⌘2)", detail: "Table Read (⌥⌘L), Pronunciations (⇧⌘P), Pace Calibration, and Speakability live together before you film.")
                movedRow(icon: "play.rectangle.fill", title: "▶ Film (⌘3)", detail: "Preflight, opt-in Test Mic, per-take screen-share visibility, and rig status sit right above Start Prompter (⌘↩).")
                movedRow(icon: "clock.arrow.circlepath", title: "Review (⌘4)", detail: "Recent Takes and NLE / Caption exports (SRT, VTT, FCPXML, EDL, Premiere CSV) live in Review and ⇧⌘T.")
                movedRow(icon: "gearshape", title: "Settings (⌘,)", detail: "Consolidated into 5 clear categories (General, Prompter, Voice, Connections, Shortcuts & Hardware); Appearance lives in View → Appearance and Settings → General.")
            }

            HStack {
                Spacer()
                Button("Got It") {
                    UserDefaults.standard.set(true, forKey: StudioFeatureFlags.whatMovedSeenDefaultsKey)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 520)
        .background(palette.canvasBackground)
        .accessibilityIdentifier("macWhatMovedSheet")
    }

    private func movedRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.accentText)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

enum FeatureGuideJourney: String, CaseIterable, Identifiable {
    case writeAndFilm
    case importScript
    case rambleIdea
    case rehearseAndPace
    case organizeProjects
    case reviewAndExport
    case studioRig
    case dailyFastTrack

    var id: String { rawValue }

    var title: String {
        switch self {
        case .writeAndFilm: return "Write & Film Your First Video"
        case .importScript: return "Import a Script or Presentation"
        case .rambleIdea: return "Ramble an Idea into a Script"
        case .rehearseAndPace: return "Rehearse, Table Read & Calibrate Pace"
        case .organizeProjects: return "Organize Projects, Tags & Recently Deleted"
        case .reviewAndExport: return "Review Takes & Export to FCP / Premiere"
        case .studioRig: return "Connect Browser Monitor, Director & OBS"
        case .dailyFastTrack: return "Fast-Track Filming (⌘3 → ⌘↩)"
        }
    }

    var detail: String {
        switch self {
        case .writeAndFilm: return "Draft your lines in Write, jump to Film, and read with Smart Follow."
        case .importScript: return "Bring in Markdown, DOCX, RTF, TXT, PowerPoint speaker notes, or any HTTPS web article URL."
        case .rambleIdea: return "Speak your rough idea aloud and let Dante structure it into clean pages."
        case .rehearseAndPace: return "Check Speakability, listen aloud with Table Read, and set your WPM."
        case .organizeProjects: return "Group scripts into Projects, filter by tags, or recover deleted drafts."
        case .reviewAndExport: return "Export SRT/VTT captions, Rough Cut FCPXML, EDL, and markers."
        case .studioRig: return "Drive a second screen, team Director Console, or automatic OBS recording."
        case .dailyFastTrack: return "Open Film directly and start rolling in two clicks or ⌘↩."
        }
    }

    var icon: String {
        switch self {
        case .writeAndFilm: return "pencil.and.outline"
        case .importScript: return "square.and.arrow.down"
        case .rambleIdea: return "waveform"
        case .rehearseAndPace: return "waveform.badge.mic"
        case .organizeProjects: return "folder"
        case .reviewAndExport: return "scissors"
        case .studioRig: return "display.2"
        case .dailyFastTrack: return "bolt.fill"
        }
    }
}

struct FeatureGuideSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    let onSelectJourney: (FeatureGuideJourney) -> Void

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("What can Dante do?")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Choose a workflow to jump straight into the right stage or tool.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }
            .padding(18)
            .background(palette.surface)

            Rectangle().fill(palette.borderSubtle).frame(height: 1)

            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(FeatureGuideJourney.allCases) { journey in
                        Button {
                            dismiss()
                            onSelectJourney(journey)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Image(systemName: journey.icon)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(palette.accentText)
                                    Text(journey.title)
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                        .multilineTextAlignment(.leading)
                                }
                                Text(journey.detail)
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
                            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(18)
            }
        }
        .frame(width: 580, height: 500)
        .background(palette.canvasBackground)
        .accessibilityIdentifier("macFeatureGuideSheet")
    }
}
