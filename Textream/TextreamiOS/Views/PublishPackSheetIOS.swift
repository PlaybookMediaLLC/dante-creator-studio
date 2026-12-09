//
//  PublishPackSheetIOS.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Native SwiftUI Phase 4 Post-Shoot Publish Pack parity on iOS & iPadOS:
//  - Word-timing grounded YouTube Chapters + YouTube rules validation
//  - Description, Summary, Hashtags, Pinned Comment & Verified vs Unverified Source URL badges
//  - Deterministic Timecode-Locked .srt / .vtt Captions & Multi-Platform Social Captions
//

import SwiftUI
import UIKit

enum PublishPackTabIOS: String, CaseIterable, Identifiable {
    case chapters = "Chapters"
    case description = "Description"
    case captions = "Captions"

    var id: String { rawValue }
}

struct PublishPackSheetIOS: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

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

    @State private var selectedTab: PublishPackTabIOS = .chapters
    @State private var resolvedTakeRecord: TakeTranscriptRecord?
    @State private var chapterPack: YouTubeChapterPack?
    @State private var descriptionPack: ScriptDescriptionPack?
    @State private var captionPacks: [LocalizedCaptionPack] = []
    @State private var socialCaptions: [SocialPostCaption] = []
    @State private var creatorLinksInput = ""
    @State private var selectedTargetLocale = ""
    @State private var copiedNotice: String?

    @State private var isBusy = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let service = PublishPackAIService()
    private let bundleStore: PublishingBundleStore

    private static let localeChoices: [(code: String, label: String)] = [
        ("", "Polish Current Language"),
        ("es-ES", "Spanish (es-ES)"),
        ("fr-FR", "French (fr-FR)"),
        ("de-DE", "German (de-DE)"),
        ("pt-BR", "Portuguese (pt-BR)"),
        ("ja-JP", "Japanese (ja-JP)"),
        ("ar-SA", "Arabic (ar-SA)")
    ]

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
        snapshot: GeminiSettingsSnapshot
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
        self.bundleStore = PublishingBundleStore(
            directoryURL: PublishingBundleStore.directoryURL(alongsideThumbnailStore: thumbnailStore)
        )
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Section", selection: $selectedTab) {
                    ForEach(PublishPackTabIOS.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(palette.statusDanger)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let copiedNotice {
                    Text("Copied \(copiedNotice)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.statusSuccess)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if isBusy {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text(statusMessage ?? "Working…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
                        }

                        switch selectedTab {
                        case .chapters:
                            chaptersSection
                        case .description:
                            descriptionSection
                        case .captions:
                            captionsSection
                        }
                    }
                    .padding(16)
                }
            }
            .background(palette.canvasBackground.ignoresSafeArea())
            .navigationTitle("AI Publish Pack")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        requestGeneration &+= 1
                        activeTask?.cancel()
                        activeTask = nil
                        dismiss()
                    }
                }
            }
        }
        .task { await loadBundle() }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
    }

    private var chaptersSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            DanteIOSButton(
                "Generate YouTube Chapters",
                icon: "list.number",
                style: .primary,
                fullWidth: true,
                isDisabled: isBusy,
                palette: palette
            ) {
                runGenerateChapters()
            }
            .accessibilityIdentifier("iosPublishPackGenerateChaptersButton")

            if let pack = chapterPack {
                HStack(spacing: 8) {
                    badge(pack.groundedInWordTimings ? "Word-Timed" : "Estimated WPM", ok: pack.groundedInWordTimings)
                    badge(pack.meetsYouTubeRules ? "YouTube Valid" : "< 3 Chapters", ok: pack.meetsYouTubeRules)
                    Spacer()
                    DanteIOSButton("Copy", icon: "doc.on.doc", style: .secondary, compact: true, palette: palette) {
                        copyText(pack.formattedCopyBlock, label: "Chapters")
                    }
                    ShareLink(item: pack.formattedCopyBlock) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }

                let forceHours = (pack.chapters.last?.startSeconds ?? 0) >= 3600
                ForEach(pack.chapters) { chapter in
                    HStack(alignment: .top, spacing: 10) {
                        Text(chapter.formattedTimestamp(forceHours: forceHours))
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(chapter.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                            if !chapter.summary.isEmpty {
                                Text(chapter.summary)
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                }
            }
        }
    }

    private var descriptionSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Creator reference URLs (comma or newline separated)", text: $creatorLinksInput, axis: .vertical)
                .lineLimit(2...4)
                .textFieldStyle(.plain)
                .font(.caption)
                .foregroundStyle(palette.textPrimary)
                .padding(10)
                .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

            DanteIOSButton(
                "Generate Description & Sources",
                icon: "doc.richtext",
                style: .primary,
                fullWidth: true,
                isDisabled: isBusy,
                palette: palette
            ) {
                runGenerateDescription()
            }
            .accessibilityIdentifier("iosPublishPackGenerateDescriptionButton")

            if let pack = descriptionPack {
                HStack {
                    Text("Description")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    DanteIOSButton("Copy", icon: "doc.on.doc", style: .secondary, compact: true, palette: palette) {
                        copyText(pack.fullDescription, label: "Description")
                    }
                    ShareLink(item: pack.fullDescription) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                Text(pack.fullDescription)
                    .font(.caption)
                    .foregroundStyle(palette.textPrimary)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

                if !pack.sourceReferences.isEmpty {
                    Text("Source References")
                        .font(.subheadline.weight(.semibold))
                    ForEach(pack.sourceReferences) { ref in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(ref.label).font(.caption.weight(.semibold))
                                Spacer()
                                badge(ref.verifiedLocal ? "Verified Local" : "Unverified AI", ok: ref.verifiedLocal)
                            }
                            Text(ref.urlString)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(palette.accentText)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
        }
    }

    private var captionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Language", selection: $selectedTargetLocale) {
                ForEach(Self.localeChoices, id: \.code) { choice in
                    Text(choice.label).tag(choice.code)
                }
            }
            .pickerStyle(.menu)

            Button {
                runGenerateCaptionPack()
            } label: {
                Label("Generate Timecode-Locked SRT / VTT", systemImage: "captions.bubble")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isBusy || resolvedTakeRecord == nil || (resolvedTakeRecord?.wordTimings.isEmpty ?? true))

            ForEach(captionPacks) { pack in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("\(pack.displayLanguage) (\(pack.localeIdentifier))")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        badge("Timecode Locked", ok: pack.timecodeLocked)
                    }
                    HStack {
                        Button("Copy SRT") { copyText(pack.srtContent, label: "\(pack.localeIdentifier) SRT") }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("Copy VTT") { copyText(pack.vttContent, label: "\(pack.localeIdentifier) VTT") }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        ShareLink(item: pack.srtContent) {
                            Label("Share", systemImage: "square.and.arrow.up")
                                .font(.caption)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
            }

            Divider()

            Button {
                runGenerateSocialCaptions()
            } label: {
                Label("Generate Social Post Captions", systemImage: "text.bubble")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isBusy)

            ForEach(socialCaptions) { post in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(post.platform.displayName)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(palette.accentText)
                        Spacer()
                        Button("Copy") {
                            let combined = [post.caption, post.callToAction, post.hashtags.joined(separator: " ")]
                                .filter { !$0.isEmpty }
                                .joined(separator: "\n\n")
                            copyText(combined, label: post.platform.displayName)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Text(post.caption).font(.caption)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func badge(_ title: String, ok: Bool) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(ok ? palette.statusSuccess : palette.statusWarningText)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background((ok ? palette.statusSuccess : palette.statusWarningText).opacity(0.14), in: Capsule())
    }

    private func copyText(_ text: String, label: String) {
        UIPasteboard.general.string = text
        copiedNotice = label
    }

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
        statusMessage = "Generating chapters…"
        errorMessage = nil
        let text = scriptText
        let record = resolvedTakeRecord
        let wpm = targetWPM
        let snap = snapshot
        let sID = scriptID

        activeTask = Task {
            do {
                let pack = try await service.generateYouTubeChapters(scriptText: text, takeRecord: record, targetWPM: wpm, snapshot: snap)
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
        statusMessage = "Generating description & sources…"
        errorMessage = nil
        let text = scriptText
        let title = workingTitle
        let promise = viewerPromise
        let chapters = chapterPack
        let urls = creatorLinksInput
            .components(separatedBy: CharacterSet.newlines.union(CharacterSet(charactersIn: ",")))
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
        statusMessage = "Generating captions…"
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
        statusMessage = "Generating social captions…"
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
}
