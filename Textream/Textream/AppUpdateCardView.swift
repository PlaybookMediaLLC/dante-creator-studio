//
//  AppUpdateCardView.swift
//  Dante for Creators
//
//  Floating bottom-right software update card with primary "Restart to Update →"
//  pill CTA and vertical overflow trigger (⋮) that opens an upward changes &
//  changelog dropdown. Pure presentation component with zero Sparkle imports.
//

import AppKit
import SwiftUI

struct AppUpdateFloatingCard: View {
    let model: AppUpdateCardModel
    @Binding var isDropdownOpen: Bool
    let palette: DantePalette
    let onPrimaryAction: () -> Void
    let onOpenChangelog: (URL) -> Void
    let onDismiss: () -> Void
    let onOpenUpdateSettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isPrimaryHovered = false
    @State private var isMenuHovered = false
    @State private var isChangelogHovered = false
    @State private var isSettingsHovered = false
    @State private var isDismissHovered = false

    private var cardStrokeColor: Color {
        contrast == .increased ? palette.textSecondary.opacity(0.6) : palette.borderStrong
    }

    private var cardShadowColor: Color {
        Color.black.opacity(colorScheme == .dark ? 0.48 : 0.14)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if isDropdownOpen {
                changelogDropdownCard
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)).combined(with: .offset(y: 6)),
                                removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .bottomTrailing))
                            )
                    )
            }

            compactActionCard
        }
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.86), value: isDropdownOpen)
        .onExitCommand {
            if isDropdownOpen {
                closeDropdown()
            }
        }
    }

    // MARK: - Compact Bottom-Right Pill Card

    private var compactActionCard: some View {
        HStack(spacing: 6) {
            primaryActionPill
            overflowMenuTrigger
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(
            palette.elevatedSurface,
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(cardStrokeColor, lineWidth: 1)
        )
        .shadow(color: cardShadowColor, radius: 16, x: 0, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Software update v\(model.version)")
    }

    private var primaryActionPill: some View {
        Button {
            onPrimaryAction()
        } label: {
            HStack(spacing: 7) {
                if model.phase.isDownloading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                }

                Text(model.phase.primaryButtonTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if model.phase.showsTrailingArrow {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 12, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 15)
            .padding(.vertical, 8)
            .background(
                primaryPillFillColor,
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(model.isPrimaryActionDisabled)
        .opacity(model.isPrimaryActionDisabled ? 0.82 : 1)
        .onHover { hovering in
            isPrimaryHovered = hovering
        }
        .accessibilityLabel(primaryActionAccessibilityLabel)
        .accessibilityHint(primaryActionAccessibilityHint)
        .help(primaryActionHelpText)
    }

    private var primaryPillFillColor: Color {
        if model.phase.isDownloading {
            return palette.accent.opacity(0.85)
        }
        return isPrimaryHovered ? palette.accent.opacity(0.9) : palette.accent
    }

    private var overflowMenuTrigger: some View {
        Button {
            toggleDropdown()
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "ellipsis")
                    .rotationEffect(.degrees(90))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(isDropdownOpen ? palette.textPrimary : palette.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(
                        overflowTriggerBackground,
                        in: Circle()
                    )
                    .contentShape(Circle())

                if model.deferralNotice != nil && !isDropdownOpen {
                    Circle()
                        .fill(palette.statusWarning)
                        .frame(width: 7, height: 7)
                        .offset(x: -2, y: 2)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isMenuHovered = hovering
        }
        .accessibilityLabel("Update changes and changelog")
        .accessibilityValue(isDropdownOpen ? "Expanded" : "Collapsed")
        .accessibilityHint("Opens a dropdown with what changed in version \(model.version) and a link to the full changelog.")
        .help("What's new in v\(model.version) & changelog")
    }

    private var overflowTriggerBackground: Color {
        if isDropdownOpen {
            return palette.surfaceHover
        }
        return isMenuHovered ? palette.surfaceHover.opacity(0.75) : Color.clear
    }

    // MARK: - Upward Changes & Changelog Dropdown

    private var changelogDropdownCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            dropdownHeader

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            if let notice = model.deferralNotice {
                deferralNoticeBanner(notice)

                Rectangle()
                    .fill(palette.borderSubtle)
                    .frame(height: 1)
            }

            dropdownChangesBody

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            dropdownFooter
        }
        .frame(width: 344)
        .background(
            palette.elevatedSurface,
            in: RoundedRectangle(cornerRadius: 13, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(cardStrokeColor, lineWidth: 1)
        )
        .shadow(color: cardShadowColor, radius: 22, x: 0, y: 8)
        .background {
            Button("") {
                closeDropdown()
            }
            .keyboardShortcut(.escape, modifiers: [])
            .frame(width: 0, height: 0)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var dropdownHeader: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(model.phase.dropdownTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)

                    statusBadge
                }

                HStack(spacing: 5) {
                    if let currentVersion = model.currentVersion, !currentVersion.isEmpty, currentVersion != model.version {
                        Text("v\(currentVersion) → v\(model.version)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                    } else {
                        Text("Version \(model.version)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                    }

                    if let publishedAt = model.releaseNotes.publishedAt {
                        Text("·")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textTertiary)
                        Text(publishedAt.formatted(date: .abbreviated, time: .omitted))
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textTertiary)
                    }
                }
            }

            Spacer(minLength: 4)

            Button {
                closeDropdown()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .frame(width: 22, height: 22)
                    .background(palette.surface, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close update details")
            .help("Close dropdown (Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var statusBadge: some View {
        let tint: Color = {
            switch model.phase {
            case .readyToInstall:
                return palette.statusSuccess
            case .updateAvailable:
                return palette.accentText
            case .downloading:
                return palette.statusWarningText
            }
        }()

        return HStack(spacing: 3) {
            if case .readyToInstall = model.phase {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 9, weight: .semibold))
            }
            Text(model.phase.statusBadgeLabel)
                .font(.system(size: 9.5, weight: .semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(colorScheme == .dark ? 0.16 : 0.12), in: Capsule())
        .fixedSize()
    }

    private func deferralNoticeBanner(_ notice: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.statusWarningText)
                .padding(.top, 1)
                .accessibilityHidden(true)

            Text(notice)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.statusWarning.opacity(colorScheme == .dark ? 0.12 : 0.09))
    }

    private var dropdownChangesBody: some View {
        Group {
            if model.releaseNotes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.phase.emptyNotesSummary)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("Open the full changelog below to inspect every change in this release.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ViewThatFits(in: .vertical) {
                    changesListContent
                    ScrollView(.vertical, showsIndicators: true) {
                        changesListContent
                    }
                }
                .frame(maxHeight: 224)
            }
        }
    }

    private var changesListContent: some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach(model.releaseNotes.sections) { section in
                VStack(alignment: .leading, spacing: 6) {
                    if let title = section.title, !title.isEmpty {
                        Text(title.uppercased())
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(palette.textTertiary)
                    }

                    ForEach(Array(section.items.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .top, spacing: 8) {
                            Circle()
                                .fill(palette.accent)
                                .frame(width: 5, height: 5)
                                .padding(.top, 6)
                                .accessibilityHidden(true)

                            Text(item)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var dropdownFooter: some View {
        VStack(spacing: 4) {
            Button {
                onOpenChangelog(model.releaseNotes.releaseNotesURL)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.accentText)
                        .frame(width: 16)

                    Text("View Full Changelog")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textPrimary)

                    Spacer()

                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    isChangelogHovered ? palette.surfaceHover : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isChangelogHovered = hovering
            }
            .accessibilityLabel("View full changelog for version \(model.version)")
            .help("Open \(model.releaseNotes.releaseNotesURL.absoluteString)")

            HStack(spacing: 6) {
                Button {
                    closeDropdown()
                    onOpenUpdateSettings()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 10.5, weight: .medium))
                        Text("Update Settings…")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(isSettingsHovered ? palette.textPrimary : palette.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        isSettingsHovered ? palette.surfaceHover : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isSettingsHovered = hovering
                }
                .help("Configure automatic update checks and downloads")

                Spacer()

                Button {
                    closeDropdown()
                    onDismiss()
                } label: {
                    Text(model.phase.dismissActionTitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isDismissHovered ? palette.textPrimary : palette.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            isDismissHovered ? palette.surfaceHover : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isDismissHovered = hovering
                }
                .help(
                    model.phase == .readyToInstall(version: model.version)
                        ? "Hide this card — Dante v\(model.version) will still install automatically when you quit"
                        : "Hide this update reminder"
                )
            }
            .padding(.horizontal, 2)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
    }

    // MARK: - Helpers

    private func toggleDropdown() {
        if reduceMotion {
            isDropdownOpen.toggle()
        } else {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                isDropdownOpen.toggle()
            }
        }
    }

    private func closeDropdown() {
        guard isDropdownOpen else { return }
        if reduceMotion {
            isDropdownOpen = false
        } else {
            withAnimation(.easeOut(duration: 0.16)) {
                isDropdownOpen = false
            }
        }
    }

    private var primaryActionAccessibilityLabel: String {
        switch model.phase {
        case .readyToInstall(let version):
            return "Restart to update to version \(version)"
        case .updateAvailable(let version):
            return "Update to version \(version)"
        case .downloading(let version):
            return "Downloading version \(version)"
        }
    }

    private var primaryActionAccessibilityHint: String {
        switch model.phase {
        case .readyToInstall:
            return "Restarts Dante for Creators and installs the verified update."
        case .updateAvailable:
            return "Downloads and installs the verified update."
        case .downloading:
            return "Update is downloading in the background."
        }
    }

    private var primaryActionHelpText: String {
        switch model.phase {
        case .readyToInstall(let version):
            return "Restart Dante for Creators to install verified update v\(version)"
        case .updateAvailable(let version):
            return "Download and install verified update v\(version)"
        case .downloading(let version):
            return "Downloading verified update v\(version) in the background…"
        }
    }
}
