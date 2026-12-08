//
//  PublishPackSheet.swift
//  Dante for Creators (macOS)
//
//  Phase 4 Post-Shoot Publish Pack sheet (Primary Home: Review stage, `AGENTS.md §6.1`):
//  - Chapters tab: Word-timing grounded YouTube chapters + deterministic 00:00 / >=10s / >=3 validator
//  - Description & Sources tab: Summary, full description, hashtags, pinned comment, verified local vs unverified AI URL badges
//  - Captions & Social tab: Deterministic timecode-locked .srt/.vtt polish & multi-language packs + social post captions
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum PublishPackTab: String, CaseIterable, Identifiable {
    case chapters = "Chapters"
    case description = "Description"
    case captions = "Captions & Social"

    var id: String { rawValue }
}

struct PublishPackSheet: View {
    @Environment(\.dismiss) private var dismiss

    let scriptID: UUID
    let scriptText: String
    let workingTitle: String
    let viewerPromise: String
    let resolveLatestTakeRecord: @Sendable () async -> TakeTranscriptRecord?
    let targetWPM: Int
    let sourceLocaleIdentifier: String
    let pronunciationTerms: [String]
    let thumbnailStore: ScriptThumbnailStore
    let snapshot: GeminiSettingsSnapshot
    let palette: DantePalette

    @State private var selectedTab: PublishPackTab = .chapters
    @State private var resolvedTakeRecord: TakeTranscriptRecord?
    @State private var chapterPack: YouTubeChapterPack?
    @State private var descriptionPack: ScriptDescriptionPack?
    @State private var captionPacks: [LocalizedCaptionPack] = []
    @State private var socialCaptions: [SocialPostCaption] = []
    @State private var creatorLinksInput = ""
    @State private var selectedTargetLocale = ""
    @State private var copiedLabel: String?

    @State private var isBusy = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let service = PublishPackAIService()
    private let bundleStore: PublishingBundleStore

    private static let captionLocaleChoices: [(code: String, label: String)] = [
        ("", "Polish Current Language"),
        ("es-ES", "Spanish (es-ES)"),
        ("fr-FR", "French (fr-FR)"),
        ("de-DE", "German (de-DE)"),
        ("pt-BR", "Portuguese (pt-BR)"),
        ("ja-JP", "Japanese (ja-JP)"),
        ("ar-SA", "Arabic (ar-SA)")
    ]

    private let hasPreviewBundle: Bool

    init(
        scriptID: UUID,
        scriptText: String,
        workingTitle: String,
        viewerPromise: String,
        resolveLatestTakeRecord: @escaping @Sendable () async -> TakeTranscriptRecord?,
        targetWPM: Int,
        sourceLocaleIdentifier: String,
        pronunciationTerms: [String],
        thumbnailStore: ScriptThumbnailStore,
        snapshot: GeminiSettingsSnapshot,
        palette: DantePalette,
        initialTab: PublishPackTab = .chapters,
        initialPreviewBundle: ScriptPublishingBundle? = nil,
        initialPreviewTakeRecord: TakeTranscriptRecord? = nil
    ) {
        self.scriptID = scriptID
        self.scriptText = scriptText
        self.workingTitle = workingTitle
        self.viewerPromise = viewerPromise
        self.resolveLatestTakeRecord = resolveLatestTakeRecord
        self.targetWPM = targetWPM
        self.sourceLocaleIdentifier = sourceLocaleIdentifier
        self.pronunciationTerms = pronunciationTerms
        self.thumbnailStore = thumbnailStore
        self.snapshot = snapshot
        self.palette = palette
        self.hasPreviewBundle = initialPreviewBundle != nil
        self.bundleStore = PublishingBundleStore(
            directoryURL: PublishingBundleStore.directoryURL(alongsideThumbnailStore: thumbnailStore)
        )
        _selectedTab = State(initialValue: initialTab)
        _resolvedTakeRecord = State(initialValue: initialPreviewTakeRecord)
        if let preview = initialPreviewBundle {
            _chapterPack = State(initialValue: preview.chapterPack)
            _descriptionPack = State(initialValue: preview.descriptionPack)
            _captionPacks = State(initialValue: preview.captionPacks)
            _socialCaptions = State(initialValue: preview.socialCaptions)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(palette.borderSubtle)

            HStack {
                SettingsSegmentedPill(
                    options: PublishPackTab.allCases,
                    selection: $selectedTab,
                    palette: palette,
                    labelForOption: \.rawValue
                )
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(palette.surface.opacity(0.45))

            Divider().overlay(palette.borderSubtle)

            if let errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(palette.statusDanger)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(palette.statusDanger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch selectedTab {
                    case .chapters:
                        chaptersTabView
                    case .description:
                        descriptionTabView
                    case .captions:
                        captionsAndSocialTabView
                    }
                }
                .padding(18)
            }

            Divider().overlay(palette.borderSubtle)
            footerBar
        }
        .frame(width: 780, height: 610)
        .background(palette.canvasBackground)
        .task {
            if !hasPreviewBundle { await loadBundle() }
        }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
    }

