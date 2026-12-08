//
//  ThumbnailStudioSheet.swift
//  Dante for Creators (macOS)
//
//  Phase 3 Pro Customizable Thumbnail Studio:
//  - Personal Reference Assets & Personas (upload up to 14 refs, 1-click Apple Vision cutout)
//  - 5 Creation Workflows (From Script 3-Pack, Spatial Blocking, Recreate Layout, FaceSwap, Outpaint)
//  - Real-time CoreGraphics/CoreImage composite preview + 7 Preview Surfaces + Diagnostic Modes
//  - Conversational Remix bar, 3-Candidate Filmstrip, 5-Pillar Evaluator + One-Click Fix
//  - Saves final < 2 MB sRGB JPEG via `ScriptThumbnailStore` & attaches to `DanteScript.packaging`
//

import AppKit
import SwiftUI

struct ThumbnailStudioSheet: View {
    @Environment(\.dismiss) private var dismiss

    let scriptID: UUID
    let scriptText: String
    let workingTitle: String
    let viewerPromise: String
    let existingThumbnailAssetID: String?
    let thumbnailStore: ScriptThumbnailStore
    let snapshot: GeminiSettingsSnapshot
    let palette: DantePalette
    let onAttachWinningThumbnailData: (Data) async throws -> Void

    @State private var workflow: ThumbnailCreationWorkflow = .fromScriptThreePack
    @State private var previewSurface: ThumbnailPreviewSurface = .studioCanvas
    @State private var inspectorTab: ThumbnailInspectorTab = .layers
    @State private var document = ThumbnailCanvasDocument(
        aspectPreset: .youtube16x9,
        layers: [.defaultHeadlineLayer(text: "")]
    )

    @State private var referenceAssets: [CreatorReferenceAsset] = []
    @State private var selectedReferenceAssetIDs: Set<String> = []
    @State private var candidates: [ThumbnailCandidate] = []
    @State private var activeCandidateID: UUID?
    @State private var standaloneEvaluation: ThumbnailEvaluationReport?
    @State private var baseImageData: Data?
    @State private var subjectCutoutPNGData: Data?
    @State private var renderedPreviewImage: NSImage?
    @State private var editPromptText = ""

    @State private var isBusy = false
    @State private var isEvaluating = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var evalTask: Task<Void, Never>?
    @State private var previewTask: Task<Void, Never>?
    @State private var cutoutTask: Task<Void, Never>?
    @State private var selectTask: Task<Void, Never>?
    @State private var commitTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0
    @State private var evalGeneration: UInt64 = 0
    @State private var previewGeneration: UInt64 = 0
    @State private var cutoutGeneration: UInt64 = 0

    private let packagingService = PackagingAIService()
    private let studioAssetStore: ScriptThumbnailStore
    private let refStore: CreatorReferenceAssetStore
    private let bundleStore: PublishingBundleStore

    private let hasPreviewSeed: Bool

    init(
        scriptID: UUID,
        scriptText: String,
        workingTitle: String,
        viewerPromise: String,
        existingThumbnailAssetID: String?,
        thumbnailStore: ScriptThumbnailStore,
        snapshot: GeminiSettingsSnapshot,
        palette: DantePalette,
        initialPreviewImage: NSImage? = nil,
        initialPreviewCandidates: [ThumbnailCandidate] = [],
        initialPreviewReferences: [CreatorReferenceAsset] = [],
        initialInspectorTab: ThumbnailInspectorTab = .layers,
        initialDocument: ThumbnailCanvasDocument? = nil,
        onAttachWinningThumbnailData: @escaping (Data) async throws -> Void
    ) {
        self.scriptID = scriptID
        self.scriptText = scriptText
        self.workingTitle = workingTitle
        self.viewerPromise = viewerPromise
        self.existingThumbnailAssetID = existingThumbnailAssetID
        self.thumbnailStore = thumbnailStore
        self.snapshot = snapshot
        self.palette = palette
        self.onAttachWinningThumbnailData = onAttachWinningThumbnailData
        self.hasPreviewSeed = initialPreviewImage != nil || !initialPreviewCandidates.isEmpty

        let isolatedStore = CreatorReferenceAssetStore.makeIsolatedStudioAssetStore(alongsideThumbnailStore: thumbnailStore)
        self.studioAssetStore = isolatedStore
        self.refStore = CreatorReferenceAssetStore(
            catalogFileURL: CreatorReferenceAssetStore.catalogURL(alongsideThumbnailStore: thumbnailStore),
            thumbnailStore: isolatedStore
        )
        self.bundleStore = PublishingBundleStore(
            directoryURL: PublishingBundleStore.directoryURL(alongsideThumbnailStore: thumbnailStore)
        )
        _inspectorTab = State(initialValue: initialInspectorTab)
        if let initialDocument { _document = State(initialValue: initialDocument) }
        _renderedPreviewImage = State(initialValue: initialPreviewImage)
        _candidates = State(initialValue: initialPreviewCandidates)
        _activeCandidateID = State(initialValue: initialPreviewCandidates.first?.id)
        _referenceAssets = State(initialValue: initialPreviewReferences)
        _selectedReferenceAssetIDs = State(initialValue: Set(initialPreviewReferences.prefix(2).map(\.thumbnailAssetID)))
    }

