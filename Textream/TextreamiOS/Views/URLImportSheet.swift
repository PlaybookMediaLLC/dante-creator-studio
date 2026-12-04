//
//  URLImportSheet.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Modal sheet for importing a blog post, press release, newsletter, or article
//  from an HTTPS URL into Clean Full Text or Talking Points cue cards (Issue #40).
//

import Foundation
import SwiftUI
import UIKit

struct URLImportSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    @Bindable var model: AppModel
    @State private var viewModel: URLScriptImportViewModel
    let onPasteManually: () -> Void
    let onImported: () -> Void

    @FocusState private var isURLFieldFocused: Bool
    @AccessibilityFocusState private var isStatusBannerFocused: Bool

    init(
        model: AppModel,
        initialURLString: String = "",
        initialFolderID: UUID? = nil,
        fetcher: any WebArticleFetching = URLSessionWebArticleFetcher(),
        onPasteManually: @escaping () -> Void = {},
        onImported: @escaping () -> Void = {}
    ) {
        self.model = model
        let defaults = model.defaultImportOptions
        let resolvedFolderID: UUID? = {
            if let initialFolderID { return initialFolderID }
            if case .folder(let id) = model.selectedFolderFilter { return id }
            return nil
        }()
        _viewModel = State(
            initialValue: URLScriptImportViewModel(
                initialURLString: initialURLString,
                initialFolderID: resolvedFolderID,
                defaultSplitHeadings: defaults.splitMarkdownHeadings,
                defaultPreserveBold: defaults.preserveBoldEmphasis,
                targetWPM: model.activeTargetWPM,
                fetcher: fetcher
            )
        )
        self.onPasteManually = onPasteManually
        self.onImported = onImported
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var strokeColor: Color {
        colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle
    }

    private var borderWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1.0
    }

    private var selectedFolder: DanteFolder? {
        guard let id = viewModel.selectedFolderID else { return nil }
        return model.folders.first { $0.id == id }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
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
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(palette.elevatedSurface.ignoresSafeArea())
            .navigationTitle("Import from URL")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        viewModel.clearSensitiveStateOnDismiss()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") {
                        commitImport()
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!viewModel.canCommitImport)
                    .accessibilityIdentifier("iosURLImportCommitButton")
                }
            }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(viewModel.isFetching)
        .preferredColorScheme(model.appAppearance.colorScheme)
        .accessibilityIdentifier("iosURLImportSheet")
        .onAppear {
            viewModel.handleInitialURLOnAppear()
            if viewModel.phase == .idle {
                isURLFieldFocused = true
            }
        }
        .onDisappear {
            viewModel.clearSensitiveStateOnDismiss()
        }
        .onChange(of: viewModel.phase) { _, newPhase in
            switch newPhase {
            case .fetching(let host):
                announce("Fetching article from \(host)")
            case .preview:
                if let res = viewModel.previewResult {
                    let pageLabel = res.pages.count == 1 ? "1 page" : "\(res.pages.count) pages"
                    announce("Article ready: \(res.title), \(pageLabel), \(res.metrics.spokenWordCount) words")
                    isStatusBannerFocused = true
                }
            case .error(let err):
                announce("\(err.headline). \(err.localizedDescription)")
                isStatusBannerFocused = true
            case .idle:
                break
            }
        }
    }

    // MARK: - URL Input & Actions

    private var urlInputSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "link")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.textTertiary)
                    .accessibilityHidden(true)

                TextField("https://example.com/article", text: $viewModel.urlInput)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .textContentType(.URL)
                    .submitLabel(.go)
                    .environment(\.layoutDirection, .leftToRight)
                    .focused($isURLFieldFocused)
                    .onSubmit {
                        if viewModel.canFetch {
                            isURLFieldFocused = false
                            viewModel.fetch()
                        }
                    }
                    .accessibilityLabel("Article URL")
                    .accessibilityIdentifier("iosURLImportAddressField")

                if !viewModel.urlInput.isEmpty && !viewModel.isFetching {
                    Button {
                        viewModel.urlInput = ""
                        isURLFieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(palette.textTertiary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear URL")
                    .accessibilityIdentifier("iosURLImportClearButton")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, viewModel.urlInput.isEmpty || viewModel.isFetching ? 12 : 4)
            .frame(minHeight: 44)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(strokeColor, lineWidth: borderWidth)
            )

            let actionRow = Group {
                PasteButton(payloadType: String.self) { items in
                    guard let first = items.first else { return }
                    let capped = WebTextSanitizer.truncateToUTF8Bytes(
                        first.trimmingCharacters(in: .whitespacesAndNewlines),
                        maxBytes: 2_048
                    )
                    guard !capped.isEmpty else { return }
                    viewModel.urlInput = capped
                    if case .success = WebURLValidator.validate(capped) {
                        isURLFieldFocused = false
                        viewModel.fetch()
                    }
                }
                .labelStyle(.titleAndIcon)
                .buttonBorderShape(.roundedRectangle(radius: 10))
                .frame(minHeight: 44)
                .accessibilityIdentifier("iosURLImportPasteButton")

                if viewModel.isFetching {
                    Button(role: .destructive) {
                        viewModel.cancelFetch()
                        announce("Fetch cancelled")
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("iosURLImportStopButton")
                } else if viewModel.previewResult != nil {
                    Button {
                        isURLFieldFocused = false
                        viewModel.fetch()
                    } label: {
                        Label("Refetch", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!viewModel.canFetch)
                    .accessibilityIdentifier("iosURLImportFetchButton")
                } else {
                    Button {
                        isURLFieldFocused = false
                        viewModel.fetch()
                    } label: {
                        Label("Fetch Article", systemImage: "arrow.down.doc")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!viewModel.canFetch)
                    .accessibilityIdentifier("iosURLImportFetchButton")
                }
            }

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) { actionRow }
            } else {
                HStack(spacing: 10) { actionRow }
            }

            Text("Fetched directly on-device with no cookies or tracking. Works on public HTTPS blogs, newsletters, and press releases.")
                .font(.caption)
                .foregroundStyle(palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Idle / Fetching / Error Cards

    private var idleGuidanceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Turn any public article into a script", systemImage: "doc.text.magnifyingglass")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            VStack(alignment: .leading, spacing: 6) {
                guidanceRow(icon: "sparkles", text: "Strips navigation, ads, cookie banners, and sidebars automatically.")
                guidanceRow(icon: "doc.plaintext", text: "Clean Full Text preserves headings and splits sections into script pages.")
                guidanceRow(icon: "list.bullet.rectangle.portrait", text: "Talking Points extracts concise bullet cue cards ready for the prompter.")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: borderWidth)
        )
    }

    private func guidanceRow(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.accentText)
                .frame(width: 16, alignment: .center)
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
                .controlSize(.regular)
            VStack(alignment: .leading, spacing: 3) {
                Text("Fetching article…")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Text("Reading clean text from \(host)")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: borderWidth)
        )
        .accessibilityIdentifier("iosURLImportFetchingCard")
    }

    private func errorCard(_ error: URLImportError) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: error.suggestsManualPaste ? "lock.doc" : "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(palette.statusWarningText)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(error.headline)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text(error.localizedDescription)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                if error.suggestedHTTPSURL != nil {
                    Button("Try with https://") {
                        viewModel.applySuggestedHTTPSAndFetch()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("iosURLImportUpgradeHTTPSButton")
                }

                if error.canRetry {
                    Button("Retry") {
                        viewModel.fetch()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("iosURLImportRetryButton")
                }

                if error.suggestsManualPaste {
                    Button("Paste Text Manually") {
                        viewModel.clearSensitiveStateOnDismiss()
                        onPasteManually()
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("iosURLImportManualPasteButton")
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.statusWarningText.opacity(0.45), lineWidth: borderWidth)
        )
        .accessibilityFocused($isStatusBannerFocused)
        .accessibilityIdentifier("iosURLImportErrorCard")
    }

    // MARK: - Live Preview & Options

    private func previewBody(article: ExtractedArticle, result: URLImportedScriptResult) -> some View {
        let previewRTL = PromptTextDirection.inferred(from: viewModel.activePreviewPageText) == .rightToLeft
        let titleRTL = PromptTextDirection.inferred(from: viewModel.editableTitle) == .rightToLeft

        return VStack(alignment: .leading, spacing: 14) {
            // Script title + metrics
            VStack(alignment: .leading, spacing: 6) {
                Text("\(result.sourceHost) · \(summaryBadge(for: result))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.textSecondary)
                    .accessibilityFocused($isStatusBannerFocused)

                TextField("Script title", text: $viewModel.editableTitle)
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                    .environment(\.layoutDirection, titleRTL ? .rightToLeft : .leftToRight)
                    .multilineTextAlignment(titleRTL ? .trailing : .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(strokeColor, lineWidth: borderWidth)
                    )
                    .accessibilityLabel("Script title")
                    .accessibilityIdentifier("iosURLImportTitleField")
            }

            // Mode cards (adaptive stack at AX1-AX5, 44x44pt hit targets)
            modePickerSection

            // Split / Project / Talking Points options
            optionsCard(article: article)

            // Truncation / paywall preview warnings
            if result.isLikelyTruncatedByPaywall {
                noticeBanner(
                    icon: "lock.open",
                    text: "This site may have returned only a free preview. Review the text below or paste the full article manually."
                )
            }
            if result.wasTruncatedForSizeLimit {
                noticeBanner(
                    icon: "scissors",
                    text: "This very long article was trimmed at a clean boundary to stay within Dante's sync limit."
                )
            }

            // Bounded page preview with lightweight page switcher
            previewCard(result: result, isRTL: previewRTL)
        }
    }

    private var modePickerSection: some View {
        let buttons = ForEach(URLScriptImportMode.allCases) { mode in
            let selected = viewModel.mode == mode
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                    viewModel.mode = mode
                }
                announce("\(mode.displayName) selected")
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: mode.systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(selected ? palette.accentText : palette.textSecondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mode.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(mode.subtitle)
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(
                    selected ? palette.accentSubtle : palette.surface,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(selected ? palette.accentText : strokeColor, lineWidth: selected ? 1.5 : borderWidth)
                )
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("iosURLImportMode_\(mode.rawValue)")
        }

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 8) { buttons }
            } else {
                HStack(spacing: 8) { buttons }
            }
        }
    }

    private func optionsCard(article: ExtractedArticle) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if article.headingCounts.hasSplitCapableHeadings {
                Toggle("Split headings into pages", isOn: $viewModel.splitHeadings)
                    .font(.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .accessibilityIdentifier("iosURLImportSplitToggle")

                if viewModel.splitHeadings && article.headingCounts.hasBothH2AndH3 {
                    HStack(spacing: 8) {
                        Text("Split level")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        ForEach(WebHeadingSplitLevel.allCases) { level in
                            let selected = viewModel.headingSplitLevel == level
                            Button(level.label) {
                                viewModel.headingSplitLevel = level
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(minWidth: 44, minHeight: 44)
                            .foregroundStyle(selected ? palette.accentText : palette.textSecondary)
                            .background(
                                selected ? palette.accentSubtle : palette.elevatedSurface,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(selected ? palette.accentText : strokeColor, lineWidth: 1)
                            )
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
            }

            if !model.folders.isEmpty {
                HStack {
                    Text("Project")
                        .font(.subheadline)
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    Menu {
                        Button {
                            viewModel.selectedFolderID = nil
                        } label: {
                            Label("Unfiled", systemImage: viewModel.selectedFolderID == nil ? "checkmark" : "tray")
                        }
                        Divider()
                        ForEach(model.folders) { folder in
                            Button {
                                viewModel.selectedFolderID = folder.id
                            } label: {
                                Label(folder.name, systemImage: viewModel.selectedFolderID == folder.id ? "checkmark" : folder.iconName)
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: selectedFolder?.iconName ?? "folder")
                                .font(.caption)
                            Text(selectedFolder?.name ?? "Unfiled")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                        }
                        .foregroundStyle(palette.accentText)
                        .frame(minHeight: 44)
                    }
                    .accessibilityLabel("Project: \(selectedFolder?.name ?? "Unfiled")")
                    .accessibilityIdentifier("iosURLImportProjectPicker")
                }
            }

            if viewModel.mode == .talkingPoints && model.displayMode != .talkingPoints {
                Toggle("Switch prompter to Talking Points view", isOn: $viewModel.switchToTalkingPointsMode)
                    .font(.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .accessibilityIdentifier("iosURLImportSwitchDisplayModeToggle")
            }
        }
        .padding(12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: borderWidth)
        )
    }

    private func noticeBanner(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.statusWarningText)
                .padding(.top, 2)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.statusWarningText.opacity(0.45), lineWidth: borderWidth)
        )
    }

    private func previewCard(result: URLImportedScriptResult, isRTL: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("PREVIEW")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textTertiary)
                if result.pages.count > 1 {
                    let headingSuffix = viewModel.activePreviewPageTitle.isEmpty ? "" : " · \(viewModel.activePreviewPageTitle)"
                    Text("Page \(viewModel.selectedPreviewPageIndex + 1) of \(result.pages.count)\(headingSuffix)")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if result.pages.count > 1 {
                    HStack(spacing: 0) {
                        Button {
                            viewModel.selectedPreviewPageIndex = max(0, viewModel.selectedPreviewPageIndex - 1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.caption.weight(.semibold))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .disabled(viewModel.selectedPreviewPageIndex <= 0)
                        .accessibilityLabel("Previous preview page")

                        Button {
                            viewModel.selectedPreviewPageIndex = min(result.pages.count - 1, viewModel.selectedPreviewPageIndex + 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .disabled(viewModel.selectedPreviewPageIndex >= result.pages.count - 1)
                        .accessibilityLabel("Next preview page")
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.sectionHeaderBackground)

            Divider().overlay(strokeColor)

            Text(viewModel.activePreviewPageText)
                .font(.callout)
                .foregroundStyle(palette.textPrimary)
                .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                .multilineTextAlignment(isRTL ? .trailing : .leading)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: isRTL ? .trailing : .leading)
                .padding(12)
        }
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: borderWidth)
        )
        .accessibilityIdentifier("iosURLImportPreviewCard")
    }

    // MARK: - Helpers

    private func summaryBadge(for result: URLImportedScriptResult) -> String {
        if result.mode == .talkingPoints {
            let cards = result.talkingPointCardCount == 1 ? "1 card" : "\(result.talkingPointCardCount) cards"
            return "\(cards) · \(result.metrics.summaryLabel)"
        }
        let pages = result.pages.count == 1 ? "1 page" : "\(result.pages.count) pages"
        return "\(pages) · \(result.metrics.summaryLabel)"
    }

    private func commitImport() {
        guard let result = viewModel.beginCommit() else { return }
        _ = model.importArticle(
            from: result,
            folderID: viewModel.selectedFolderID,
            switchToTalkingPointsIfOptedIn: viewModel.switchToTalkingPointsMode
        )
        viewModel.clearSensitiveStateOnDismiss()
        onImported()
        dismiss()
    }

    private func announce(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}