    // MARK: - Header & Footer

    private var headerBar: some View {
        DanteStudioSheetHeader(
            icon: "sparkles.rectangle.stack",
            title: "Post-Shoot Publish Pack",
            subtitle: resolvedTakeRecord != nil
                ? "Word-timed take attached — timestamps & caption timecodes stay locked."
                : "No recorded take for this script yet — chapters use estimated WPM.",
            palette: palette,
            onClose: {
                requestGeneration &+= 1
                activeTask?.cancel()
                activeTask = nil
                dismiss()
            }
        ) {
            if isBusy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(statusMessage ?? "Working…")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
            }
        }
    }

    private var footerBar: some View {
        HStack {
            if let copiedLabel {
                DanteStudioStatusPill(label: "Copied \(copiedLabel)", color: palette.statusSuccess)
            }
            Spacer()
            DanteStudioButton("Close", style: .secondary, palette: palette) {
                requestGeneration &+= 1
                activeTask?.cancel()
                activeTask = nil
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .background(palette.surface)
    }

    // MARK: - Chapters Tab

    private var chaptersTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                DanteStudioButton(
                    "Generate YouTube Chapters",
                    icon: "list.number",
                    style: .primary,
                    isDisabled: isBusy,
                    palette: palette
                ) {
                    runGenerateChapters()
                }
                .accessibilityIdentifier("macPublishPackGenerateChaptersButton")

                if let pack = chapterPack {
                    DanteStudioButton(
                        "Copy Chapters",
                        icon: "doc.on.doc",
                        style: .secondary,
                        palette: palette
                    ) {
                        copyToPasteboard(pack.formattedCopyBlock, label: "YouTube Chapters")
                    }
                }
                Spacer()
            }

            if let pack = chapterPack {
                HStack(spacing: 8) {
                    DanteStudioStatusPill(
                        label: pack.groundedInWordTimings ? "Word-Timed Take" : "Estimated WPM",
                        color: pack.groundedInWordTimings ? palette.statusSuccess : palette.statusWarningText
                    )
                    DanteStudioStatusPill(
                        label: pack.meetsYouTubeRules ? "YouTube Rules Valid" : "Needs >= 3 Chapters",
                        color: pack.meetsYouTubeRules ? palette.statusSuccess : palette.statusWarningText
                    )
                }

                ForEach(pack.validationNotes, id: \.self) { note in
                    Text("• \(note)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary)
                }

                VStack(alignment: .leading, spacing: 8) {
                    let forceHours = (pack.chapters.last?.startSeconds ?? 0) >= 3600
                    ForEach(pack.chapters) { chapter in
                        HStack(alignment: .top, spacing: 12) {
                            Text(chapter.formattedTimestamp(forceHours: forceHours))
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.accentText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(palette.accentText.opacity(0.24), lineWidth: 1))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(chapter.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.textPrimary)
                                if !chapter.summary.isEmpty {
                                    Text(chapter.summary)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(palette.textSecondary)
                                }
                            }
                            Spacer()
                        }
                        .padding(11)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                    }
                }
            } else {
                Text("Generate word-timed YouTube chapters anchored to 00:00 with deterministic >= 10s spacing and >= 3 chapter validation.")
                    .font(.callout)
                    .foregroundStyle(palette.textSecondary)
            }
        }
    }

    // MARK: - Description & Sources Tab

    private var descriptionTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Creator Reference Links (one https:// URL per line — verified automatically)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                TextEditor(text: $creatorLinksInput)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(palette.textPrimary)
                    .scrollContentBackground(.hidden)
                    .frame(height: 60)
                    .padding(7)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
            }

            HStack(spacing: 10) {
                DanteStudioButton(
                    "Generate Description & Sources",
                    icon: "doc.richtext",
                    style: .primary,
                    isDisabled: isBusy,
                    palette: palette
                ) {
                    runGenerateDescription()
                }
                .accessibilityIdentifier("macPublishPackGenerateDescriptionButton")

                if let pack = descriptionPack {
                    DanteStudioButton(
                        "Copy Description",
                        icon: "doc.on.doc",
                        style: .secondary,
                        palette: palette
                    ) {
                        copyToPasteboard(pack.fullDescription, label: "Description")
                    }
                }
                Spacer()
            }

            if let pack = descriptionPack {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Above-the-Fold Summary")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                    Text(pack.shortSummary)
                        .font(.callout)
                        .foregroundStyle(palette.textPrimary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    Text("Full Video Description")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                    Text(pack.fullDescription)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textPrimary)
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    if !pack.hashtags.isEmpty {
                        Text(pack.hashtags.joined(separator: " "))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                    }

                    if !pack.pinnedComment.isEmpty {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Pinned Comment")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textSecondary)
                                Text(pack.pinnedComment)
                                    .font(.caption)
                                    .foregroundStyle(palette.textPrimary)
                            }
                            Spacer()
                            DanteStudioButton(
                                "Copy",
                                icon: "doc.on.doc",
                                style: .secondary,
                                compact: true,
                                palette: palette
                            ) {
                                copyToPasteboard(pack.pinnedComment, label: "Pinned Comment")
                            }
                        }
                        .padding(10)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    if !pack.sourceReferences.isEmpty {
                        Text("Source References")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        ForEach(pack.sourceReferences) { ref in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(ref.label)
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    Spacer()
                                    statusPill(
                                        ref.verifiedLocal ? "Verified Local URL" : "Unverified AI Suggestion",
                                        isPositive: ref.verifiedLocal
                                    )
                                }
                                Text(ref.urlString)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.accentText)
                                    .textSelection(.enabled)
                                if !ref.rationale.isEmpty {
                                    Text(ref.rationale)
                                        .font(.caption)
                                        .foregroundStyle(palette.textSecondary)
                                }
                            }
                            .padding(10)
                            .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Captions & Social Tab

    private var captionsAndSocialTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Timecode-Locked Subtitle Polish & Multi-Language Pack")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)

                HStack(spacing: 10) {
                    DanteStudioMenuPill(
                        icon: "globe",
                        options: Self.captionLocaleChoices.map(\.code),
                        selection: $selectedTargetLocale,
                        palette: palette,
                        compact: false,
                        maxLabelWidth: 210
                    ) { code in
                        Self.captionLocaleChoices.first(where: { $0.code == code })?.label ?? code
                    }
                    .accessibilityLabel("Target caption language")

                    DanteStudioButton(
                        "Generate SRT / VTT Pack",
                        icon: "captions.bubble",
                        style: .primary,
                        isDisabled: isBusy || resolvedTakeRecord == nil || (resolvedTakeRecord?.wordTimings.isEmpty ?? true),
                        palette: palette
                    ) {
                        runGenerateCaptionPack()
                    }
                    .accessibilityIdentifier("macPublishPackGenerateCaptionsButton")
                }

                if resolvedTakeRecord == nil || (resolvedTakeRecord?.wordTimings.isEmpty ?? true) {
                    Text("Record a take with Smart Follow word timings to generate timecode-locked .srt and .vtt packs.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }

                ForEach(captionPacks) { pack in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("\(pack.displayLanguage) (\(pack.localeIdentifier))")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                statusPill(pack.timecodeLocked ? "Timecode Locked" : "Estimated", isPositive: pack.timecodeLocked)
                            }
                            Text("\(pack.cueCount) cues · Ready for YouTube / Premiere / Final Cut Pro")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        DanteStudioButton("Save .SRT", style: .secondary, compact: true, palette: palette) {
                            saveCaptionFile(content: pack.srtContent, ext: "srt", locale: pack.localeIdentifier)
                        }
                        DanteStudioButton("Save .VTT", style: .secondary, compact: true, palette: palette) {
                            saveCaptionFile(content: pack.vttContent, ext: "vtt", locale: pack.localeIdentifier)
                        }
                        DanteStudioButton("Copy SRT", style: .secondary, compact: true, palette: palette) {
                            copyToPasteboard(pack.srtContent, label: "\(pack.localeIdentifier) SRT")
                        }
                    }
                    .padding(10)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }

            Divider().overlay(palette.borderSubtle)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Platform-Specific Social Captions")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    DanteStudioButton(
                        "Generate Social Captions",
                        icon: "text.bubble",
                        style: .secondary,
                        compact: true,
                        isDisabled: isBusy,
                        palette: palette
                    ) {
                        runGenerateSocialCaptions()
                    }
                }

                ForEach(socialCaptions) { post in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(post.platform.displayName)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(palette.accentText)
                            Spacer()
                            DanteStudioButton("Copy", icon: "doc.on.doc", style: .secondary, compact: true, palette: palette) {
                                let full = [post.caption, post.callToAction, post.hashtags.joined(separator: " ")]
                                    .filter { !$0.isEmpty }
                                    .joined(separator: "\n\n")
                                copyToPasteboard(full, label: post.platform.displayName)
                            }
                        }
                        Text(post.caption)
                            .font(.callout)
                            .foregroundStyle(palette.textPrimary)
                        if !post.hashtags.isEmpty {
                            Text(post.hashtags.joined(separator: " "))
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                        }
                    }
                    .padding(10)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
    }

    private func statusPill(_ text: String, isPositive: Bool) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(isPositive ? palette.statusSuccess : palette.statusWarningText)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                (isPositive ? palette.statusSuccess : palette.statusWarningText).opacity(0.14),
                in: Capsule()
            )
    }

    // MARK: - Actions

    private func loadBundle() async {
        async let bundleLoad = bundleStore.load(scriptID: scriptID)
        async let takeLoad = resolveLatestTakeRecord()
        let (bundle, take) = await (bundleLoad, takeLoad)
        await MainActor.run {
            resolvedTakeRecord = take
            guard requestGeneration == 0 else { return }
            chapterPack = bundle.chapterPack
            descriptionPack = bundle.descriptionPack
            captionPacks = bundle.captionPacks
            socialCaptions = bundle.socialCaptions
        }
    }

    private func runGenerateChapters() {
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Generating YouTube chapters…"
        errorMessage = nil

        let text = scriptText
        let record = resolvedTakeRecord
        let wpm = targetWPM
        let snap = snapshot
        let sID = scriptID

        activeTask = Task {
            do {
                let pack = try await service.generateYouTubeChapters(
                    scriptText: text,
                    takeRecord: record,
                    targetWPM: wpm,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                var bundle = await bundleStore.load(scriptID: sID)
                bundle.sourceTakeID = record?.id ?? bundle.sourceTakeID
                bundle.chapterPack = pack
                try? await bundleStore.save(bundle)
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    chapterPack = pack
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    errorMessage = error.localizedDescription
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            }
        }
    }

    private func runGenerateDescription() {
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Generating description & source references…"
        errorMessage = nil

        let text = scriptText
        let title = workingTitle
        let promise = viewerPromise
        let chapters = chapterPack
        let urls = creatorLinksInput
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let snap = snapshot
        let sID = scriptID

        activeTask = Task {
            do {
                let pack = try await service.generateDescriptionPack(
                    scriptText: text,
                    workingTitle: title,
                    viewerPromise: promise,
                    chapters: chapters,
                    creatorProvidedURLs: urls,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                var bundle = await bundleStore.load(scriptID: sID)
                bundle.descriptionPack = pack
                try? await bundleStore.save(bundle)
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    descriptionPack = pack
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    errorMessage = error.localizedDescription
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            }
        }
    }

    private func runGenerateCaptionPack() {
        guard let record = resolvedTakeRecord else { return }
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Generating timecode-locked captions…"
        errorMessage = nil

        let target = selectedTargetLocale.isEmpty ? nil : selectedTargetLocale
        let srcLocale = sourceLocaleIdentifier
        let terms = pronunciationTerms
        let snap = snapshot
        let sID = scriptID

        activeTask = Task {
            do {
                let pack = try await service.generatePolishedOrLocalizedCaptions(
                    from: record,
                    targetLocale: target,
                    sourceLocale: srcLocale,
                    pronunciationTerms: terms,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                var bundle = await bundleStore.load(scriptID: sID)
                bundle.captionPacks.removeAll { $0.localeIdentifier.caseInsensitiveCompare(pack.localeIdentifier) == .orderedSame }
                bundle.captionPacks.insert(pack, at: 0)
                bundle.captionPacks = Array(bundle.captionPacks.prefix(ScriptPublishingBundle.maxCaptionPacks))
                try? await bundleStore.save(bundle)
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    captionPacks = bundle.captionPacks
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    errorMessage = error.localizedDescription
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            }
        }
    }

    private func runGenerateSocialCaptions() {
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Generating social post captions…"
        errorMessage = nil

        let text = scriptText
        let title = workingTitle
        let promise = viewerPromise
        let snap = snapshot
        let sID = scriptID

        activeTask = Task {
            do {
                let posts = try await service.generateSocialCaptions(
                    scriptText: text,
                    workingTitle: title,
                    viewerPromise: promise,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                var bundle = await bundleStore.load(scriptID: sID)
                bundle.socialCaptions = posts
                try? await bundleStore.save(bundle)
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    socialCaptions = posts
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    errorMessage = error.localizedDescription
                    isBusy = false
                    statusMessage = nil
                    activeTask = nil
                }
            }
        }
    }

    private func copyToPasteboard(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedLabel = label
    }

    private func saveCaptionFile(content: String, ext: String, locale: String) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let rawStem = workingTitle.isEmpty ? "DanteCaptions" : workingTitle
        let cleanedScalars = rawStem.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar) {
                return "-"
            }
            return Character(scalar)
        }
        let trimmedStem = String(cleanedScalars)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let safeTitle = trimmedStem.isEmpty ? "DanteCaptions" : String(trimmedStem.prefix(64))
        let safeLocale = PronunciationEntryLimits.sanitizeLocale(locale)
        panel.nameFieldStringValue = "\(safeTitle)-\(safeLocale).\(ext)"
        if let utType = UTType(filenameExtension: ext) {
            panel.allowedContentTypes = [utType]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            copiedLabel = "Saved \(url.lastPathComponent)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
