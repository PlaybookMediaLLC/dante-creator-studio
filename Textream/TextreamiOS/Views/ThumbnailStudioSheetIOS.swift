//
//  ThumbnailStudioSheetIOS.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Native SwiftUI Phase 3 Thumbnail Studio Pro parity on iOS & iPadOS:
//  - PhotosPicker personal reference uploads (up to 14 refs, zero Photo Library prompt)
//  - 1-click on-device Apple Vision subject cutout & Text-Behind-Subject depth mask
//  - 5 Creation Workflows, 3-Candidate generation, Conversational Remix
//  - Non-destructive Headline + LUT + Dual-Tone Rim Light + 168px Mobile Feed Simulator
//  - 5-Pillar Thumbnail Evaluator + One-Click Fix
//

import PhotosUI
import SwiftUI
import UIKit

struct ThumbnailStudioSheetIOS: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let scriptID: UUID
    let scriptText: String
    let workingTitle: String
    let viewerPromise: String
    let existingThumbnailAssetID: String?
    let thumbnailStore: ScriptThumbnailStore
    let snapshot: GeminiSettingsSnapshot
    let onAttachWinningThumbnailData: (Data) async throws -> Void

    @State private var workflow: ThumbnailCreationWorkflow = .fromScriptThreePack
    @State private var document = ThumbnailCanvasDocument(
        aspectPreset: .youtube16x9,
        layers: [.defaultHeadlineLayer(text: "")]
    )
    @State private var pickerItem: PhotosPickerItem?
    @State private var referenceAssets: [CreatorReferenceAsset] = []
    @State private var selectedReferenceAssetIDs: Set<String> = []
    @State private var candidates: [ThumbnailCandidate] = []
    @State private var activeCandidateID: UUID?
    @State private var standaloneEvaluation: ThumbnailEvaluationReport?
    @State private var baseImageData: Data?
    @State private var subjectCutoutPNGData: Data?
    @State private var renderedPreviewImage: UIImage?
    @State private var editPromptText = ""
    @State private var showMobile168Preview = false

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

    init(
        scriptID: UUID,
        scriptText: String,
        workingTitle: String,
        viewerPromise: String,
        existingThumbnailAssetID: String?,
        thumbnailStore: ScriptThumbnailStore,
        snapshot: GeminiSettingsSnapshot,
        onAttachWinningThumbnailData: @escaping (Data) async throws -> Void
    ) {
        self.scriptID = scriptID
        self.scriptText = scriptText
        self.workingTitle = workingTitle
        self.viewerPromise = viewerPromise
        self.existingThumbnailAssetID = existingThumbnailAssetID
        self.thumbnailStore = thumbnailStore
        self.snapshot = snapshot
        self.onAttachWinningThumbnailData = onAttachWinningThumbnailData

        let isolatedStore = CreatorReferenceAssetStore.makeIsolatedStudioAssetStore(alongsideThumbnailStore: thumbnailStore)
        self.studioAssetStore = isolatedStore
        self.refStore = CreatorReferenceAssetStore(
            catalogFileURL: CreatorReferenceAssetStore.catalogURL(alongsideThumbnailStore: thumbnailStore),
            thumbnailStore: isolatedStore
        )
        self.bundleStore = PublishingBundleStore(
            directoryURL: PublishingBundleStore.directoryURL(alongsideThumbnailStore: thumbnailStore)
        )
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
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
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    previewCard
                    workflowAndGenerateCard
                    personalRefsCard
                    layersAndColorCard
                    evaluationCard
                }
                .padding(16)
            }
            .background(palette.canvasBackground.ignoresSafeArea())
            .navigationTitle("Thumbnail Studio Pro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        cancelAllTasks()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use") {
                        commitWinningThumbnail()
                    }
                    .disabled(isBusy || baseImageData == nil)
                    .accessibilityIdentifier("iosThumbnailStudioApplyButton")
                }
            }
        }
        .task { await loadInitialState() }
        .onChange(of: pickerItem) { _, newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self) {
                    await ingestReferenceData(data)
                }
                await MainActor.run { pickerItem = nil }
            }
        }
        .onChange(of: document) { _, _ in refreshPreview(debounced: true) }
        .onChange(of: baseImageData) { _, _ in refreshPreview(debounced: false) }
        .onChange(of: subjectCutoutPNGData) { _, _ in refreshPreview(debounced: false) }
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

    private var previewCard: some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black)
                    .aspectRatio(document.aspectPreset.aspectRatio, contentMode: .fit)

                if let renderedPreviewImage {
                    if showMobile168Preview {
                        HStack(spacing: 10) {
                            Image(uiImage: renderedPreviewImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 168, height: 94)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            Text(workingTitle.isEmpty ? "Working Title" : workingTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }
                        .padding(10)
                    } else {
                        Image(uiImage: renderedPreviewImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .overlay {
                                if document.diagnosticMode == .safeZones {
                                    GeometryReader { geo in
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(Color.red.opacity(0.55))
                                            .frame(width: geo.size.width * 0.16, height: geo.size.height * 0.12)
                                            .overlay(Text("8:04").font(.caption2.bold()).foregroundStyle(.white))
                                            .position(x: geo.size.width * 0.89, y: geo.size.height * 0.90)
                                    }
                                } else if document.diagnosticMode == .gazeHeatmap,
                                          let spots = displayedEvaluation?.gazeHotspots {
                                    GeometryReader { geo in
                                        ForEach(spots) { spot in
                                            Circle()
                                                .fill(Color.orange.opacity(0.45))
                                                .frame(width: 36, height: 36)
                                                .overlay(Text("\(spot.order)").font(.caption2.bold()).foregroundStyle(.white))
                                                .position(x: geo.size.width * spot.normalizedX, y: geo.size.height * spot.normalizedY)
                                        }
                                    }
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text("Generate 3 candidates or upload a photo")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if isBusy {
                    ProgressView(statusMessage ?? "Working…")
                        .padding(12)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
            }

            HStack {
                Toggle("168px Mobile Feed", isOn: $showMobile168Preview)
                    .font(.caption)
                Spacer()
                Picker("Diagnostic", selection: $document.diagnosticMode) {
                    ForEach(ThumbnailDiagnosticMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
            }

            if !candidates.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(candidates) { c in
                            let selected = c.id == activeCandidate?.id
                            Button {
                                selectCandidate(c)
                            } label: {
                                Text(c.label)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(selected ? palette.accentSubtle : palette.surface, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(palette.statusDanger)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var workflowAndGenerateCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Workflow", selection: $workflow) {
                ForEach(ThumbnailCreationWorkflow.allCases) { wf in
                    Text(wf.displayName).tag(wf)
                }
            }
            Picker("Aspect", selection: $document.aspectPreset) {
                ForEach(ThumbnailAspectPreset.allCases) { p in
                    Text(p.displayName).tag(p)
                }
            }
            .pickerStyle(.segmented)

            Button {
                runGenerateThreeCandidates()
            } label: {
                Label("Generate 3 Candidates", systemImage: "sparkles")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isBusy)

            HStack {
                TextField("Remix / FaceSwap / Outpaint prompt…", text: $editPromptText)
                    .textFieldStyle(.roundedBorder)
                Button("Remix") { runRemix() }
                    .buttonStyle(.bordered)
                    .disabled(isBusy || editPromptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var personalRefsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Personal Refs (\(selectedReferenceAssetIDs.count)/\(GeminiModelCatalog.maxReferenceImages))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label("Add Photo", systemImage: "photo.badge.plus")
                        .font(.caption.weight(.semibold))
                }
            }
            if !referenceAssets.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(referenceAssets) { asset in
                            let isSelected = selectedReferenceAssetIDs.contains(asset.thumbnailAssetID)
                            Button {
                                toggleReferenceSelection(asset.thumbnailAssetID)
                            } label: {
                                Label(asset.label, systemImage: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(isSelected ? palette.accentSubtle : palette.canvasBackground, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            Button {
                runVisionCutout()
            } label: {
                Label(
                    subjectCutoutPNGData == nil ? "1-Click Apple Vision Subject Cutout" : "Vision Cutout Active ✓",
                    systemImage: "person.and.background.dotted"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(baseImageData == nil || isBusy)
        }
        .padding(12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var layersAndColorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Typography & Relight Lab")
                .font(.subheadline.weight(.semibold))
            if let firstIdx = document.layers.firstIndex(where: { $0.kind == .text }) {
                TextField("Overlay Headline (CoreText)", text: $document.layers[firstIdx].text)
                    .textFieldStyle(.roundedBorder)
                Toggle("Text Behind Subject Cutout", isOn: $document.layers[firstIdx].textStyle.behindSubjectDepthMask)
                    .font(.caption)
                    .disabled(subjectCutoutPNGData == nil)
            }
            Picker("Color LUT", selection: $document.colorGrade.lutPreset) {
                ForEach(ThumbnailColorLUTPreset.allCases) { lut in
                    Text(lut.displayName).tag(lut)
                }
            }
            HStack {
                Text("Left Rim").font(.caption)
                Slider(value: $document.colorGrade.leftRimIntensity, in: 0...1)
            }
            HStack {
                Text("Right Rim").font(.caption)
                Slider(value: $document.colorGrade.rightRimIntensity, in: 0...1)
            }
        }
        .padding(12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var evaluationCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("5-Pillar Thumbnail Evaluator")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button(isEvaluating ? "Evaluating…" : "Evaluate") {
                    runEvaluate()
                }
                .buttonStyle(.bordered)
                .disabled(isEvaluating || baseImageData == nil)
            }

            if let eval = displayedEvaluation {
                Text("Score: \(eval.compositeScore)/100 (\(eval.gradeLabel))")
                    .font(.headline)
                Text(eval.overallVerdict)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(eval.fixSuggestions) { fix in
                    Button("Fix: \(fix.title)") {
                        if fix.actionType == .refineWithGeminiPrompt, let p = fix.suggestedEditPrompt, !p.isEmpty {
                            editPromptText = p
                            runRemix()
                        } else {
                            document.applyOneClickFix(fix)
                        }
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
            }
        }
        .padding(12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Execution Helpers

    private func toggleReferenceSelection(_ assetID: String) {
        if selectedReferenceAssetIDs.contains(assetID) {
            selectedReferenceAssetIDs.remove(assetID)
        } else if selectedReferenceAssetIDs.count < GeminiModelCatalog.maxReferenceImages {
            selectedReferenceAssetIDs.insert(assetID)
        }
    }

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
            refreshPreview(debounced: false)
        }
    }

    private func ingestReferenceData(_ data: Data) async {
        do {
            let asset = try await refStore.ingestReferenceImage(data: data, label: "Reference Photo", role: .faceHeadshot)
            // Always use sanitized EXIF-stripped JPEG bytes from the hardened store rather than raw picker bytes.
            let sanitizedData = await studioAssetStore.storedData(forAssetID: asset.thumbnailAssetID)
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

    private func refreshPreview(debounced: Bool) {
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
                    maxDimension: 720
                )
            }.value
            guard !Task.isCancelled, let jpeg else { return }
            await MainActor.run {
                guard previewGeneration == expectedGen else { return }
                renderedPreviewImage = UIImage(data: jpeg)
            }
        }
    }

    private func selectCandidate(_ c: ThumbnailCandidate) {
        activeCandidateID = c.id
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

        let expectedID = c.id
        let assetStore = studioAssetStore
        let fallbackStore = thumbnailStore
        selectTask = Task {
            var data = await assetStore.storedData(forAssetID: c.assetID)
            if data == nil {
                data = await fallbackStore.storedData(forAssetID: c.assetID)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard activeCandidateID == expectedID else { return }
                baseImageData = data
                selectTask = nil
            }
        }
    }

    private func runVisionCutout() {
        guard let base = baseImageData, !isBusy else { return }
        cutoutGeneration &+= 1
        let expectedGen = cutoutGeneration
        let expectedCandidateID = activeCandidateID
        cutoutTask?.cancel()
        isBusy = true
        statusMessage = "Extracting Vision subject cutout…"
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

    private func runGenerateThreeCandidates() {
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Generating 3 candidates…"
        errorMessage = nil

        let text = scriptText
        let title = workingTitle
        let promise = viewerPromise
        let recipe = document.promptRecipe
        let aspect = document.aspectPreset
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
                let refs = await storeRef.loadReferenceImages(forAssetIDs: refIDs)
                let generated = try await packagingService.generateThumbnailCandidates(
                    concepts: concepts,
                    referenceImages: refs,
                    aspectPreset: aspect,
                    recipe: recipe,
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

    private func runRemix() {
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Remixing thumbnail…"
        errorMessage = nil
        let instruction = editPromptText
        let wf = workflow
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
                    workflow: wf,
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
                let data = await assetStore.storedData(forAssetID: remixed.assetID)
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
                    baseImageData = data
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

    private func runEvaluate() {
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
        let targetID = activeCandidate?.id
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
                    let spots = ThumbnailCanvasRenderer.computeLocalAttentionHotspots(from: fullJPEG)
                    return (fullJPEG, mobile168, spots)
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
                if let targetID {
                    var bundle = await bundleStore.load(scriptID: sID)
                    if let idx = bundle.thumbnailCandidates.firstIndex(where: { $0.id == targetID }) {
                        bundle.thumbnailCandidates[idx].evaluation = report
                        try? await bundleStore.save(bundle)
                    }
                }
                await MainActor.run {
                    guard evalGeneration == expectedGen else { return }
                    if let targetID, let idx = candidates.firstIndex(where: { $0.id == targetID }) {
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

    private func commitWinningThumbnail() {
        guard !isBusy else { return }
        commitTask?.cancel()
        let doc = document
        let base = baseImageData
        let cutout = subjectCutoutPNGData
        let selectedID = activeCandidate?.id
        let sID = scriptID
        isBusy = true
        statusMessage = "Saving thumbnail…"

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
