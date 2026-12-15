//
//  TableReadStudioPanel.swift
//  Dante for Creators
//
//  Rehearse stage primary home for Audio Table Read (`#45`, `AGENTS.md §6.1`, `SIMP-5`, `API-4`):
//  embeds `TableReadTransportBar(.studio)`, `TableReadScriptPreviewView`, offline voice indicator,
//  and clear separation from Practice Rehearsal while preserving `macRehearseTableReadButton` /
//  `iosRehearseTableReadButton` accessibility identifiers.
//

import DanteSynthesisKit
import SwiftUI

struct TableReadStudioPanel: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let tableRead: TableReadController
    let pages: [String]
    let activeHook: String?
    let localeIdentifier: String
    let canStart: Bool
    let primaryButtonAccessibilityID: String
    @Binding var preferredProvider: String
    @Binding var selectedKokoroVoiceID: String
    @Binding var selectedAppleVoiceID: String
    let onStartRequested: () -> Void
    let onRereadFromHere: () -> Void
    let onEditInWrite: (Int, Int) -> Void
    var onVoiceChanged: (() -> Void)? = nil

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow

            TableReadTransportBar(
                tableRead: tableRead,
                style: .studio,
                localeIdentifier: localeIdentifier,
                preferredProvider: $preferredProvider,
                selectedKokoroVoiceID: $selectedKokoroVoiceID,
                selectedAppleVoiceID: $selectedAppleVoiceID,
                isKeyboardFocused: false,
                canStart: canStart,
                primaryButtonAccessibilityID: primaryButtonAccessibilityID,
                onStartRequested: onStartRequested,
                onRereadFromHere: onRereadFromHere,
                onVoiceChanged: onVoiceChanged
            )

            TableReadScriptPreviewView(
                tableRead: tableRead,
                pages: pages,
                activeHook: activeHook,
                onEditInWrite: onEditInWrite
            )
            .frame(minHeight: 160, maxHeight: 340)
        }
        .padding(DanteSpacing.spaceLG)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.settingsCardBackground, in: RoundedRectangle(cornerRadius: DanteRadius.mediaSurface, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DanteRadius.mediaSurface, style: .continuous)
                .strokeBorder(
                    colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                    lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                )
        )
        .shadow(
            color: palette.isDark ? .clear : Color.black.opacity(0.04),
            radius: 8,
            x: 0,
            y: 2
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tableReadStudioPanel")
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "speaker.wave.2.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.accentText)
            VStack(alignment: .leading, spacing: 2) {
                Text("Table Read")
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                Text("Listen to your script offline at target WPM with live word highlighting — skipping [stage cues], headings, and bold markers.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Text("100% Offline")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(palette.accentText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(palette.accentSubtle, in: Capsule())
        }
    }
}
