//
//  LinkedFileStatusBar.swift
//  Dante for Creators
//
//  Shared cross-platform SwiftUI presentation for Two-Way Local File Sync (`#42`).
//  Pure `Foundation` + `SwiftUI` (zero AppKit/UIKit imports), macOS 14+ / Swift 5.9
//  & Swift 6 compatible. Reads per-script `LinkedScriptFileViewState` inside leaf
//  child views so sync status updates never invalidate `ContentView.body` or
//  `RootView.body`.
//

import Foundation
import SwiftUI

// MARK: - View Action Callbacks

struct LinkedFileViewActions {
    let onToggleWriteBack: (Bool) -> Void
    let onReloadFromDisk: () -> Void
    let onWriteToDiskNow: () -> Void
    let onResolveUseExternal: () -> Void
    let onResolveKeepLocal: () -> Void
    let onRetry: () -> Void
    let onRelocate: () -> Void
    let onUnlink: () -> Void
    let onRevealInFinder: (() -> Void)?

    init(
        onToggleWriteBack: @escaping (Bool) -> Void,
        onReloadFromDisk: @escaping () -> Void,
        onWriteToDiskNow: @escaping () -> Void,
        onResolveUseExternal: @escaping () -> Void,
        onResolveKeepLocal: @escaping () -> Void,
        onRetry: @escaping () -> Void,
        onRelocate: @escaping () -> Void,
        onUnlink: @escaping () -> Void,
        onRevealInFinder: (() -> Void)? = nil
    ) {
        self.onToggleWriteBack = onToggleWriteBack
        self.onReloadFromDisk = onReloadFromDisk
        self.onWriteToDiskNow = onWriteToDiskNow
        self.onResolveUseExternal = onResolveUseExternal
        self.onResolveKeepLocal = onResolveKeepLocal
        self.onRetry = onRetry
        self.onRelocate = onRelocate
        self.onUnlink = onUnlink
        self.onRevealInFinder = onRevealInFinder
    }
}

// MARK: - Isolated Leaf Chrome Wrapper (Observes Only One Script's ViewState)

/// Leaf observer view placed in macOS `editorCanvas` or iOS `editorPanel` /
/// `ExpandedScriptEditor`. Reading `viewState` here isolates SwiftUI invalidation
/// from parent editor canvases. Callers should attach `.id(viewState.scriptID)`.
struct LinkedFileEditorChrome: View {
    let viewState: LinkedScriptFileViewState
    let compact: Bool
    let maxWidth: CGFloat?
    let actions: LinkedFileViewActions
    var onPopoverOpened: (() -> Void)? = nil
    var onStatusAnnouncement: ((String, Bool) -> Void)? = nil

    @State private var isShowingInspector = false
    @State private var lastAnnouncedReloadAt: Date = .distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let presentation = viewState.presentation
        VStack(spacing: 0) {
            LinkedFileSubBar(
                state: presentation,
                compact: compact,
                isInspectorPresented: $isShowingInspector,
                actions: actions,
                onPopoverOpened: onPopoverOpened
            )
            .equatable()
            .frame(maxWidth: maxWidth ?? .infinity, alignment: .leading)
            .padding(.horizontal, compact ? 0 : 28)
            .padding(.vertical, compact ? 4 : 5)

            if presentation.status.needsBannerAttention {
                LinkedFileAlertBanner(
                    state: presentation,
                    compact: compact,
                    actions: actions
                )
                .equatable()
                .frame(maxWidth: maxWidth ?? .infinity, alignment: .leading)
                .padding(.horizontal, compact ? 0 : 28)
                .padding(.bottom, compact ? 6 : 8)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: presentation.status)
        .onChange(of: viewState.status) { oldStatus, newStatus in
            switch newStatus {
            case .conflict:
                onStatusAnnouncement?(
                    "Sync conflict with \(viewState.displayFileName). Choose disk version or Dante version.",
                    true
                )
            case .unavailable(let reason):
                onStatusAnnouncement?(
                    "\(reason.headline) for \(viewState.displayFileName). Local copy preserved.",
                    true
                )
            case .synced:
                if oldStatus.isConflict || oldStatus.isUnavailable {
                    onStatusAnnouncement?("Synced with \(viewState.displayFileName).", false)
                }
            case .localChangesPending:
                break
            }
        }
        .onChange(of: viewState.lastReloadNotice) { _, notice in
            guard notice != nil else { return }
            let now = Date()
            if now.timeIntervalSince(lastAnnouncedReloadAt) >= 4.0 {
                lastAnnouncedReloadAt = now
                onStatusAnnouncement?("Updated script from \(viewState.displayFileName).", false)
            }
        }
    }
}

