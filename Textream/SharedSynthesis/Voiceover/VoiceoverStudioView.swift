//
//  VoiceoverStudioView.swift
//  Dante for Creators
//
//  Accessible cross-platform (macOS + iOS) Voiceover Studio sheet (`#100`, `#105`):
//  - Segmented scene/sentence list operable 100% via VoiceOver & keyboard without depending on waveform visuals.
//  - Non-destructive undo/redo revision switcher with model-update pinning opt-in banner.
//  - Mastering preset (`-16 LUFS`, `-14 LUFS`, `-23 LUFS`), `VideoTimebase` selector,
//    cancellation support, synthetic provenance disclosure reminder, and 44x44pt hit targets.
//

import DanteSynthesisKit
import SwiftUI

struct VoiceoverStudioView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let scriptID: UUID
    let scriptTitle: String
    let pages: [String]
    let localeIdentifier: String
    let dictionary: PronunciationDictionary
    let speakerAssignments: [String: SpeakerVoiceAssignment]?
    let installedModelRevision: String
    let assetStore: NarrationAssetStore
    let onExportCompleted: ((VoiceoverExportBundle) -> Void)?

    @State private var options: VoiceoverExportOptions
    @State private var revisions: [NarrationProjectRevision] = []
    @State private var selectedRevisionIndex: Int = 0
    @State private var isRendering: Bool = false
    @State private var isExporting: Bool = false
    @State private var statusText: String?
    @State private var errorText: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var activeTaskID: UUID?

    private var isWorking: Bool { isRendering || isExporting }
    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }

    init(
        scriptID: UUID,
        scriptTitle: String,
        pages: [String],
        localeIdentifier: String = "en-US",
        dictionary: PronunciationDictionary,
        speakerAssignments: [String: SpeakerVoiceAssignment]?,
        installedModelRevision: String,
        assetStore: NarrationAssetStore = .shared,
        onExportCompleted: ((VoiceoverExportBundle) -> Void)?
    ) {
        self.scriptID = scriptID
        self.scriptTitle = scriptTitle
        self.pages = pages
        self.localeIdentifier = localeIdentifier
        self.dictionary = dictionary
        self.speakerAssignments = speakerAssignments
        self.installedModelRevision = installedModelRevision
        self.assetStore = assetStore
        self.onExportCompleted = onExportCompleted
        var initialOptions = VoiceoverExportOptions()
        initialOptions.localeIdentifier = localeIdentifier
        self._options = State(initialValue: initialOptions)
    }

    private var activeRevision: NarrationProjectRevision? {
        guard selectedRevisionIndex >= 0 && selectedRevisionIndex < revisions.count else { return nil }
        return revisions[selectedRevisionIndex]
    }

    private var localePolicy: LocaleNarrationPolicy {
        LocalizedNarrationCoordinator.evaluatePolicy(
            localeIdentifier: options.localeIdentifier,
            voiceID: options.voiceID
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    disclosureCard
                    if let rev = activeRevision, rev.hasNewerModelAvailable(installedModelRevision: installedModelRevision) {
                        modelUpdateBanner(rev)
                    }
                    configurationCard
                    revisionSwitcherCard
                    segmentListCard
                }
                .padding(20)
            }
            .background(palette.canvasBackground)
            .navigationTitle("Voiceover Studio")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        activeTask?.cancel()
                        dismiss()
                    }
                }
            }
            .task {
                await reloadRevisions()
            }
            .onDisappear {
                activeTask?.cancel()
            }
        }
        #if os(macOS)
        .frame(minWidth: 580, minHeight: 560)
        #endif
    }

    private var disclosureCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(scriptTitle)
                .font(.headline)
                .foregroundStyle(palette.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Label(VoiceoverExporter.syntheticDisclosureText, systemImage: "waveform.badge.mic")
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let localeNote = localePolicy.disclosureNote {
                Label(localeNote, systemImage: "globe")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let statusText {
                Label(statusText, systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func modelUpdateBanner(_ rev: NarrationProjectRevision) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                Label("Revision #\(rev.revisionNumber) is pinned to model \(rev.modelRevision). Model \(installedModelRevision) is available.", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                regenerateWithNewerModelButton
            }
            VStack(alignment: .leading, spacing: 8) {
                Label("Revision #\(rev.revisionNumber) is pinned to model \(rev.modelRevision). Model \(installedModelRevision) is available.", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                regenerateWithNewerModelButton
            }
        }
        .padding(12)
        .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var regenerateWithNewerModelButton: some View {
        Button {
            startRender(forceFreshModel: true)
        } label: {
            Text("Regenerate with newer model")
                .font(.caption.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 10)
        }
        .buttonStyle(.borderedProminent)
        .disabled(isWorking)
    }

    private var configurationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Mastering Target", selection: $options.masteringPreset) {
                ForEach(VoiceoverMasteringPreset.allCases) { preset in
                    Text(preset.displayLabel).tag(preset)
                }
            }
            .pickerStyle(.menu)

            Picker("NLE Timebase", selection: $options.timebase) {
                ForEach(VideoTimebase.allCases) { tb in
                    Text(tb.displayLabel).tag(tb)
                }
            }
            .pickerStyle(.menu)

            Toggle("Include synthetic narration track in FCPXML (lane -1, preserves dialogue.human)", isOn: $options.userApprovedSyntheticNLETrack)
                .font(.caption)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    renderButton
                    if activeRevision != nil {
                        exportButton
                    }
                    if isWorking {
                        cancelButton
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    renderButton
                    if activeRevision != nil {
                        exportButton
                    }
                    if isWorking {
                        cancelButton
                    }
                }
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var renderButton: some View {
        Button {
            startRender(forceFreshModel: false)
        } label: {
            Label(isRendering ? "Rendering…" : "Render Revision", systemImage: "waveform")
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 14)
        }
        .buttonStyle(.borderedProminent)
        .disabled(isWorking)
    }

    private var exportButton: some View {
        Button {
            startExport()
        } label: {
            Label(isExporting ? "Exporting…" : "Export Production Bundle", systemImage: "square.and.arrow.up")
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 14)
        }
        .buttonStyle(.bordered)
        .disabled(isWorking || activeRevision == nil)
    }

    private var cancelButton: some View {
        Button(role: .destructive) {
            activeTask?.cancel()
            activeTask = nil
            activeTaskID = nil
            isRendering = false
            isExporting = false
            statusText = "Cancelled voiceover task."
        } label: {
            Label("Cancel", systemImage: "xmark.circle")
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 12)
        }
        .buttonStyle(.bordered)
    }

    private var revisionUndoRedoButtons: some View {
        HStack(spacing: 8) {
            Button {
                if selectedRevisionIndex + 1 < revisions.count {
                    selectedRevisionIndex += 1
                }
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.bordered)
            .keyboardShortcut("z", modifiers: [.command])
            .accessibilityLabel("Switch to previous revision")
            .disabled(selectedRevisionIndex + 1 >= revisions.count)

            Button {
                if selectedRevisionIndex > 0 {
                    selectedRevisionIndex -= 1
                }
            } label: {
                Label("Redo", systemImage: "arrow.uturn.forward")
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.bordered)
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .accessibilityLabel("Switch to newer revision")
            .disabled(selectedRevisionIndex <= 0)
        }
    }

    private var revisionSwitcherCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("Non-Destructive Revisions (\(revisions.count))")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if revisions.count > 1 {
                        revisionUndoRedoButtons
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Non-Destructive Revisions (\(revisions.count))")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    if revisions.count > 1 {
                        revisionUndoRedoButtons
                    }
                }
            }

            if let rev = activeRevision {
                Text("Revision #\(rev.revisionNumber) · \(rev.segments.count) segments · Model \(rev.modelRevision)")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            } else {
                Text("No saved revisions yet. Render a revision to build mastered WAV/M4A, captions, and FCPXML.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var segmentListCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Segmented Timeline")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
                .accessibilityAddTraits(.isHeader)

            if let rev = activeRevision, !rev.segments.isEmpty {
                ForEach(rev.segments) { seg in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Scene \(seg.pageIndex + 1)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(palette.accent)
                            if let role = seg.speakerRole {
                                Text(role)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(palette.accentSubtle, in: Capsule())
                            }
                            Spacer()
                            let sec = Double(seg.sampleCount) / Double(max(1, seg.sampleRateHz))
                            Text(String(format: "%.1fs", sec))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(palette.textSecondary)
                                .accessibilityLabel(String(format: "%.1f seconds", sec))
                        }
                        Text(seg.text.isEmpty ? "[Timed silence hold]" : seg.text)
                            .font(.caption)
                            .foregroundStyle(palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityElement(children: .combine)
                }
            } else {
                Text("Segments appear here once rendered. Works completely with VoiceOver and keyboard navigation.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: selectedRevisionIndex)
    }

    private func reloadRevisions() async {
        revisions = await assetStore.listRevisions(forScriptID: scriptID)
        selectedRevisionIndex = 0
    }

    private func startRender(forceFreshModel: Bool) {
        activeTask?.cancel()
        let taskID = UUID()
        activeTaskID = taskID
        isRendering = true
        isExporting = false
        errorText = nil
        statusText = "Rendering segmented voiceover…"

        let previous = forceFreshModel ? nil : activeRevision
        let engine = AppleSpeechEngine()
        let currentOptions = options
        activeTask = Task { @MainActor in
            do {
                let rev = try await VoiceoverExporter.renderRevision(
                    scriptID: scriptID,
                    pages: pages,
                    dictionary: dictionary,
                    speakerAssignments: speakerAssignments,
                    previousRevision: previous,
                    engine: engine,
                    assetStore: assetStore,
                    options: currentOptions,
                    installedModelRevision: installedModelRevision
                )
                guard !Task.isCancelled, activeTaskID == taskID else { return }
                await reloadRevisions()
                statusText = "Saved revision #\(rev.revisionNumber) (\(rev.segments.count) segments)."
            } catch is CancellationError {
                // Clean user cancellation — do not surface an error alert
            } catch {
                if activeTaskID == taskID {
                    errorText = error.localizedDescription
                }
            }
            if activeTaskID == taskID {
                isRendering = false
            }
        }
    }

    private func startExport() {
        guard let rev = activeRevision else { return }
        activeTask?.cancel()
        let taskID = UUID()
        activeTaskID = taskID
        isRendering = false
        isExporting = true
        errorText = nil
        statusText = "Mastering & exporting production bundle…"

        let currentOptions = options
        activeTask = Task { @MainActor in
            do {
                let bundle = try await VoiceoverExporter.exportBundle(
                    revision: rev,
                    scriptTitle: scriptTitle,
                    pages: pages,
                    assetStore: assetStore,
                    options: currentOptions
                )
                guard !Task.isCancelled, activeTaskID == taskID else { return }
                statusText = "Exported production bundle to \(bundle.exportDirectory.lastPathComponent)."
                onExportCompleted?(bundle)
            } catch is CancellationError {
                // Clean user cancellation — do not surface an error alert
            } catch {
                if activeTaskID == taskID {
                    errorText = error.localizedDescription
                }
            }
            if activeTaskID == taskID {
                isExporting = false
            }
        }
    }
}
