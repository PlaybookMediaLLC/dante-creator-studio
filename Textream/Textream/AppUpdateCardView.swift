//
//  AppUpdateCardView.swift
//  Dante for Creators
//
//  Floating bottom-right software update card with primary "Restart to Update →"
//  pill CTA and vertical overflow trigger (⋮) that opens an upward changes &
//  changelog dropdown. Compiled out completely in Mac App Store builds (`APP_STORE`).
//

#if !APP_STORE
import SwiftUI

struct AppUpdateFloatingCard: View {
    private enum AccessibilityFocusTarget: Hashable {
        case overflowTrigger
        case dropdownHeader
        case deferralNotice
    }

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

    @AccessibilityFocusState private var accessibilityFocus: AccessibilityFocusTarget?

    @State private var isPrimaryHovered = false
    @State private var isMenuHovered = false
    @State private var isCloseHovered = false
    @State private var isChangelogHovered = false
    @State private var isSettingsHovered = false
    @State private var isDismissHovered = false

    private var cardStrokeColor: Color {
        contrast == .increased ? palette.textSecondary : palette.borderStrong
    }

    private var dividerColor: Color {
        contrast == .increased ? palette.borderStrong : palette.borderSubtle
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
                                insertion: .opacity
                                    .combined(with: .scale(scale: 0.96, anchor: .bottomTrailing))
                                    .combined(with: .offset(y: 6)),
                                removal: .opacity
                                    .combined(with: .scale(scale: 0.97, anchor: .bottomTrailing))
                            )
                    )
            }

            compactActionCard
        }
        .onExitCommand {
            if isDropdownOpen {
                closeDropdown()
            }
        }
        .onChange(of: isDropdownOpen) { _, open in
            if open {
                accessibilityFocus = model.deferralNotice != nil ? .deferralNotice : .dropdownHeader
            } else {
                accessibilityFocus = .overflowTrigger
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
        .accessibilityLabel("Software update version \(model.version)")
    }

    private var primaryActionPill: some View {
        Button {
            onPrimaryAction()
        } label: {
            HStack(spacing: 7) {
                if model.phase.isDownloading {
                    ProgressView()
                        .controlSize(.mini)
                        .environment(\.colorScheme, .dark)
                        .accessibilityHidden(true)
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
        .onHover { hovering in
            isPrimaryHovered = hovering
        }
        .accessibilityLabel(primaryActionAccessibilityLabel)
        .accessibilityHint(primaryActionAccessibilityHint)
        .help(primaryActionHelpText)
    }

    /// Opaque, WCAG AA contrast-verified cobalt fills across idle, hover, and downloading states
    /// in both Dark and Light appearances (all >= 5.1:1 against white label ink).
    private var primaryPillFillColor: Color {
        if model.phase.isDownloading {
            return colorScheme == .dark
                ? Color(red: 53.0 / 255.0, green: 83.0 / 255.0, blue: 199.0 / 255.0)
                : Color(red: 48.0 / 255.0, green: 80.0 / 255.0, blue: 204.0 / 255.0)
        }
        if isPrimaryHovered {
            return colorScheme == .dark
                ? Color(red: 56.0 / 255.0, green: 90.0 / 255.0, blue: 230.0 / 255.0)
                : palette.accentText
        }
        return palette.accent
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
        .accessibilityFocused($accessibilityFocus, equals: .overflowTrigger)
        .onHover { hovering in
            isMenuHovered = hovering
        }
        .accessibilityLabel("Update changes and changelog")
        .accessibilityValue(overflowTriggerAccessibilityValue)
        .accessibilityHint(
            isDropdownOpen
                ? "Closes the update changes and changelog dropdown."
                : "Opens a dropdown with what changed in version \(model.version) and a link to the full changelog."
        )
        .help("What's new in v\(model.version) & changelog")
    }

    private var overflowTriggerAccessibilityValue: String {
        if isDropdownOpen {
            return "Expanded"
        }
        if model.deferralNotice != nil {
            return "Collapsed, notice available"
        }
        return "Collapsed"
    }

    private var overflowTriggerBackground: Color {
        if isDropdownOpen {
            return palette.elevatedSurfaceHover
        }
        return isMenuHovered ? palette.elevatedSurfaceHover.opacity(0.85) : Color.clear
    }

    // MARK: - Upward Changes & Changelog Dropdown

    private var changelogDropdownCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            dropdownHeader

            Rectangle()
                .fill(dividerColor)
                .frame(height: 1)

            if let notice = model.deferralNotice {
                deferralNoticeBanner(notice)

                Rectangle()
                    .fill(dividerColor)
                    .frame(height: 1)
            }

            dropdownChangesBody

            Rectangle()
                .fill(dividerColor)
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
        .accessibilityElement(children: .contain)
        .accessibilityLabel("What's new in version \(model.version)")
        .accessibilityAction(.escape) {
            closeDropdown()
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
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($accessibilityFocus, equals: .dropdownHeader)

                    statusBadge
                }

                versionMetadataRow
            }

            Spacer(minLength: 4)

            Button {
                closeDropdown()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isCloseHovered ? palette.textPrimary : palette.textTertiary)
                    .frame(width: 24, height: 24)
                    .background(
                        isCloseHovered ? palette.elevatedSurfaceHover : palette.surface,
                        in: Circle()
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
            .onHover { hovering in
                isCloseHovered = hovering
            }
            .accessibilityLabel("Close update details")
            .help("Close dropdown (Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var versionMetadataRow: some View {
        let hasCurrentVersion = model.currentVersion.map { !$0.isEmpty && $0 != model.version } ?? false
        let versionSummary: String = {
            if hasCurrentVersion, let currentVersion = model.currentVersion {
                return "Updating from version \(currentVersion) to version \(model.version)"
            }
            return "Version \(model.version)"
        }()
        let spokenMetadata: String = {
            if let publishedAt = model.releaseNotes.publishedAt {
                return "\(versionSummary), released \(publishedAt.formatted(date: .abbreviated, time: .omitted))"
            }
            return versionSummary
        }()

        return HStack(spacing: 5) {
            if hasCurrentVersion, let currentVersion = model.currentVersion {
                Text("v\(currentVersion) → v\(model.version)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text("Version \(model.version)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if let publishedAt = model.releaseNotes.publishedAt {
                Text("·")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textTertiary)
                    .accessibilityHidden(true)
                Text(publishedAt.formatted(date: .abbreviated, time: .omitted))
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textTertiary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenMetadata)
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
                    .accessibilityHidden(true)
            }
            Text(model.phase.statusBadgeLabel)
                .font(.system(size: 9.5, weight: .semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(colorScheme == .dark ? 0.16 : 0.12), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(contrast == .increased ? tint.opacity(0.6) : Color.clear, lineWidth: 1)
        )
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Status: \(model.phase.statusBadgeLabel)")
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
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Notice: \(notice)")
        .accessibilityFocused($accessibilityFocus, equals: .deferralNotice)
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
                    .scrollBounceBehavior(.basedOnSize)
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
                        Text(title)
                            .textCase(.uppercase)
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(palette.textTertiary)
                            .accessibilityAddTraits(.isHeader)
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
                        .accessibilityHidden(true)

                    Text("View Full Changelog")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textPrimary)

                    Spacer()

                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    isChangelogHovered ? palette.elevatedSurfaceHover : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isChangelogHovered = hovering
            }
            .accessibilityLabel("View full changelog for version \(model.version)")
            .accessibilityAddTraits(.isLink)
            .accessibilityHint("Opens the full changelog in your web browser.")
            .help("Open \(model.releaseNotes.releaseNotesURL.absoluteString)")

            HStack(spacing: 6) {
                Button {
                    closeDropdown()
                    onOpenUpdateSettings()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 10.5, weight: .medium))
                            .accessibilityHidden(true)
                        Text("Update Settings…")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(isSettingsHovered ? palette.textPrimary : palette.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        isSettingsHovered ? palette.elevatedSurfaceHover : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isSettingsHovered = hovering
                }
                .accessibilityHint("Opens software update preferences in Settings.")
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
                            isDismissHovered ? palette.elevatedSurfaceHover : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isDismissHovered = hovering
                }
                .accessibilityHint(
                    model.phase == .readyToInstall(version: model.version)
                        ? "Hides this update card. Version \(model.version) will still install automatically when you quit."
                        : "Hides this update reminder."
                )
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
#endif