// MARK: - Slim Sub-Bar / Status Pill (WCAG 1.4.1 Semantic Icon + Text)

struct LinkedFileSubBar: View, Equatable {
    let state: LinkedFilePresentationState
    let compact: Bool
    @Binding var isInspectorPresented: Bool
    let actions: LinkedFileViewActions
    var onPopoverOpened: (() -> Void)? = nil

    static func == (lhs: LinkedFileSubBar, rhs: LinkedFileSubBar) -> Bool {
        lhs.state == rhs.state
            && lhs.compact == rhs.compact
            && lhs.isInspectorPresented == rhs.isInspectorPresented
    }

    @State private var pendingRelocateAfterDismiss = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var statusVisual: LinkedFileStatusVisual {
        LinkedFileStatusVisual.resolve(state: state, palette: palette)
    }

    var body: some View {
        let visual = statusVisual
        let strokeColor: Color = colorSchemeContrast == .increased
            ? visual.tint.opacity(0.85)
            : palette.borderSubtle
        let pillBackground: Color = compact ? palette.canvasBackground : palette.surface

        HStack(spacing: 8) {
            let pillButton = Button {
                onPopoverOpened?()
                isInspectorPresented.toggle()
            } label: {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        // Two-row reflow so displayFileName is never crushed to 0pt at AX1–AX5 (UI-5).
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: visual.symbolName)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(visual.tint)
                                    .accessibilityHidden(true)

                                Text(state.displayFileName)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)

                                Spacer(minLength: 4)

                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(palette.textTertiary)
                                    .accessibilityHidden(true)
                            }
                            Text(visual.badgeText)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(visual.tint)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(visual.tint.opacity(0.14), in: Capsule())
                        }
                    } else {
                        HStack(spacing: 6) {
                            Image(systemName: visual.symbolName)
                                .font(compact ? .caption.weight(.semibold) : .system(size: 11, weight: .semibold))
                                .foregroundStyle(visual.tint)
                                .accessibilityHidden(true)

                            Text(state.displayFileName)
                                .font(compact ? .caption.weight(.semibold) : .system(size: 11.5, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Text(visual.badgeText)
                                .font(compact ? .caption2.weight(.semibold) : .system(size: 10, weight: .semibold))
                                .foregroundStyle(visual.tint)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(visual.tint.opacity(0.14), in: Capsule())
                                .fixedSize()

                            Image(systemName: "chevron.down")
                                .font(compact ? .caption2.weight(.bold) : .system(size: 8.5, weight: .bold))
                                .foregroundStyle(palette.textTertiary)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .padding(.horizontal, compact ? 10 : 8)
                .padding(.vertical, compact ? 8 : 4)
                .frame(minHeight: compact ? 44 : 24)
                .background(pillBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(strokeColor, lineWidth: colorSchemeContrast == .increased ? 1.5 : 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Linked file \(state.displayFileName)")
            .accessibilityValue(visual.accessibilitySummary(state: state))
            .accessibilityHint("Opens linked file sync options")

            if compact {
                // Use native `.sheet(onDismiss:)` on compact iOS so Relocate File… never
                // collides with a dismissing modal popover (UI-3).
                pillButton
                    .sheet(
                        isPresented: $isInspectorPresented,
                        onDismiss: {
                            if pendingRelocateAfterDismiss {
                                pendingRelocateAfterDismiss = false
                                actions.onRelocate()
                            }
                        }
                    ) {
                        LinkedFileInspectorPopover(
                            state: state,
                            compact: true,
                            actions: actions,
                            onDismiss: { isInspectorPresented = false },
                            onRequestRelocate: {
                                pendingRelocateAfterDismiss = true
                                isInspectorPresented = false
                            }
                        )
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                    }
            } else {
                pillButton
                    .popover(isPresented: $isInspectorPresented, arrowEdge: .bottom) {
                        LinkedFileInspectorPopover(
                            state: state,
                            compact: false,
                            actions: actions,
                            onDismiss: { isInspectorPresented = false },
                            onRequestRelocate: {
                                isInspectorPresented = false
                                actions.onRelocate()
                            }
                        )
                    }
            }

            if !compact && !dynamicTypeSize.isAccessibilitySize {
                if state.isDeferredDuringSession {
                    Label("External edit queued until prompter stops", systemImage: "clock.badge.exclamationmark")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.statusWarningText)
                        .lineLimit(1)
                } else if let notice = state.lastReloadNotice {
                    Label(notice, systemImage: "arrow.down.circle.fill")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.statusSuccess)
                        .lineLimit(1)
                } else if !state.parentDisplay.isEmpty {
                    Text(state.parentDisplay)
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }

            Spacer(minLength: 0)
        }
    }
}

// MARK: - Linked File Inspector Popover / Sheet

struct LinkedFileInspectorPopover: View {
    let state: LinkedFilePresentationState
    let compact: Bool
    let actions: LinkedFileViewActions
    let onDismiss: () -> Void
    let onRequestRelocate: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var statusVisual: LinkedFileStatusVisual {
        LinkedFileStatusVisual.resolve(state: state, palette: palette)
    }

    var body: some View {
        let visual = statusVisual
        let content = ScrollView {
            VStack(alignment: .leading, spacing: compact ? 14 : 12) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: visual.symbolName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(visual.tint)
                        .padding(.top, 2)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.displayFileName)
                            .font(compact ? .headline : .subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !state.parentDisplay.isEmpty {
                            Text(state.parentDisplay)
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(visual.detailLine)
                            .font(.caption)
                            .foregroundStyle(visual.tint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)

                    if compact {
                        Button("Done") {
                            onDismiss()
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                }

                if state.isDeferredDuringSession {
                    Label("External edit queued until editing or prompter stops.", systemImage: "clock.badge.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(palette.statusWarningText)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let notice = state.lastReloadNotice {
                    Label(notice, systemImage: "arrow.down.circle.fill")
                        .font(.caption)
                        .foregroundStyle(palette.statusSuccess)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        "Two-Way Write-Back",
                        isOn: Binding(
                            get: { state.writeBackEnabled },
                            set: { actions.onToggleWriteBack($0) }
                        )
                    )
                    .font(compact ? .subheadline.weight(.medium) : .footnote.weight(.medium))

                    Text(
                        state.writeBackEnabled
                            ? "Edits in Dante automatically write back to \(state.displayFileName), preserving YAML frontmatter."
                            : "Reloads external edits from \(state.displayFileName). Edits made in Dante stay in Dante until you write back."
                    )
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if case .localChangesPending = state.status {
                    HStack(spacing: 8) {
                        Image(systemName: "pencil.circle.fill")
                            .foregroundStyle(palette.statusWarningText)
                            .accessibilityHidden(true)
                        Text("Local edits not written to disk yet.")
                            .font(.caption)
                            .foregroundStyle(palette.statusWarningText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.statusWarning.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                    Button {
                        onDismiss()
                        actions.onWriteToDiskNow()
                    } label: {
                        Label("Write to File Now", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity, minHeight: compact ? 44 : nil, alignment: .leading)
                    }
                    .buttonStyle(.borderedProminent)
                }

                Divider()

                VStack(alignment: .leading, spacing: compact ? 2 : 6) {
                    Button {
                        onDismiss()
                        actions.onReloadFromDisk()
                    } label: {
                        Label("Reload from File", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity, minHeight: compact ? 44 : nil, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Reload script from \(state.displayFileName)")

                    if let onReveal = actions.onRevealInFinder {
                        Button {
                            onDismiss()
                            onReveal()
                        } label: {
                            Label("Reveal in Finder", systemImage: "folder")
                                .frame(maxWidth: .infinity, minHeight: compact ? 44 : nil, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                    }

                    Button {
                        onRequestRelocate()
                    } label: {
                        Label("Relocate File…", systemImage: "doc.badge.gearshape")
                            .frame(maxWidth: .infinity, minHeight: compact ? 44 : nil, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)

                    Divider()

                    Button(role: .destructive) {
                        onDismiss()
                        actions.onUnlink()
                    } label: {
                        Label("Unlink (Keep Local Copy)", systemImage: "minus.circle")
                            .frame(maxWidth: .infinity, minHeight: compact ? 44 : nil, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                }
                .font(compact ? .subheadline : .footnote)
            }
            .padding(compact ? 18 : 14)
        }

        if compact {
            content
        } else {
            content
                .frame(minWidth: 270, idealWidth: 300, maxWidth: 340)
                .frame(maxHeight: 420)
        }
    }
}

// MARK: - Inline Conflict / Missing / Offline Alert Banner

struct LinkedFileAlertBanner: View, Equatable {
    let state: LinkedFilePresentationState
    let compact: Bool
    let actions: LinkedFileViewActions

    static func == (lhs: LinkedFileAlertBanner, rhs: LinkedFileAlertBanner) -> Bool {
        lhs.state == rhs.state && lhs.compact == rhs.compact
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        switch state.status {
        case .conflict(let conflict):
            conflictBanner(conflict)
        case .unavailable(let reason):
            unavailableBanner(reason)
        case .synced, .localChangesPending:
            EmptyView()
        }
    }

    private func conflictBanner(_ conflict: LinkedFileConflict) -> some View {
        let tint = palette.statusWarningText
        let borderColor = colorSchemeContrast == .increased ? tint.opacity(0.9) : tint.opacity(0.45)

        let provenance: String = {
            let diskWords = "\(conflict.diskWordCount) \(conflict.diskWordCount == 1 ? "word" : "words")"
            let localWords = "\(conflict.localWordCount) \(conflict.localWordCount == 1 ? "word" : "words")"
            if let mod = conflict.diskModifiedAt {
                return "Disk: \(diskWords) (\(LinkedFileStatusVisual.relativeTime(mod))) · Dante: \(localWords)"
            }
            return "Disk: \(diskWords) · Dante: \(localWords)"
        }()

        let message = VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text("Sync conflict with \(state.displayFileName)")
                    .font(compact ? .footnote.weight(.semibold) : .system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(provenance)
                .font(compact ? .caption : .system(size: 10.5))
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        let buttons = adaptiveButtonGroup {
            Button {
                actions.onResolveUseExternal()
            } label: {
                Text("Use Disk Version")
                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
                    .frame(minHeight: compact ? 44 : nil)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Use disk version from \(state.displayFileName)")

            Button {
                actions.onResolveKeepLocal()
            } label: {
                Text("Keep Dante & Overwrite Disk")
                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
                    .frame(minHeight: compact ? 44 : nil)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("Keep Dante version and overwrite \(state.displayFileName)")
        }

        return bannerContainer(tint: palette.statusWarning, borderColor: borderColor, message: message, buttons: buttons)
    }

    private func unavailableBanner(_ reason: LinkedFileUnavailableReason) -> some View {
        let fgTint = reason.isWarningSeverity ? palette.statusWarningText : palette.statusDanger
        let bgTint = reason.isWarningSeverity ? palette.statusWarning : palette.statusDanger
        let borderColor = colorSchemeContrast == .increased ? fgTint.opacity(0.9) : fgTint.opacity(0.45)

        let message = VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: reason.symbolName)
                    .foregroundStyle(fgTint)
                    .accessibilityHidden(true)
                Text("\(reason.headline) · \(state.displayFileName)")
                    .font(compact ? .footnote.weight(.semibold) : .system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(reason.detail)
                .font(compact ? .caption : .system(size: 10.5))
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        let buttons = adaptiveButtonGroup {
            Button {
                actions.onRetry()
            } label: {
                Text("Retry")
                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
                    .frame(minHeight: compact ? 44 : nil)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Retry accessing \(state.displayFileName)")

            Button {
                actions.onRelocate()
            } label: {
                Text("Relocate…")
                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
                    .frame(minHeight: compact ? 44 : nil)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("Relocate \(state.displayFileName)")

            Button(role: .destructive) {
                actions.onUnlink()
            } label: {
                Text("Unlink")
                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
                    .frame(minHeight: compact ? 44 : nil)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Unlink \(state.displayFileName) and keep local copy")
        }

        return bannerContainer(tint: bgTint, borderColor: borderColor, message: message, buttons: buttons)
    }

    @ViewBuilder
    private func adaptiveButtonGroup<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        // ViewThatFits guarantees 375pt iPhone conflict buttons never overflow horizontally (UI-5).
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                content()
            }
            .controlSize(compact ? .regular : .small)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    content()
                }
                VStack(alignment: .leading, spacing: 8) {
                    content()
                }
            }
            .controlSize(compact ? .regular : .small)
        }
    }

    private func bannerContainer<Message: View, Buttons: View>(
        tint: Color,
        borderColor: Color,
        message: Message,
        buttons: Buttons
    ) -> some View {
        Group {
            if compact || dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    message
                    buttons
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 10) {
                        message
                        Spacer(minLength: 8)
                        buttons
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        message
                        buttons
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor, lineWidth: colorSchemeContrast == .increased ? 1.5 : 1)
        )
    }
}

// MARK: - Semantic Visual Mapping (WCAG 1.4.1 & AA Contrast)

private struct LinkedFileStatusVisual {
    let symbolName: String
    let badgeText: String
    let detailLine: String
    let tint: Color

    func accessibilitySummary(state: LinkedFilePresentationState) -> String {
        let mode = state.writeBackEnabled ? "Two-way sync" : "Read-only watch"
        if case .synced = state.status {
            return "\(mode), synced"
        }
        return "\(mode), \(badgeText)"
    }

    static func resolve(state: LinkedFilePresentationState, palette: DantePalette) -> LinkedFileStatusVisual {
        switch state.status {
        case .synced(let lastSynced):
            let rel = relativeTime(lastSynced)
            if state.writeBackEnabled {
                return LinkedFileStatusVisual(
                    symbolName: "arrow.triangle.2.circlepath.circle.fill",
                    badgeText: "2-Way",
                    detailLine: "Two-way synced · \(rel)",
                    tint: palette.statusSuccess
                )
            } else {
                return LinkedFileStatusVisual(
                    symbolName: "arrow.down.doc.fill",
                    badgeText: "Watch",
                    detailLine: "Watching file · \(rel)",
                    tint: palette.statusSuccess
                )
            }

        case .localChangesPending:
            return LinkedFileStatusVisual(
                symbolName: "pencil.circle.fill",
                badgeText: "Local Edits",
                detailLine: state.writeBackEnabled ? "Syncing local edits…" : "Local edits in Dante (read-only watch)",
                tint: palette.statusWarningText
            )

        case .conflict:
            return LinkedFileStatusVisual(
                symbolName: "exclamationmark.triangle.fill",
                badgeText: "Conflict",
                detailLine: "Both disk and Dante changed — choose a version",
                tint: palette.statusWarningText
            )

        case .unavailable(let reason):
            return LinkedFileStatusVisual(
                symbolName: reason.symbolName,
                badgeText: reason.shortLabel,
                detailLine: reason.headline,
                tint: reason.isWarningSeverity ? palette.statusWarningText : palette.statusDanger
            )
        }
    }

    static func relativeTime(_ date: Date) -> String {
        let elapsed = max(0, Int(Date().timeIntervalSince(date)))
        if elapsed < 5 { return "just now" }
        if elapsed < 60 { return "\(elapsed)s ago" }
        let mins = elapsed / 60
        if mins < 60 { return "\(mins)m ago" }
        let hours = mins / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }
}