    private var activeCandidate: ThumbnailCandidate? {
        if let id = activeCandidateID, let match = candidates.first(where: { $0.id == id }) {
            return match
        }
        return candidates.first
    }

    private var displayedEvaluation: ThumbnailEvaluationReport? {
        activeCandidate?.evaluation ?? standaloneEvaluation
    }

    var body: some View {
        VStack(spacing: 0) {
            topToolbar
            Divider().overlay(palette.borderSubtle)
            HStack(spacing: 0) {
                referenceAssetsRail
                Divider().overlay(palette.borderSubtle)
                centerCanvasStage
                Divider().overlay(palette.borderSubtle)
                ThumbnailStudioInspectorPanel(
                    document: $document,
                    selectedTab: $inspectorTab,
                    evaluation: displayedEvaluation,
                    isEvaluating: isEvaluating,
                    hasSubjectCutout: subjectCutoutPNGData != nil,
                    palette: palette,
                    onRunEvaluate: { runFivePillarEvaluation() },
                    onApplyFix: { fix in applyEvaluationFix(fix) }
                )
            }
            Divider().overlay(palette.borderSubtle)
            footerBar
        }
        .frame(width: 1080, height: 690)
        .background(palette.canvasBackground)
        .task {
            if !hasPreviewSeed { await loadInitialState() }
        }
        .onChange(of: document) { _, _ in
            if !hasPreviewSeed || baseImageData != nil { refreshCompositePreview(debounced: true) }
        }
        .onChange(of: baseImageData) { _, _ in
            refreshCompositePreview(debounced: false)
        }
        .onChange(of: subjectCutoutPNGData) { _, _ in
            refreshCompositePreview(debounced: false)
        }
        .onDisappear {
            cancelAllTasks()
        }
    }

    private func cancelAllTasks() {
        requestGeneration &+= 1
        evalGeneration &+= 1
        previewGeneration &+= 1
        cutoutGeneration &+= 1
        activeTask?.cancel()
        evalTask?.cancel()
        previewTask?.cancel()
        cutoutTask?.cancel()
        selectTask?.cancel()
        commitTask?.cancel()
        activeTask = nil
        evalTask = nil
        previewTask = nil
        cutoutTask = nil
        selectTask = nil
        commitTask = nil
    }

    // MARK: - Top Bar

