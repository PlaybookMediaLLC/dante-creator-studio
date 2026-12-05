//
//  URLImportSheetView.swift
//  Dante for Creators (macOS)
//
//  Modal sheet for importing a blog post, press release, newsletter, or article
//  from an HTTPS URL into Clean Full Text or Talking Points Cue Cards (Issue #40).
//

import AppKit
import Foundation
import SwiftUI

struct URLImportSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var viewModel: URLScriptImportViewModel
    let folders: [DanteFolder]
    let currentDisplayMode: PrompterDisplayMode
    let onCancel: () -> Void
    let onPasteManually: () -> Void
    /// Returns `true` if commit succeeded and the sheet should dismiss, or `false` if aborted (e.g. cancelled `.dante` discard).
    let onCommitImport: (_ result: URLImportedScriptResult, _ folderID: UUID?, _ switchToTalkingPoints: Bool) -> Bool

    @FocusState private var isURLFieldFocused: Bool
    @AccessibilityFocusState private var isStatusBannerFocused: Bool

    init(
        viewModel: URLScriptImportViewModel,
        folders: [DanteFolder],
        currentDisplayMode: PrompterDisplayMode,
        onCancel: @escaping () -> Void,
        onPasteManually: @escaping () -> Void,
        onCommitImport: @escaping (_ result: URLImportedScriptResult, _ folderID: UUID?, _ switchToTalkingPoints: Bool) -> Bool
    ) {
        _viewModel = State(initialValue: viewModel)
        self.folders = folders
        self.currentDisplayMode = currentDisplayMode
        self.onCancel = onCancel
        self.onPasteManually = onPasteManually
        self.onCommitImport = onCommitImport
    }

    init(
        initialURLString: String,
        initialFolderID: UUID?,
        defaultSplitHeadings: Bool,
        defaultPreserveBold: Bool,
        targetWPM: Int,
        folders: [DanteFolder],
        currentDisplayMode: PrompterDisplayMode,
        onCancel: @escaping () -> Void,
        onPasteManually: @escaping () -> Void,
        onCommitImport: @escaping (_ result: URLImportedScriptResult, _ folderID: UUID?, _ switchToTalkingPoints: Bool) -> Bool
    ) {
        _viewModel = State(
            initialValue: URLScriptImportViewModel(
                initialURLString: initialURLString,
                initialFolderID: initialFolderID,
                defaultSplitHeadings: defaultSplitHeadings,
                defaultPreserveBold: defaultPreserveBold,
                targetWPM: targetWPM
            )
        )
        self.folders = folders
        self.currentDisplayMode = currentDisplayMode
        self.onCancel = onCancel
        self.onPasteManually = onPasteManually
        self.onCommitImport = onCommitImport
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var isIncreasedContrast: Bool {
        colorSchemeContrast == .increased || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    private var strokeColor: Color {
        isIncreasedContrast ? palette.borderStrong : palette.borderSubtle
    }

    private var borderWidth: CGFloat {
        isIncreasedContrast ? 1.5 : 1.0
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(strokeColor)

            VStack(alignment: .leading, spacing: 14) {
                urlInputSection

                switch viewModel.phase {
                case .idle:
                    idleGuidanceCard
                case .fetching(let host):
                    fetchingCard(host: host)
                case .error(let error):
                    errorCard(error)
                case .preview(let article):
                    if let result = viewModel.previewResult {
                        previewBody(article: article, result: result)
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider().overlay(strokeColor)
            footerBar
        }
        .frame(minWidth: 560, idealWidth: 640, maxWidth: 760, minHeight: 480, idealHeight: 580, maxHeight: 720)
        .background(palette.elevatedSurface)
        .accessibilityIdentifier("macURLImportSheet")
        .onAppear {
            isURLFieldFocused = true
            viewModel.handleInitialURLOnAppear()
        }
        .onDisappear {
            viewModel.clearSensitiveStateOnDismiss()
        }
        .onChange(of: viewModel.phase) { _, newPhase in
            switch newPhase {
            case .fetching(let host):
                isStatusBannerFocused = false
                postVoiceOverAnnouncement("Fetching article from \(host)")
            case .preview:
                isStatusBannerFocused = false
                if let res = viewModel.previewResult {
                    let pageLabel = res.pages.count == 1 ? "1 page" : "\(res.pages.count) pages"
                    postVoiceOverAnnouncement("Article ready: \(res.title), \(pageLabel), \(res.metrics.spokenWordCount) words")
                    Task { @MainActor in
                        await Task.yield()
                        isStatusBannerFocused = true
                    }
                }
            case .error(let err):
                isStatusBannerFocused = false
                postVoiceOverAnnouncement("\(err.headline). \(err.localizedDescription)")
                Task { @MainActor in
                    await Task.yield()
                    isStatusBannerFocused = true
                }
            case .idle:
                isStatusBannerFocused = false
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "globe")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(palette.accentText)
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
                .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text("Import from URL")
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                Text("Extract a clean teleprompter script or Talking Points cue cards from any public HTTPS article.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            }

            Spacer()

            Button {
                handleEscapeOrClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close import from URL")
            .keyboardShortcut(.escape, modifiers: [])
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(palette.surface)
    }

    // MARK: - URL Bar

    private var urlInputSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Article URL (HTTPS)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "link")
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                        .accessibilityHidden(true)
                    TextField("https://example.com/article", text: $viewModel.urlInput)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .foregroundStyle(palette.textPrimary)
                        .focused($isURLFieldFocused)
                        .environment(\.layoutDirection, .leftToRight)
                        .onSubmit {
                            if viewModel.canFetch {
                                viewModel.fetch()
                            }
                        }
                        .accessibilityLabel("Article HTTPS URL")
                        .accessibilityIdentifier("macURLImportTextField")

                    if !viewModel.urlInput.isEmpty && !viewModel.isFetching {
                        Button {
                            viewModel.urlInput = ""
                            isURLFieldFocused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear URL")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(strokeColor, lineWidth: borderWidth)
                )

                Button {
                    pasteURLFromClipboard()
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.isFetching)
                .accessibilityLabel("Paste URL from clipboard")
                .accessibilityIdentifier("macURLImportPasteButton")

                if viewModel.isFetching {
                    Button("Stop") {
                        viewModel.cancelFetch()
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("macURLImportStopButton")
                } else if case .idle = viewModel.phase {
                    Button("Fetch") {
                        viewModel.fetch()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!viewModel.canFetch)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("macURLImportFetchButton")
                } else if case .error = viewModel.phase {
                    Button("Fetch") {
                        viewModel.fetch()
                    }
                    .buttonStyle(.bordered)
                    .disabled(!viewModel.canFetch)
                    .accessibilityIdentifier("macURLImportFetchButton")
                } else {
                    Button("Refetch") {
                        viewModel.fetch()
                    }
                    .buttonStyle(.bordered)
                    .disabled(!viewModel.canFetch)
                    .accessibilityIdentifier("macURLImportFetchButton")
                }
            }
        }
    }

    // MARK: - Idle, Fetching & Error States

    private var idleGuidanceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Works with blogs, press releases, release notes, and web newsletters", systemImage: "text.page")
                .font(.callout.weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            VStack(alignment: .leading, spacing: 6) {
                bulletRow("Strips navigation menus, sidebars, cookie banners, and footers automatically.")
                bulletRow("Splits article headings into Dante pages, or builds concise Talking Points cue cards.")
                bulletRow("Fetches directly from your Mac with no cookies, no tracking, and no third-party proxy.")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: borderWidth)
        )
    }

    private func bulletRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(palette.accentText)
                .padding(.top, 2)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func fetchingCard(host: String) -> some View {
        HStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("Fetching \(host)…")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Text("Extracting clean headings and readable copy without ads or navigation.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            }
            Spacer()
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: borderWidth)
        )
        .accessibilityIdentifier("macURLImportFetchingCard")
    }

    private func errorCard(_ error: URLImportError) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: error.suggestsManualPaste ? "lock.doc" : "exclamationmark.triangle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.statusWarningText)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(error.headline)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text(error.localizedDescription)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityFocused($isStatusBannerFocused)

            HStack(spacing: 8) {
                if error.suggestedHTTPSURL != nil {
                    Button("Try with https://") {
                        viewModel.applySuggestedHTTPSAndFetch()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("macURLImportUpgradeHTTPSButton")
                }

                if error.canRetry {
                    Button("Retry") {
                        viewModel.fetch()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("macURLImportRetryButton")
                }

                if error.suggestsManualPaste {
                    Button("Paste Text Manually") {
                        viewModel.clearSensitiveStateOnDismiss()
                        onPasteManually()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("macURLImportManualPasteButton")
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.statusWarningText.opacity(isIncreasedContrast ? 0.85 : 0.45), lineWidth: borderWidth)
        )
        .accessibilityIdentifier("macURLImportErrorCard")
    }

    // MARK: - Live Preview & Options

    private func previewBody(article: ExtractedArticle, result: URLImportedScriptResult) -> some View {
        let previewRTL = PromptTextDirection.inferred(from: viewModel.activePreviewPageText) == .rightToLeft
        let titleRTL = PromptTextDirection.inferred(from: viewModel.editableTitle) == .rightToLeft

        return VStack(alignment: .leading, spacing: 12) {
            // Editable Title + Source Metadata
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Script Title")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                    Spacer()
                    Text("\(result.sourceHost) · \(summaryBadge(for: result))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.textSecondary)
                        .accessibilityFocused($isStatusBannerFocused)
                }
                TextField("Script title", text: $viewModel.editableTitle)
                    .textFieldStyle(.plain)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .multilineTextAlignment(.leading)
                    .environment(\.layoutDirection, titleRTL ? .rightToLeft : .leftToRight)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(strokeColor, lineWidth: borderWidth)
                    )
                    .accessibilityLabel("Script title")
                    .accessibilityIdentifier("macURLImportTitleField")
            }

            // Mode Picker (`Clean Full Text` | `Talking Points`)
            HStack(spacing: 8) {
                ForEach(URLScriptImportMode.allCases) { mode in
                    let selected = viewModel.mode == mode
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                            viewModel.mode = mode
                        }
                        postVoiceOverAnnouncement("\(mode.displayName) selected")
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: mode.systemImage)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(selected ? palette.accentText : palette.textSecondary)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mode.displayName)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                Text(mode.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            selected ? palette.accentSubtle : palette.surface,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(
                                    selected ? palette.accentText.opacity(isIncreasedContrast ? 1.0 : 0.65) : strokeColor,
                                    lineWidth: borderWidth
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("macURLImportMode_\(mode.rawValue)")
                }
            }

            // Options Strip (Split Headings, Level if H2 & H3 both exist, Project, Optional Cue Cards switch)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    if article.headingCounts.hasSplitCapableHeadings {
                        Toggle(isOn: $viewModel.splitHeadings) {
                            Text("Split headings into pages")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.textPrimary)
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("macURLImportSplitToggle")

                        if viewModel.splitHeadings && article.headingCounts.hasBothH2AndH3 {
                            Picker("Heading depth", selection: $viewModel.headingSplitLevel) {
                                ForEach(WebHeadingSplitLevel.allCases) { level in
                                    Text(level.displayName).tag(level)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(maxWidth: 250)
                        }
                    }

                    Spacer(minLength: 4)

                    if !folders.isEmpty {
                        HStack(spacing: 6) {
                            Text("Project")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.textSecondary)
                            Picker("Save to Project", selection: $viewModel.selectedFolderID) {
                                Text("Unfiled").tag(UUID?.none)
                                ForEach(folders) { folder in
                                    Text(folder.displayName).tag(UUID?.some(folder.id))
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 160)
                        }
                    }
                }

                if viewModel.mode == .talkingPoints && currentDisplayMode != .talkingPoints {
                    Toggle(isOn: $viewModel.switchToTalkingPointsMode) {
                        Text("Switch prompter to Talking Points (Cue Cards) mode")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("macURLImportSwitchCueCardsToggle")
                }
            }

            // Non-blocking paywall or sync-size truncation notices
            if result.isLikelyTruncatedByPaywall {
                warningStrip(
                    icon: "lock.open.trianglebadge.exclamationmark",
                    text: "This page contains a paywall notice. Only the publicly visible preview could be extracted."
                )
            }
            if result.wasTruncatedForSizeLimit {
                warningStrip(
                    icon: "scissors",
                    text: "Long article was trimmed to stay within Dante's 200-page / 400 KB sync limit."
                )
            }

            // Bounded Preview Pane with Page Switcher (`UX-10`, `PERF-1`)
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(result.pages.count > 1
                         ? "Page \(viewModel.selectedPreviewPageIndex + 1) of \(result.pages.count) · \(viewModel.activePreviewPageTitle)"
                         : "Preview")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                    Spacer()
                    if result.pages.count > 1 {
                        HStack(spacing: 4) {
                            Button {
                                viewModel.selectedPreviewPageIndex = max(0, viewModel.selectedPreviewPageIndex - 1)
                                postVoiceOverAnnouncement("Page \(viewModel.selectedPreviewPageIndex + 1) of \(result.pages.count)")
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.caption.weight(.semibold))
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.bordered)
                            .disabled(viewModel.selectedPreviewPageIndex <= 0)
                            .accessibilityLabel("Previous preview page")

                            Button {
                                viewModel.selectedPreviewPageIndex = min(result.pages.count - 1, viewModel.selectedPreviewPageIndex + 1)
                                postVoiceOverAnnouncement("Page \(viewModel.selectedPreviewPageIndex + 1) of \(result.pages.count)")
                            } label: {
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.bordered)
                            .disabled(viewModel.selectedPreviewPageIndex >= result.pages.count - 1)
                            .accessibilityLabel("Next preview page")
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(palette.sectionHeaderBackground)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(strokeColor).frame(height: 1)
                }

                ScrollView {
                    Text(viewModel.activePreviewPageText)
                        .font(.callout)
                        .foregroundStyle(palette.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .multilineTextAlignment(.leading)
                        .environment(\.layoutDirection, previewRTL ? .rightToLeft : .leftToRight)
                        .textSelection(.enabled)
                        .padding(12)
                }
            }
            .frame(minHeight: 140, maxHeight: .infinity)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(strokeColor, lineWidth: borderWidth)
            )
            .accessibilityIdentifier("macURLImportPreviewPane")
        }
    }

    private func warningStrip(icon: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.statusWarningText)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(palette.statusWarningText.opacity(isIncreasedContrast ? 0.85 : 0.45), lineWidth: borderWidth)
        )
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack {
            Text("Direct cookieless fetch · No third-party servers")
                .font(.caption)
                .foregroundStyle(palette.textTertiary)
            Spacer()
            Button("Cancel") {
                handleEscapeOrClose()
            }
            .buttonStyle(.bordered)

            Button("Import Script") {
                commitImport()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!viewModel.canCommitImport)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityIdentifier("macURLImportCommitButton")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(palette.surface)
    }

    // MARK: - Actions

    private func handleEscapeOrClose() {
        if viewModel.isFetching {
            viewModel.cancelFetch()
        } else {
            viewModel.clearSensitiveStateOnDismiss()
            onCancel()
        }
    }

    private func commitImport() {
        guard let result = viewModel.beginCommit() else { return }
        let shouldSwitch = viewModel.mode == .talkingPoints && viewModel.switchToTalkingPointsMode
        let didCommit = onCommitImport(result, viewModel.selectedFolderID, shouldSwitch)
        if !didCommit {
            viewModel.rollbackCommitGuard()
        } else {
            viewModel.clearSensitiveStateOnDismiss()
        }
    }

    private func pasteURLFromClipboard() {
        let pasteboard = NSPasteboard.general
        // Respect concealed/transient clipboard markers used by password managers (`SEC-6`).
        let concealedTypes: Set<NSPasteboard.PasteboardType> = [
            NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
            NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
            NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
        ]
        if let types = pasteboard.types, !concealedTypes.isDisjoint(with: Set(types)) {
            return
        }
        guard let raw = pasteboard.string(forType: .string) else {
            return
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= WebURLValidator.maxURLBytes else {
            return
        }
        // Populate URL input without auto-fetching so the creator can inspect before making a network request (`SEC-M4`).
        viewModel.urlInput = trimmed
        isURLFieldFocused = true
        postVoiceOverAnnouncement("URL pasted. Press Return or click Fetch to import.")
    }

    private func summaryBadge(for result: URLImportedScriptResult) -> String {
        if let cards = result.talkingPointCardCount, result.mode == .talkingPoints {
            let cardUnit = cards == 1 ? "card" : "cards"
            let pagePart = result.pages.count > 1 ? "\(result.pages.count) pages · " : ""
            return "\(pagePart)\(cards) \(cardUnit) · ~\(result.metrics.formattedDuration)"
        }
        let pageUnit = result.pages.count == 1 ? "page" : "pages"
        return "\(result.pages.count) \(pageUnit) · \(result.metrics.summaryLabel)"
    }

    private func postVoiceOverAnnouncement(_ message: String) {
        AccessibilityNotification.Announcement(message).post()
    }
}
