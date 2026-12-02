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
    let onToggleSplitOnHeadings: ((Bool) -> Void)?
    let onReloadFromDisk: () -> Void
    let onWriteToDiskNow: () -> Void
    let onResolveUseExternal: () -> Void
    let onResolveKeepLocal: () -> Void
    let onLoadConflictDiff: (() async -> LinkedFileConflictDiffSnapshot?)?
    let onRetry: () -> Void
    let onRelocate: () -> Void
    let onUnlink: () -> Void
    let onRevealInFinder: (() -> Void)?

    init(
        onToggleWriteBack: @escaping (Bool) -> Void,
        onToggleSplitOnHeadings: ((Bool) -> Void)? = nil,
        onReloadFromDisk: @escaping () -> Void,
        onWriteToDiskNow: @escaping () -> Void,
        onResolveUseExternal: @escaping () -> Void,
        onResolveKeepLocal: @escaping () -> Void,
        onLoadConflictDiff: (() async -> LinkedFileConflictDiffSnapshot?)? = nil,
        onRetry: @escaping () -> Void,
        onRelocate: @escaping () -> Void,
        onUnlink: @escaping () -> Void,
        onRevealInFinder: (() -> Void)? = nil
    ) {
        self.onToggleWriteBack = onToggleWriteBack
        self.onToggleSplitOnHeadings = onToggleSplitOnHeadings
        self.onReloadFromDisk = onReloadFromDisk
        self.onWriteToDiskNow = onWriteToDiskNow
        self.onResolveUseExternal = onResolveUseExternal
        self.onResolveKeepLocal = onResolveKeepLocal
        self.onLoadConflictDiff = onLoadConflictDiff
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
    @State private var isShowingConflictDiff = false
    @State private var lastAnnouncedReloadAt: Date = .distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let presentation = viewState.presentation
        let openConflictDiff: (() -> Void)? = actions.onLoadConflictDiff != nil
            ? { isShowingConflictDiff = true }
            : nil

        VStack(spacing: 0) {
            LinkedFileSubBar(
                state: presentation,
                compact: compact,
                isInspectorPresented: $isShowingInspector,
                actions: actions,
                onPopoverOpened: onPopoverOpened,
                onOpenConflictDiff: openConflictDiff
            )
            .equatable()
            .frame(maxWidth: maxWidth ?? .infinity, alignment: .leading)
            .padding(.horizontal, compact ? 0 : 28)
            .padding(.vertical, compact ? 4 : 5)

            if presentation.status.needsBannerAttention {
                LinkedFileAlertBanner(
                    state: presentation,
                    compact: compact,
                    actions: actions,
                    onOpenConflictDiff: openConflictDiff
                )
                .equatable()
                .frame(maxWidth: maxWidth ?? .infinity, alignment: .leading)
                .padding(.horizontal, compact ? 0 : 28)
                .padding(.bottom, compact ? 6 : 8)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: presentation.status)
        .sheet(isPresented: $isShowingConflictDiff) {
            if let loadDiff = actions.onLoadConflictDiff {
                let sheet = LinkedFileConflictDiffSheet(
                    displayFileName: presentation.displayFileName,
                    compact: compact,
                    loadSnapshot: loadDiff,
                    onUseDisk: {
                        isShowingConflictDiff = false
                        actions.onResolveUseExternal()
                    },
                    onKeepLocal: {
                        isShowingConflictDiff = false
                        actions.onResolveKeepLocal()
                    },
                    onDismiss: {
                        isShowingConflictDiff = false
                    }
                )
                if compact {
                    sheet
                        .presentationDetents([.large])
                        .presentationDragIndicator(.visible)
                } else {
                    sheet
                }
            }
        }
        .onChange(of: viewState.status) { oldStatus, newStatus in
            if !newStatus.isConflict && isShowingConflictDiff {
                isShowingConflictDiff = false
            }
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
    var onOpenConflictDiff: (() -> Void)? = nil

    static func == (lhs: LinkedFileSubBar, rhs: LinkedFileSubBar) -> Bool {
        lhs.state == rhs.state
            && lhs.compact == rhs.compact
            && lhs.isInspectorPresented == rhs.isInspectorPresented
            && (lhs.onOpenConflictDiff == nil) == (rhs.onOpenConflictDiff == nil)
    }

    @State private var pendingRelocateAfterDismiss = false
    @State private var pendingConflictDiffAfterDismiss = false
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
                // Use native `.sheet(onDismiss:)` on compact iOS so Relocate File… or
                // Compare Changes… never collides with a dismissing modal sheet (UI-3).
                pillButton
                    .sheet(
                        isPresented: $isInspectorPresented,
                        onDismiss: {
                            if pendingRelocateAfterDismiss {
                                pendingRelocateAfterDismiss = false
                                actions.onRelocate()
                            } else if pendingConflictDiffAfterDismiss {
                                pendingConflictDiffAfterDismiss = false
                                onOpenConflictDiff?()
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
                            },
                            onRequestCompareDiff: onOpenConflictDiff != nil ? {
                                pendingConflictDiffAfterDismiss = true
                                isInspectorPresented = false
                            } : nil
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
                            },
                            onRequestCompareDiff: onOpenConflictDiff != nil ? {
                                isInspectorPresented = false
                                onOpenConflictDiff?()
                            } : nil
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
    var onRequestCompareDiff: (() -> Void)? = nil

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

                if let onToggleSplitOnHeadings = actions.onToggleSplitOnHeadings {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(
                            "Split # Headings into Pages",
                            isOn: Binding(
                                get: { state.splitOnHeadings },
                                set: { onToggleSplitOnHeadings($0) }
                            )
                        )
                        .font(compact ? .subheadline.weight(.medium) : .footnote.weight(.medium))
                        .accessibilityHint("Splits level-1 Markdown headings into separate Dante pages while preserving lossless file sync.")

                        Text(
                            state.splitOnHeadings
                                ? "Level-1 # headings split \(state.displayFileName) into separate Dante pages and sync cleanly both ways."
                                : "Keeps \(state.displayFileName) as a single page. Enable to split at # headings."
                        )
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if state.status.isConflict, let onRequestCompareDiff {
                    Button {
                        onRequestCompareDiff()
                    } label: {
                        Label("Compare Changes…", systemImage: "arrow.left.arrow.right")
                            .frame(maxWidth: .infinity, minHeight: compact ? 44 : nil, alignment: .leading)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Compare changes between Dante and \(state.displayFileName)")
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
    var onOpenConflictDiff: (() -> Void)? = nil

    static func == (lhs: LinkedFileAlertBanner, rhs: LinkedFileAlertBanner) -> Bool {
        lhs.state == rhs.state
            && lhs.compact == rhs.compact
            && (lhs.onOpenConflictDiff == nil) == (rhs.onOpenConflictDiff == nil)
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
            if let onOpenConflictDiff {
                Button {
                    onOpenConflictDiff()
                } label: {
                    Label("Compare Changes…", systemImage: "arrow.left.arrow.right")
                        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
                        .frame(minHeight: compact ? 44 : nil)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Compare changes between Dante and \(state.displayFileName)")
            }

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

// MARK: - Adaptive Side-by-Side Conflict Diff Sheet (Follow-Up #3)

enum LinkedFileDiffCompactMode: String, CaseIterable, Identifiable {
    case unified = "Unified"
    case sideBySide = "Split"
    case localOnly = "Dante"
    case diskOnly = "Disk"

    var id: String { rawValue }
}

struct LinkedFileConflictDiffSheet: View {
    let displayFileName: String
    let compact: Bool
    let loadSnapshot: () async -> LinkedFileConflictDiffSnapshot?
    let onUseDisk: () -> Void
    let onKeepLocal: () -> Void
    let onDismiss: () -> Void
    var preloadedSnapshot: LinkedFileConflictDiffSnapshot? = nil

    @State private var snapshot: LinkedFileConflictDiffSnapshot?
    @State private var isLoading: Bool
    @State private var loadFailed = false
    @State private var reloadToken = 0
    @State private var showChangesOnly = false
    @State private var compactMode: LinkedFileDiffCompactMode = .unified

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        displayFileName: String,
        compact: Bool,
        loadSnapshot: @escaping () async -> LinkedFileConflictDiffSnapshot?,
        onUseDisk: @escaping () -> Void,
        onKeepLocal: @escaping () -> Void,
        onDismiss: @escaping () -> Void,
        preloadedSnapshot: LinkedFileConflictDiffSnapshot? = nil
    ) {
        self.displayFileName = displayFileName
        self.compact = compact
        self.loadSnapshot = loadSnapshot
        self.onUseDisk = onUseDisk
        self.onKeepLocal = onKeepLocal
        self.onDismiss = onDismiss
        self.preloadedSnapshot = preloadedSnapshot
        _snapshot = State(initialValue: preloadedSnapshot)
        _isLoading = State(initialValue: preloadedSnapshot == nil)
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var visibleRows: [LinkedFileDiffRow] {
        guard let snapshot else { return [] }
        if showChangesOnly {
            return snapshot.rows.filter { $0.kind != .unchanged }
        }
        return snapshot.rows
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection

            Divider()

            diffBodySection

            Divider()

            footerSection
        }
        .background(palette.canvasBackground)
        .frame(
            minWidth: compact ? nil : 720,
            idealWidth: compact ? nil : 900,
            maxWidth: compact ? .infinity : 1080,
            minHeight: compact ? nil : 480,
            idealHeight: compact ? nil : 640,
            maxHeight: compact ? .infinity : 780
        )
        .task(id: reloadToken) {
            if reloadToken == 0, preloadedSnapshot != nil {
                isLoading = false
                loadFailed = false
                return
            }
            isLoading = true
            loadFailed = false
            let loaded = await loadSnapshot()
            guard !Task.isCancelled else { return }
            snapshot = loaded
            isLoading = false
            loadFailed = (loaded == nil)
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(compact ? .title3 : .headline)
                    .foregroundStyle(palette.statusWarningText)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Compare Changes")
                        .font(compact ? .headline : .title3.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text(displayFileName)
                        .font(compact ? .caption : .footnote)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                Button {
                    reloadToken += 1
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: compact ? 44 : 28, minHeight: compact ? 44 : 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(isLoading)
                .accessibilityLabel("Refresh comparison from disk")

                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(minWidth: compact ? 44 : 28, minHeight: compact ? 44 : 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Close comparison")
            }

            if let snapshot {
                summaryControlsBar(snapshot: snapshot)

                if snapshot.wasTruncated {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(palette.statusWarningText)
                            .accessibilityHidden(true)
                        Text(
                            "Showing the first \(LinkedScriptDiffEngine.maxLinesPerSide) lines per side "
                                + "(+\(snapshot.omittedLocalLines) Dante / +\(snapshot.omittedDiskLines) disk lines omitted). "
                                + "Resolving still applies the complete file."
                        )
                        .font(.caption)
                        .foregroundStyle(palette.statusWarningText)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.statusWarning.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }

            if compact {
                Picker("View Mode", selection: $compactMode) {
                    ForEach(LinkedFileDiffCompactMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Conflict comparison layout")
            }
        }
        .padding(.horizontal, compact ? 16 : 20)
        .padding(.vertical, compact ? 14 : 14)
        .background(palette.surface)
    }

    @ViewBuilder
    private func summaryControlsBar(snapshot: LinkedFileConflictDiffSnapshot) -> some View {
        let statsPills = HStack(spacing: 6) {
            diffStatPill(
                symbol: "~",
                label: "\(snapshot.modifiedCount) changed",
                tint: palette.statusWarningText,
                bg: palette.statusWarning.opacity(0.14)
            )
            diffStatPill(
                symbol: "−",
                label: "\(snapshot.localOnlyCount) Dante",
                tint: palette.accentText,
                bg: palette.accentSubtle
            )
            diffStatPill(
                symbol: "+",
                label: "\(snapshot.diskOnlyCount) Disk",
                tint: palette.statusSuccess,
                bg: palette.statusSuccess.opacity(0.14)
            )
        }

        let wordSummary: String = {
            let localW = "\(snapshot.localWordCount) \(snapshot.localWordCount == 1 ? "word" : "words")"
            let diskW = "\(snapshot.diskWordCount) \(snapshot.diskWordCount == 1 ? "word" : "words")"
            if let mod = snapshot.diskModifiedAt {
                return "Dante: \(localW) · Disk: \(diskW) (\(LinkedFileStatusVisual.relativeTime(mod)))"
            }
            return "Dante: \(localW) · Disk: \(diskW)"
        }()

        let changesToggle = Toggle("Changes Only", isOn: $showChangesOnly)
            .toggleStyle(.switch)
            .controlSize(compact ? .small : .mini)
            .font(.caption.weight(.medium))
            .fixedSize()

        if compact || dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                Text(wordSummary)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    statsPills
                    Spacer(minLength: 4)
                    changesToggle
                }
            }
        } else {
            HStack(spacing: 10) {
                statsPills
                Text(wordSummary)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                changesToggle
            }
        }
    }

    private func diffStatPill(symbol: String, label: String, tint: Color, bg: Color) -> some View {
        Text("\(symbol) \(label)")
            .font(.caption2.monospacedDigit().weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(bg, in: Capsule())
            .fixedSize()
    }

    @ViewBuilder
    private var diffBodySection: some View {
        if isLoading {
            VStack(spacing: 12) {
                ProgressView()
                Text("Comparing Dante and \(displayFileName)…")
                    .font(.footnote)
                    .foregroundStyle(palette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(32)
        } else if loadFailed || snapshot == nil {
            VStack(spacing: 12) {
                Image(systemName: "doc.questionmark")
                    .font(.largeTitle)
                    .foregroundStyle(palette.statusWarningText)
                    .accessibilityHidden(true)
                Text("Could not read \(displayFileName) from disk")
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                Text("The file may be moved, offline, or temporarily locked. Retry reading or keep your Dante version.")
                    .font(.footnote)
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Button("Retry Reading File") {
                    reloadToken += 1
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(32)
        } else if visibleRows.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "checkmark.circle")
                    .font(.title)
                    .foregroundStyle(palette.statusSuccess)
                    .accessibilityHidden(true)
                Text(showChangesOnly ? "No line differences detected." : "Both versions are empty.")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.textPrimary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(32)
        } else {
            VStack(spacing: 0) {
                if !compact || compactMode == .sideBySide {
                    sideBySideColumnHeaders
                    Divider()
                }
                ScrollView {
                    LinkedFileConflictDiffRowsView(
                        rows: visibleRows,
                        compact: compact,
                        compactMode: compactMode
                    )
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private var sideBySideColumnHeaders: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "laptopcomputer")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.accentText)
                    .accessibilityHidden(true)
                Text("Dante (Local)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(width: 1)

            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.statusSuccess)
                    .accessibilityHidden(true)
                Text("Disk (\(displayFileName))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(palette.sectionHeaderBackground)
    }

    private var footerSection: some View {
        Group {
            if compact || dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 8) {
                    Button {
                        onKeepLocal()
                    } label: {
                        Text("Keep Dante & Overwrite Disk")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Keep Dante version and overwrite \(displayFileName)")

                    Button {
                        onUseDisk()
                    } label: {
                        Text("Use Disk Version")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .disabled(loadFailed)
                    .accessibilityLabel("Use disk version from \(displayFileName)")

                    Button("Cancel", role: .cancel) {
                        onDismiss()
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
            } else {
                HStack(spacing: 10) {
                    Button("Cancel", role: .cancel) {
                        onDismiss()
                    }
                    .keyboardShortcut(.cancelAction)

                    Spacer(minLength: 8)

                    Button {
                        onUseDisk()
                    } label: {
                        Text("Use Disk Version")
                    }
                    .buttonStyle(.bordered)
                    .disabled(loadFailed)
                    .accessibilityLabel("Use disk version from \(displayFileName)")

                    Button {
                        onKeepLocal()
                    } label: {
                        Text("Keep Dante & Overwrite Disk")
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Keep Dante version and overwrite \(displayFileName)")
                }
            }
        }
        .padding(.horizontal, compact ? 16 : 20)
        .padding(.vertical, compact ? 12 : 12)
        .background(palette.surface)
    }
}

/// Pure non-scrolling diff row renderer shared by `LinkedFileConflictDiffSheet`
/// inside `ScrollView { ... }` and direct preview/snapshot rendering.
struct LinkedFileConflictDiffRowsView: View {
    let rows: [LinkedFileDiffRow]
    let compact: Bool
    let compactMode: LinkedFileDiffCompactMode

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                if !compact || compactMode == .sideBySide {
                    sideBySideRow(row)
                } else {
                    switch compactMode {
                    case .unified:
                        unifiedRow(row)
                    case .localOnly:
                        if row.localLineNumber != nil {
                            singleSideRow(
                                lineNumber: row.localLineNumber,
                                symbol: row.kind == .unchanged ? " " : (row.kind == .modified ? "~" : "−"),
                                text: row.localText,
                                tint: row.kind == .unchanged ? palette.textTertiary : (row.kind == .modified ? palette.statusWarningText : palette.accentText),
                                background: rowBackground(for: row.kind, isLocalSide: true),
                                accessibilityPrefix: row.kind == .unchanged ? "Unchanged" : "Dante"
                            )
                        }
                    case .diskOnly:
                        if row.diskLineNumber != nil {
                            singleSideRow(
                                lineNumber: row.diskLineNumber,
                                symbol: row.kind == .unchanged ? " " : (row.kind == .modified ? "~" : "+"),
                                text: row.diskText,
                                tint: row.kind == .unchanged ? palette.textTertiary : (row.kind == .modified ? palette.statusWarningText : palette.statusSuccess),
                                background: rowBackground(for: row.kind, isLocalSide: false),
                                accessibilityPrefix: row.kind == .unchanged ? "Unchanged" : "Disk"
                            )
                        }
                    case .sideBySide:
                        sideBySideRow(row)
                    }
                }
            }
        }
    }

    private func sideBySideRow(_ row: LinkedFileDiffRow) -> some View {
        let dividerColor = colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle
        return HStack(alignment: .top, spacing: 0) {
            diffCell(
                lineNumber: row.localLineNumber,
                marker: localMarker(for: row.kind),
                markerTint: localTint(for: row.kind),
                text: row.localLineNumber != nil ? row.localText : nil,
                background: rowBackground(for: row.kind, isLocalSide: true),
                sideLabel: "Dante"
            )

            Rectangle()
                .fill(dividerColor)
                .frame(width: 1)

            diffCell(
                lineNumber: row.diskLineNumber,
                marker: diskMarker(for: row.kind),
                markerTint: diskTint(for: row.kind),
                text: row.diskLineNumber != nil ? row.diskText : nil,
                background: rowBackground(for: row.kind, isLocalSide: false),
                sideLabel: "Disk"
            )
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(palette.borderSubtle.opacity(0.6))
                .frame(height: 0.5)
        }
    }

    private func diffCell(
        lineNumber: Int?,
        marker: String,
        markerTint: Color,
        text: String?,
        background: Color,
        sideLabel: String
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(lineNumber.map { "\($0)" } ?? "")
                .font(.system(size: compact ? 10 : 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(palette.textTertiary)
                .frame(width: compact ? 26 : 34, alignment: .trailing)
                .accessibilityHidden(true)

            Text(marker)
                .font(.system(size: compact ? 10.5 : 11.5, weight: .bold, design: .monospaced))
                .foregroundStyle(markerTint)
                .frame(width: 12, alignment: .center)
                .accessibilityHidden(true)

            Text(text ?? "")
                .font(.system(size: compact ? 11.5 : 12, design: .monospaced))
                .foregroundStyle(text == nil ? palette.textTertiary : palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, compact ? 6 : 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(background)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            text.map { "\(sideLabel) line \(lineNumber ?? 0): \($0)" }
                ?? "\(sideLabel): no matching line"
        )
    }

    @ViewBuilder
    private func unifiedRow(_ row: LinkedFileDiffRow) -> some View {
        switch row.kind {
        case .unchanged:
            singleSideRow(
                lineNumber: row.localLineNumber ?? row.diskLineNumber,
                symbol: " ",
                text: row.localText,
                tint: palette.textTertiary,
                background: Color.clear,
                accessibilityPrefix: "Unchanged"
            )
        case .localOnly:
            singleSideRow(
                lineNumber: row.localLineNumber,
                symbol: "−",
                text: row.localText,
                tint: palette.accentText,
                background: palette.accentSubtle,
                accessibilityPrefix: "Dante only"
            )
        case .diskOnly:
            singleSideRow(
                lineNumber: row.diskLineNumber,
                symbol: "+",
                text: row.diskText,
                tint: palette.statusSuccess,
                background: palette.statusSuccess.opacity(0.14),
                accessibilityPrefix: "Disk only"
            )
        case .modified:
            VStack(alignment: .leading, spacing: 0) {
                singleSideRow(
                    lineNumber: row.localLineNumber,
                    symbol: "−",
                    text: row.localText,
                    tint: palette.accentText,
                    background: palette.accentSubtle,
                    accessibilityPrefix: "Dante version"
                )
                singleSideRow(
                    lineNumber: row.diskLineNumber,
                    symbol: "+",
                    text: row.diskText,
                    tint: palette.statusSuccess,
                    background: palette.statusSuccess.opacity(0.14),
                    accessibilityPrefix: "Disk version"
                )
            }
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(palette.statusWarningText)
                    .frame(width: 3)
            }
        }
    }

    private func singleSideRow(
        lineNumber: Int?,
        symbol: String,
        text: String,
        tint: Color,
        background: Color,
        accessibilityPrefix: String
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(lineNumber.map { "\($0)" } ?? "")
                .font(.caption2.monospaced().monospacedDigit())
                .foregroundStyle(palette.textTertiary)
                .frame(width: 28, alignment: .trailing)
                .accessibilityHidden(true)

            Text(symbol)
                .font(.caption.monospaced().weight(.bold))
                .foregroundStyle(tint)
                .frame(width: 12, alignment: .center)
                .accessibilityHidden(true)

            Text(text)
                .font(.footnote.monospaced())
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(background)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(palette.borderSubtle.opacity(0.5))
                .frame(height: 0.5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(accessibilityPrefix), line \(lineNumber ?? 0): \(text)")
    }

    private func localMarker(for kind: LinkedFileDiffRowKind) -> String {
        switch kind {
        case .unchanged: return " "
        case .modified: return "~"
        case .localOnly: return "−"
        case .diskOnly: return " "
        }
    }

    private func diskMarker(for kind: LinkedFileDiffRowKind) -> String {
        switch kind {
        case .unchanged: return " "
        case .modified: return "~"
        case .localOnly: return " "
        case .diskOnly: return "+"
        }
    }

    private func localTint(for kind: LinkedFileDiffRowKind) -> Color {
        switch kind {
        case .unchanged, .diskOnly: return palette.textTertiary
        case .modified: return palette.statusWarningText
        case .localOnly: return palette.accentText
        }
    }

    private func diskTint(for kind: LinkedFileDiffRowKind) -> Color {
        switch kind {
        case .unchanged, .localOnly: return palette.textTertiary
        case .modified: return palette.statusWarningText
        case .diskOnly: return palette.statusSuccess
        }
    }

    private func rowBackground(for kind: LinkedFileDiffRowKind, isLocalSide: Bool) -> Color {
        let strength: Double = colorSchemeContrast == .increased ? 0.22 : 0.12
        switch kind {
        case .unchanged:
            return Color.clear
        case .modified:
            return palette.statusWarning.opacity(strength)
        case .localOnly:
            return isLocalSide ? palette.accent.opacity(strength) : palette.surface.opacity(0.55)
        case .diskOnly:
            return isLocalSide ? palette.surface.opacity(0.55) : palette.statusSuccess.opacity(strength)
        }
    }
}