    private var topToolbar: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.stack.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.accentText)
                .frame(width: 28, height: 28)
                .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            Text("Thumbnail Studio Pro")
                .font(.headline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            Picker("Workflow", selection: $workflow) {
                ForEach(ThumbnailCreationWorkflow.allCases) { wf in
                    Text(wf.displayName).tag(wf)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 155)

            Picker("Aspect", selection: $document.aspectPreset) {
                ForEach(ThumbnailAspectPreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 130)

            Picker("Preview", selection: $previewSurface) {
                ForEach(ThumbnailPreviewSurface.allCases) { surface in
                    Text(surface.displayName).tag(surface)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 145)

            Picker("Diagnostics", selection: $document.diagnosticMode) {
                ForEach(ThumbnailDiagnosticMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 140)

            Spacer()

            Text(snapshot.resolvedModelID(for: .thumbnailGeneration))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(palette.canvasBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.borderSubtle, lineWidth: 1))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(palette.surface)
    }

    // MARK: - Left Rail: Personal Reference Assets & Vision Cutout (Up to 14 Refs)

    private var referenceAssetsRail: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Personal Refs (\(selectedReferenceAssetIDs.count)/\(GeminiModelCatalog.maxReferenceImages))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                Button {
                    uploadReferenceImage()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Upload personal headshot, prop, or brand logo reference")
            }

            Text("Select selfies, props, or style refs to fuse directly into Gemini thumbnails.")
                .font(.caption2)
                .foregroundStyle(palette.textSecondary)

            Button {
                runVisionSubjectCutout()
            } label: {
                Label(
                    subjectCutoutPNGData == nil ? "1-Click Vision Cutout" : "Cutout Active ✓",
                    systemImage: "person.and.background.dotted"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(baseImageData == nil || isBusy)
            .help("Run on-device Apple Vision subject cutout for Text-Behind-Subject depth masking")

            ScrollView {
                LazyVStack(spacing: 6) {
                    if referenceAssets.isEmpty {
                        Text("No personal refs yet. Click + to upload your face, product, or channel style.")
                            .font(.caption2)
                            .foregroundStyle(palette.textTertiary)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(referenceAssets) { asset in
                            let isSelected = selectedReferenceAssetIDs.contains(asset.thumbnailAssetID)
                            Button {
                                toggleReferenceSelection(asset.thumbnailAssetID)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : asset.role.systemImage)
                                        .font(.caption)
                                        .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(asset.label)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(palette.textPrimary)
                                            .lineLimit(1)
                                        Text(asset.role.displayName)
                                            .font(.caption2)
                                            .foregroundStyle(palette.textTertiary)
                                    }
                                    Spacer()
                                }
                                .padding(7)
                                .background(
                                    isSelected ? palette.accentSubtle : palette.canvasBackground,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 210)
        .background(palette.surface.opacity(0.45))
    }

    // MARK: - Center Stage: Live Canvas, Simulator, Remix Prompt & 3-Pack Filmstrip

    private var centerCanvasStage: some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black.opacity(0.88))

                if let renderedPreviewImage {
                    previewStageBody(image: renderedPreviewImage)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.largeTitle)
                            .foregroundStyle(palette.textTertiary)
                        Text("Generate 3 candidates from your script or upload a base photo to start.")
                            .font(.callout)
                            .foregroundStyle(palette.textSecondary)
                    }
                }

                if isBusy {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text(statusMessage ?? "Working with Gemini…")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(14)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 14)
            .padding(.top, 12)

            if let errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(palette.statusDanger)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(palette.statusDanger)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 14)
            }

            // Conversational Edit / Remix / Inpaint Bar
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "wand.and.stars")
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                    TextField(
                        "Conversational edit, FaceSwap expression, or layout remix prompt…",
                        text: $editPromptText
                    )
                    .textFieldStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(palette.textPrimary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

                Button {
                    runConversationalRemix()
                } label: {
                    Label("Remix", systemImage: "wand.and.stars")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy || editPromptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 14)

            // 3-Candidate Filmstrip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(candidates) { candidate in
                        let isCurrent = candidate.id == activeCandidate?.id
                        Button {
                            selectCandidate(candidate)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(candidate.label)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    if let eval = candidate.evaluation {
                                        Text("\(eval.compositeScore)")
                                            .font(.caption2.monospacedDigit().weight(.bold))
                                            .foregroundStyle(palette.accentText)
                                    }
                                }
                                Text(candidate.conceptAngle)
                                    .font(.caption2)
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(isCurrent ? palette.accentSubtle : palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(isCurrent ? palette.accentText : palette.borderSubtle, lineWidth: isCurrent ? 1.5 : 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
            .frame(height: 52)
        }
    }

    @ViewBuilder
    private func previewStageBody(image: NSImage) -> some View {
        ThumbnailStudioPreviewStage(
            image: image,
            previewSurface: previewSurface,
            diagnosticMode: document.diagnosticMode,
            workingTitle: workingTitle,
            gazeHotspots: displayedEvaluation?.gazeHotspots ?? []
        )
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button {
                runGenerateThreeCandidates()
            } label: {
                Label("Generate 3 Candidates", systemImage: "sparkles")
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
            .disabled(isBusy)
            .accessibilityIdentifier("macThumbnailStudioGenerateButton")

            Button {
                inspectorTab = .evaluate
                runFivePillarEvaluation()
            } label: {
                Label("5-Pillar Evaluate", systemImage: "checkmark.shield")
            }
            .buttonStyle(.bordered)
            .disabled(isBusy || isEvaluating || baseImageData == nil)

            Spacer()

            Button("Cancel") {
                cancelAllTasks()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            Button("Use as Winning Thumbnail") {
                commitWinningThumbnail()
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
            .disabled(isBusy || baseImageData == nil)
            .accessibilityIdentifier("macThumbnailStudioApplyButton")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(palette.surface)
    }

    // MARK: - Actions & Off-Actor Rendering

    private func loadInitialState() async {
        let refSnap = await refStore.loadSnapshot()
        let bundle = await bundleStore.load(scriptID: scriptID)
        var initialData: Data?
        if let candidateAssetID = bundle.selectedCandidate?.assetID {
            initialData = await studioAssetStore.storedData(forAssetID: candidateAssetID)
            if initialData == nil {
                initialData = await thumbnailStore.storedData(forAssetID: candidateAssetID)
            }
        }
        if initialData == nil, let existingThumbnailAssetID {
            initialData = await thumbnailStore.storedData(forAssetID: existingThumbnailAssetID)
        }
        await MainActor.run {
            referenceAssets = refSnap.assets
            selectedReferenceAssetIDs = Set(bundle.referenceAssetIDs)
            candidates = bundle.thumbnailCandidates
            activeCandidateID = bundle.selectedCandidate?.id
            baseImageData = initialData
            refreshCompositePreview(debounced: false)
        }
    }

    private func refreshCompositePreview(debounced: Bool) {
        previewGeneration &+= 1
        let expectedGen = previewGeneration
        previewTask?.cancel()

        let doc = document
        let base = baseImageData
        let cutout = subjectCutoutPNGData

        previewTask = Task {
            if debounced {
                try? await Task.sleep(for: .milliseconds(45))
                guard !Task.isCancelled else { return }
            }
            let jpeg = await Task.detached(priority: .userInitiated) {
                try? ThumbnailCanvasRenderer.renderCompositeJPEG(
                    document: doc,
                    baseImageData: base,
                    subjectCutoutPNGData: cutout,
                    maxDimension: 960
                )
            }.value
            guard !Task.isCancelled, let jpeg else { return }
            await MainActor.run {
                guard previewGeneration == expectedGen else { return }
                renderedPreviewImage = NSImage(data: jpeg)
            }
        }
    }

    private func toggleReferenceSelection(_ assetID: String) {
        if selectedReferenceAssetIDs.contains(assetID) {
            selectedReferenceAssetIDs.remove(assetID)
        } else if selectedReferenceAssetIDs.count < GeminiModelCatalog.maxReferenceImages {
            selectedReferenceAssetIDs.insert(assetID)
        }
    }

    private func uploadReferenceImage() {
        guard let url = PackagingDropHelperMac.chooseImageURLFromPanel() else { return }
        let label = url.deletingPathExtension().lastPathComponent
        let storeRef = refStore
        let assetStore = studioAssetStore
        Task {
            do {
                let asset = try await storeRef.ingestReferenceImage(fromFileURL: url, label: label, role: .faceHeadshot)
                let sanitizedData = await assetStore.storedData(forAssetID: asset.thumbnailAssetID)
                await MainActor.run {
                    referenceAssets.insert(asset, at: 0)
                    if selectedReferenceAssetIDs.count < GeminiModelCatalog.maxReferenceImages {
                        selectedReferenceAssetIDs.insert(asset.thumbnailAssetID)
                    }
                    if baseImageData == nil, let sanitizedData {
                        baseImageData = sanitizedData
                    }
                    errorMessage = nil
                }
            } catch {
                await MainActor.run { errorMessage = error.localizedDescription }
            }
        }
    }

    private func runVisionSubjectCutout() {
        guard let base = baseImageData, !isBusy else { return }
        cutoutGeneration &+= 1
        let expectedGen = cutoutGeneration
        let expectedCandidateID = activeCandidateID
        cutoutTask?.cancel()
        isBusy = true
        statusMessage = "Running on-device Apple Vision subject cutout…"
        errorMessage = nil

        cutoutTask = Task {
            do {
                let png = try await Task.detached(priority: .userInitiated) {
                    try ThumbnailCanvasRenderer.extractForegroundCutoutPNG(from: base)
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard cutoutGeneration == expectedGen, activeCandidateID == expectedCandidateID else {
                        isBusy = false
                        statusMessage = nil
                        return
                    }
                    subjectCutoutPNGData = png
                    isBusy = false
                    statusMessage = nil
                    cutoutTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard cutoutGeneration == expectedGen else { return }
                    isBusy = false
                    statusMessage = nil
                    cutoutTask = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard cutoutGeneration == expectedGen else { return }
                    errorMessage = error.localizedDescription
                    isBusy = false
                    statusMessage = nil
                    cutoutTask = nil
                }
            }
        }
    }

    private func selectCandidate(_ candidate: ThumbnailCandidate) {
        activeCandidateID = candidate.id
        subjectCutoutPNGData = nil
        standaloneEvaluation = nil
        cutoutGeneration &+= 1
        if cutoutTask != nil {
            cutoutTask?.cancel()
            cutoutTask = nil
            if activeTask == nil && commitTask == nil {
                isBusy = false
                statusMessage = nil
            }
        }
        selectTask?.cancel()

        let expectedID = candidate.id
        let assetStore = studioAssetStore
        let fallbackStore = thumbnailStore
        selectTask = Task {
            var data = await assetStore.storedData(forAssetID: candidate.assetID)
            if data == nil {
                data = await fallbackStore.storedData(forAssetID: candidate.assetID)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard activeCandidateID == expectedID else { return }
                baseImageData = data
                selectTask = nil
            }
        }
    }

    private func runGenerateThreeCandidates() {
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Planning 3 orthogonal thumbnail concepts…"
        errorMessage = nil

        let text = scriptText
        let title = workingTitle
        let promise = viewerPromise
        let recipe = document.promptRecipe
        let aspect = document.aspectPreset
        let blocking = workflow == .spatialBlocking ? document.spatialBlockingPromptSummary() : nil
        let refIDs = Array(selectedReferenceAssetIDs)
        let assetStore = studioAssetStore
        let storeRef = refStore
        let snap = snapshot
        let sID = scriptID

        activeTask = Task {
            do {
                let concepts = try await packagingService.generateThumbnailConcepts(
                    scriptText: text,
                    workingTitle: title,
                    viewerPromise: promise,
                    recipe: recipe,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    statusMessage = "Generating \(concepts.count) thumbnail candidates via \(snap.resolvedModelID(for: .thumbnailGeneration))…"
                }
                let refs = await storeRef.loadReferenceImages(forAssetIDs: refIDs)
                let generated = try await packagingService.generateThumbnailCandidates(
                    concepts: concepts,
                    referenceImages: refs,
                    aspectPreset: aspect,
                    recipe: recipe,
                    spatialBlockingGuide: blocking,
                    thumbnailStore: assetStore,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                let firstData: Data? = if let first = generated.first {
                    await assetStore.storedData(forAssetID: first.assetID)
                } else { nil }

                var bundle = await bundleStore.load(scriptID: sID)
                bundle.referenceAssetIDs = refIDs
                bundle.thumbnailCandidates = Array((generated + bundle.thumbnailCandidates).prefix(ScriptPublishingBundle.maxThumbnailCandidates))
                bundle.selectedThumbnailCandidateID = generated.first?.id
                try? await bundleStore.save(bundle)

                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    candidates = bundle.thumbnailCandidates
                    activeCandidateID = generated.first?.id
                    standaloneEvaluation = nil
                    subjectCutoutPNGData = nil
                    baseImageData = firstData
                    if let firstOverlay = concepts.first?.suggestedOverlayText,
                       !firstOverlay.isEmpty,
                       let firstTextIdx = document.layers.firstIndex(where: { $0.kind == .text }),
                       document.layers[firstTextIdx].text.isEmpty {
                        document.layers[firstTextIdx].text = firstOverlay
                    }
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

    private func runConversationalRemix() {
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Running \(workflow.displayName)…"
        errorMessage = nil

        let instruction = editPromptText
        let currentWorkflow = workflow
        let base = baseImageData.map { GeminiReferenceImage(mimeType: "image/jpeg", data: $0) }
        let refIDs = Array(selectedReferenceAssetIDs)
        let aspect = document.aspectPreset
        let recipe = document.promptRecipe
        let parentID = activeCandidate?.id
        let assetStore = studioAssetStore
        let storeRef = refStore
        let snap = snapshot
        let sID = scriptID

        activeTask = Task {
            do {
                let refs = await storeRef.loadReferenceImages(forAssetIDs: refIDs)
                let remixed = try await packagingService.editOrRemixThumbnail(
                    workflow: currentWorkflow,
                    instruction: instruction,
                    baseImage: base,
                    referenceImages: refs,
                    targetAspect: aspect,
                    recipe: recipe,
                    thumbnailStore: assetStore,
                    parentCandidateID: parentID,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                let remixedData = await assetStore.storedData(forAssetID: remixed.assetID)
                var bundle = await bundleStore.load(scriptID: sID)
                bundle.thumbnailCandidates.insert(remixed, at: 0)
                bundle.selectedThumbnailCandidateID = remixed.id
                try? await bundleStore.save(bundle)

                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    candidates = bundle.thumbnailCandidates
                    activeCandidateID = remixed.id
                    standaloneEvaluation = nil
                    subjectCutoutPNGData = nil
                    baseImageData = remixedData
                    editPromptText = ""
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

    private func runFivePillarEvaluation() {
        evalGeneration &+= 1
        let expectedGen = evalGeneration
        evalTask?.cancel()
        isEvaluating = true
        errorMessage = nil

        let doc = document
        let base = baseImageData
        let cutout = subjectCutoutPNGData
        let title = workingTitle
        let promise = viewerPromise
        let script = scriptText
        let snap = snapshot
        let targetCandidateID = activeCandidate?.id
        let sID = scriptID

        evalTask = Task {
            do {
                let rendered = try await Task.detached(priority: .userInitiated) {
                    let fullJPEG = try ThumbnailCanvasRenderer.renderCompositeJPEG(
                        document: doc,
                        baseImageData: base,
                        subjectCutoutPNGData: cutout
                    )
                    let mobile168 = try? ThumbnailCanvasRenderer.renderMobile168pxJPEG(
                        document: doc,
                        baseImageData: base,
                        subjectCutoutPNGData: cutout
                    )
                    let localSpots = ThumbnailCanvasRenderer.computeLocalAttentionHotspots(from: fullJPEG)
                    return (fullJPEG, mobile168, localSpots)
                }.value
                guard !Task.isCancelled else { return }
                let report = try await packagingService.evaluateThumbnail(
                    fullImageJPEG: rendered.0,
                    mobile168pxJPEG: rendered.1,
                    workingTitle: title,
                    viewerPromise: promise,
                    scriptExcerpt: script,
                    localAttentionHotspots: rendered.2,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                if let targetCandidateID {
                    var bundle = await bundleStore.load(scriptID: sID)
                    if let idx = bundle.thumbnailCandidates.firstIndex(where: { $0.id == targetCandidateID }) {
                        bundle.thumbnailCandidates[idx].evaluation = report
                        try? await bundleStore.save(bundle)
                    }
                }
                await MainActor.run {
                    guard evalGeneration == expectedGen else { return }
                    if let targetCandidateID, let idx = candidates.firstIndex(where: { $0.id == targetCandidateID }) {
                        candidates[idx].evaluation = report
                        standaloneEvaluation = nil
                    } else {
                        standaloneEvaluation = report
                    }
                    isEvaluating = false
                    evalTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard evalGeneration == expectedGen else { return }
                    isEvaluating = false
                    evalTask = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard evalGeneration == expectedGen else { return }
                    errorMessage = error.localizedDescription
                    isEvaluating = false
                    evalTask = nil
                }
            }
        }
    }

    private func applyEvaluationFix(_ fix: ThumbnailFixSuggestion) {
        if fix.actionType == .refineWithGeminiPrompt, let prompt = fix.suggestedEditPrompt, !prompt.isEmpty {
            editPromptText = prompt
            runConversationalRemix()
        } else {
            document.applyOneClickFix(fix)
        }
    }

    private func commitWinningThumbnail() {
        guard !isBusy else { return }
        commitTask?.cancel()
        let doc = document
        let base = baseImageData
        let cutout = subjectCutoutPNGData
        let selectedID = activeCandidate?.id
        let sID = scriptID
        isBusy = true
        statusMessage = "Exporting final < 2 MB sRGB thumbnail…"

        commitTask = Task {
            do {
                let finalJPEG = try await Task.detached(priority: .userInitiated) {
                    try ThumbnailCanvasRenderer.renderCompositeJPEG(
                        document: doc,
                        baseImageData: base,
                        subjectCutoutPNGData: cutout
                    )
                }.value
                guard !Task.isCancelled else { return }
                if let selectedID {
                    var bundle = await bundleStore.load(scriptID: sID)
                    bundle.selectedThumbnailCandidateID = selectedID
                    try? await bundleStore.save(bundle)
                }
                try await onAttachWinningThumbnailData(finalJPEG)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isBusy = false
                    statusMessage = nil
                    commitTask = nil
                    dismiss()
                }
            } catch is CancellationError {
                await MainActor.run {
                    isBusy = false
                    statusMessage = nil
                    commitTask = nil
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    isBusy = false
                    statusMessage = nil
                    commitTask = nil
                }
            }
        }
    }
}
