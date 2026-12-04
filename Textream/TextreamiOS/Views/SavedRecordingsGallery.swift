import AVFoundation
import AVKit
import Photos
import SwiftUI

struct SavedRecordingsGridLayout {
    static let spacing: CGFloat = 8
    static let horizontalPadding: CGFloat = 16

    static func columnCount(for width: CGFloat) -> Int {
        switch width {
        case ..<600: 2
        case ..<900: 4
        default: min(6, max(4, Int((width - horizontalPadding * 2) / 170)))
        }
    }

    static func itemWidth(for width: CGFloat) -> CGFloat {
        let count = CGFloat(columnCount(for: width))
        return max(1, (width - horizontalPadding * 2 - spacing * (count - 1)) / count)
    }
}

struct SavedRecordingsGallery: View {
    enum PresentationMode: Equatable, Sendable {
        case sheet
        case tab
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var store: SavedRecordingsStore
    var roughCutOptions: RoughCutOptions = .default
    var fallbackLocaleIdentifier: String? = nil
    var pronunciationDictionaryProvider: (@Sendable () async -> PronunciationDictionary?)? = nil
    var presentationMode: PresentationMode = .sheet
    @State private var selectedRecording: SavedRecording?
    @State private var isSelecting = false
    @State private var selectedIdentifiers: Set<String> = []
    @State private var deletionErrorMessage: String?

    var body: some View {
        let baseGallery = NavigationStack {
            GeometryReader { geometry in
                let width = geometry.size.width
                Group {
                    if store.isLoading {
                        ProgressView("Loading recordings…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if store.authorizationState == .denied {
                        photosAccessView
                    } else if store.recordings.isEmpty && store.removedVideoTranscripts.isEmpty {
                        ContentUnavailableView(
                            "No Saved Recordings",
                            systemImage: "video",
                            description: Text(
                                "Videos you record with Dante for Creators will appear here after they are saved to Photos."
                            )
                        )
                    } else {
                        recordingsGrid(width: width)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle(presentationMode == .tab ? "Review" : "Recordings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { galleryToolbar }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isSelecting { selectionToolbar }
            }
        }
        .task { await store.loadRecordings() }
        .onAppear { store.beginObservingPhotoLibrary() }
        .onDisappear { store.endObservingPhotoLibrary() }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, !store.isDeleting else { return }
            Task { await store.refreshIfAuthorized() }
        }
        .onChange(of: store.recordings.map(\.assetIdentifier)) { _, identifiers in
            selectedIdentifiers.formIntersection(identifiers)
            if identifiers.isEmpty { isSelecting = false }
        }
        .fullScreenCover(item: $selectedRecording) { recording in
            SavedRecordingPlayer(
                recording: recording,
                store: store,
                roughCutOptions: roughCutOptions,
                fallbackLocaleIdentifier: fallbackLocaleIdentifier,
                pronunciationDictionaryProvider: pronunciationDictionaryProvider
            )
        }
        .alert("Unable to Delete", isPresented: deletionAlertBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deletionErrorMessage ?? "The selected recordings could not be deleted.")
        }

        if presentationMode == .sheet {
            baseGallery
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .interactiveDismissDisabled(store.isDeleting || store.isEditing)
        } else {
            baseGallery
        }
    }

    @ToolbarContentBuilder
    private var galleryToolbar: some ToolbarContent {
        if isSelecting || presentationMode == .sheet {
            ToolbarItem(placement: .cancellationAction) {
                if isSelecting {
                    Button("Cancel") { finishSelecting() }
                        .disabled(store.isDeleting)
                } else {
                    Button("Done") { dismiss() }
                        .disabled(store.isEditing)
                }
            }
        }
        ToolbarItem(placement: .confirmationAction) {
            if !isSelecting, !store.recordings.isEmpty {
                Button("Select") { isSelecting = true }
                    .disabled(store.isDeleting || store.isEditing)
            }
        }
    }

    private func recordingsGrid(width: CGFloat) -> some View {
        let count = SavedRecordingsGridLayout.columnCount(for: width)
        let columns = Array(
            repeating: GridItem(.flexible(), spacing: SavedRecordingsGridLayout.spacing),
            count: count
        )
        return ScrollView {
            if store.authorizationState == .limited {
                limitedAccessNotice
                    .padding(.horizontal, SavedRecordingsGridLayout.horizontalPadding)
                    .padding(.top, 8)
            }

            if !store.recordings.isEmpty {
                LazyVGrid(columns: columns, spacing: SavedRecordingsGridLayout.spacing) {
                    ForEach(store.recordings) { recording in
                        let hydrationTaskID = "\(recording.assetIdentifier)|\(roughCutOptions.minSilenceToCutSeconds)|\(roughCutOptions.prePadSeconds)|\(roughCutOptions.postPadSeconds)"
                        Button {
                            handleTap(recording)
                        } label: {
                            recordingTile(recording)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                selectedIdentifiers = [recording.assetIdentifier]
                                isSelecting = true
                            } label: {
                                Label("Select", systemImage: "checkmark.circle")
                            }

                            if let metadata = store.sidecarMetadata(for: recording.assetIdentifier, options: roughCutOptions),
                               metadata.hasSidecar {
                                if let roughCut = metadata.roughCutSummary, roughCut.isAvailable {
                                    Section(roughCut.badgeText) {
                                        ForEach(TakeExportFormat.roughCutFormats) { format in
                                            ShareLink(
                                                item: store.exportTransferable(
                                                    for: recording.assetIdentifier,
                                                    format: format,
                                                    roughCutOptions: roughCutOptions
                                                ),
                                                preview: SharePreview(format.label, image: Image(systemName: "scissors"))
                                            ) {
                                                Label(format.label, systemImage: "scissors")
                                            }
                                        }
                                    }
                                }

                                if metadata.hasWordTimings {
                                    Menu("Transcripts (JSON)", systemImage: "doc.text") {
                                        ForEach(TakeExportFormat.transcriptFormats) { format in
                                            ShareLink(
                                                item: store.exportTransferable(
                                                    for: recording.assetIdentifier,
                                                    format: format,
                                                    roughCutOptions: roughCutOptions,
                                                    fallbackLocaleIdentifier: fallbackLocaleIdentifier,
                                                    pronunciationDictionaryProvider: pronunciationDictionaryProvider
                                                ),
                                                preview: SharePreview(format.label, image: Image(systemName: "doc.text"))
                                            ) {
                                                Label(format.label, systemImage: "doc.text")
                                            }
                                        }
                                    }
                                }

                                if metadata.hasWordTimings || metadata.hasMarkers {
                                    Menu("Captions & Markers", systemImage: "captions.bubble") {
                                        ForEach(TakeExportFormat.markerAndCaptionFormats) { format in
                                            if format.isEnabled(hasCaptions: metadata.hasWordTimings, hasMarkers: metadata.hasMarkers) {
                                                ShareLink(
                                                    item: store.exportTransferable(
                                                        for: recording.assetIdentifier,
                                                        format: format,
                                                        roughCutOptions: roughCutOptions
                                                    ),
                                                    preview: SharePreview(format.label, image: Image(systemName: "captions.bubble"))
                                                ) {
                                                    Label("Export \(format.shortLabel)", systemImage: "captions.bubble")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .task(id: hydrationTaskID) {
                            await store.hydrateSidecarMetadata(for: recording.assetIdentifier, options: roughCutOptions)
                        }
                    }
                }
                .padding(.horizontal, SavedRecordingsGridLayout.horizontalPadding)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }

            if !store.removedVideoTranscripts.isEmpty {
                removedVideoTranscriptsSection
                    .padding(.horizontal, SavedRecordingsGridLayout.horizontalPadding)
                    .padding(.bottom, 20)
            }
        }
    }

    private var removedVideoTranscriptsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Video Removed from Photos (Transcript Available)", systemImage: "doc.text.magnifyingglass")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("removedVideoTranscriptsHeader")

            ForEach(store.removedVideoTranscripts) { item in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.metadata.scriptTitle.isEmpty ? "Untitled Take" : item.metadata.scriptTitle)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text("Video removed from Photos · Transcript & markers preserved")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if item.metadata.hasWordTimings || item.metadata.hasMarkers {
                        Menu {
                            if item.metadata.hasWordTimings {
                                Section("Transcripts (JSON)") {
                                    ForEach(TakeExportFormat.transcriptFormats) { format in
                                        ShareLink(
                                            item: store.exportTransferable(
                                                for: item.assetIdentifier,
                                                format: format,
                                                roughCutOptions: roughCutOptions,
                                                fallbackLocaleIdentifier: fallbackLocaleIdentifier,
                                                pronunciationDictionaryProvider: pronunciationDictionaryProvider
                                            ),
                                            preview: SharePreview(format.label, image: Image(systemName: "doc.text"))
                                        ) {
                                            Label(format.label, systemImage: "doc.text")
                                        }
                                    }
                                }
                            }
                            Section("Captions & Markers") {
                                ForEach(TakeExportFormat.markerAndCaptionFormats) { format in
                                    if format.isEnabled(hasCaptions: item.metadata.hasWordTimings, hasMarkers: item.metadata.hasMarkers) {
                                        ShareLink(
                                            item: store.exportTransferable(
                                                for: item.assetIdentifier,
                                                format: format,
                                                roughCutOptions: roughCutOptions
                                            ),
                                            preview: SharePreview(format.label, image: Image(systemName: "captions.bubble"))
                                        ) {
                                            Label("Export \(format.shortLabel)", systemImage: "captions.bubble")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(
                            item.metadata.hasWordTimings
                                ? "Export preserved transcript"
                                : "Export preserved markers"
                        )
                        .accessibilityHint(
                            item.metadata.hasWordTimings
                                ? "Share exact-spelling Transcript JSON, captions, or timeline markers"
                                : "Share timeline markers"
                        )
                    }
                    Button(role: .destructive) {
                        store.removeOrphanedTranscript(assetIdentifier: item.assetIdentifier)
                    } label: {
                        Image(systemName: "trash")
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .accessibilityLabel("Delete preserved transcript")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    private var selectionToolbar: some View {
        HStack(spacing: 12) {
            Button(allVisibleRecordingsAreSelected ? "Deselect All" : "Select All") {
                if allVisibleRecordingsAreSelected {
                    selectedIdentifiers.removeAll()
                } else {
                    selectedIdentifiers = Set(store.recordings.map(\.assetIdentifier))
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .disabled(store.isDeleting)

            Spacer(minLength: 8)

            Text(selectionCountText)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)

            Button(role: .destructive) {
                deleteSelection()
            } label: {
                Group {
                    if store.isDeleting {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.secondary)
                    } else {
                        Image(systemName: "trash")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
                .frame(width: 32, height: 32)
                .foregroundStyle(.red)
                .glassEffect(.regular.interactive(), in: .circle)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tint(.red)
            .disabled(selectedIdentifiers.isEmpty || store.isDeleting)
            .accessibilityLabel("Delete from Photos")
            .accessibilityHint("Deletes the selected recordings from Photos")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
    }

    private func recordingTile(_ recording: SavedRecording) -> some View {
        let isSelected = selectedIdentifiers.contains(recording.assetIdentifier)
        let metadata = store.sidecarMetadata(for: recording.assetIdentifier, options: roughCutOptions)
        let hasSidecar = metadata?.hasSidecar == true
        let roughCutSummary = metadata?.roughCutSummary
        let baseAccessibilityValue = isSelecting
            ? "\(Self.durationText(recording.duration)), \(isSelected ? "Selected" : "Not selected")"
            : Self.durationText(recording.duration)
        let combinedAccessibilityValue: String = {
            if !isSelecting, let spoken = roughCutSummary?.accessibilityDescription, !spoken.isEmpty {
                return "\(baseAccessibilityValue). \(spoken)"
            }
            return baseAccessibilityValue
        }()

        return ZStack(alignment: .bottomLeading) {
            Color.black
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    Image(uiImage: recording.thumbnail)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .clipped()

            LinearGradient(
                colors: [.clear, .black.opacity(0.78)],
                startPoint: .center,
                endPoint: .bottom
            )

            if hasSidecar && !isSelecting {
                Text("CC")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(DantePalette(colorScheme: .dark).accent.opacity(0.9), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            if !isSelecting, let pillText = roughCutSummary?.tilePillText {
                HStack(spacing: 3) {
                    Image(systemName: "scissors")
                        .font(.system(size: 8.5, weight: .bold))
                    Text(pillText)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 2.5)
                .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                )
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }

            HStack(alignment: .bottom) {
                Text(recording.createdAt, format: .dateTime.month(.abbreviated).day())
                Spacer()
                Text(Self.durationText(recording.duration))
                    .monospacedDigit()
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(9)

            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.9), isSelected ? Color.accentColor : .black.opacity(0.45))
                    .font(.system(size: 25, weight: .semibold))
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .clipShape(.rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .stroke(isSelected ? Color.accentColor : .white.opacity(0.12), lineWidth: isSelected ? 3 : 1)
        }
        .contentShape(.rect(cornerRadius: 14))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Recording from \(recording.createdAt.formatted(date: .abbreviated, time: .shortened))"
        )
        .accessibilityValue(combinedAccessibilityValue)
        .accessibilityHint(
            isSelecting
                ? "Double tap to change selection"
                : (roughCutSummary?.isAvailable == true
                    ? "Double tap to play. Long press to export rough cut, transcript JSON, and captions."
                    : (metadata?.hasWordTimings == true
                        ? "Double tap to play. Long press to export transcript JSON and captions."
                        : (metadata?.hasMarkers == true
                            ? "Double tap to play. Long press to export timeline markers."
                            : "Double tap to play")))
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("savedRecordingTile")
    }

    private var photosAccessView: some View {
        ContentUnavailableView {
            Label("Photos Access Is Off", systemImage: "photo.on.rectangle.angled")
        } description: {
            Text("Allow Photos access to view and manage videos recorded with Dante for Creators.")
        } actions: {
            Button("Open Settings") { openSettings() }
                .buttonStyle(.glassProminent)
        }
    }

    private var limitedAccessNotice: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.badge.exclamationmark")
            Text("Only recordings included in your limited Photos access are shown.")
                .font(.caption)
            Spacer(minLength: 8)
            Button("Manage") { openSettings() }
                .font(.caption.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .padding(12)
        .background(.thinMaterial, in: .rect(cornerRadius: 14))
    }

    private var deletionAlertBinding: Binding<Bool> {
        Binding(
            get: { deletionErrorMessage != nil },
            set: { if !$0 { deletionErrorMessage = nil } }
        )
    }

    private var allVisibleRecordingsAreSelected: Bool {
        !store.recordings.isEmpty
            && selectedIdentifiers == Set(store.recordings.map(\.assetIdentifier))
    }

    private var selectionCountText: String {
        selectedIdentifiers.isEmpty
            ? "Select recordings"
            : "\(selectedIdentifiers.count) selected"
    }

    private func handleTap(_ recording: SavedRecording) {
        if isSelecting {
            if !selectedIdentifiers.insert(recording.assetIdentifier).inserted {
                selectedIdentifiers.remove(recording.assetIdentifier)
            }
        } else {
            selectedRecording = recording
        }
    }

    private func finishSelecting() {
        isSelecting = false
        selectedIdentifiers.removeAll()
    }

    private func deleteSelection() {
        let identifiers = selectedIdentifiers
        guard !identifiers.isEmpty else { return }
        Task {
            do {
                let deleted = try await store.deleteRecordings(with: identifiers)
                selectedIdentifiers.subtract(deleted)
                if store.recordings.isEmpty { isSelecting = false }
            } catch {
                let nsError = error as NSError
                guard nsError.domain == PHPhotosErrorDomain,
                      nsError.code == PHPhotosError.userCancelled.rawValue else {
                    deletionErrorMessage = error.localizedDescription
                    return
                }
            }
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private static func durationText(_ duration: TimeInterval) -> String {
        let totalSeconds = max(0, Int(duration.rounded()))
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}

private struct SavedRecordingPlayer: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let store: SavedRecordingsStore
    let roughCutOptions: RoughCutOptions
    let fallbackLocaleIdentifier: String?
    let pronunciationDictionaryProvider: (@Sendable () async -> PronunciationDictionary?)?
    @State private var recording: SavedRecording
    @State private var player: AVPlayer?
    @State private var didFail = false
    @State private var isPreparingEditor = false
    @State private var isSavingEdit = false
    @State private var editorRequest: NativeVideoEditorRequest?
    @State private var editingErrorMessage: String?

    init(
        recording: SavedRecording,
        store: SavedRecordingsStore,
        roughCutOptions: RoughCutOptions = .default,
        fallbackLocaleIdentifier: String? = nil,
        pronunciationDictionaryProvider: (@Sendable () async -> PronunciationDictionary?)? = nil
    ) {
        self.store = store
        self.roughCutOptions = roughCutOptions
        self.fallbackLocaleIdentifier = fallbackLocaleIdentifier
        self.pronunciationDictionaryProvider = pronunciationDictionaryProvider
        _recording = State(initialValue: recording)
    }

    var body: some View {
        let metadata = store.sidecarMetadata(for: recording.assetIdentifier, options: roughCutOptions)
        let roughCut = metadata?.roughCutSummary
        let hasRoughCut = roughCut?.isAvailable == true
        let hasTranscript = metadata?.hasWordTimings == true

        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    VideoPlayer(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                } else if didFail {
                    ContentUnavailableView(
                        "Recording Unavailable",
                        systemImage: "video.slash",
                        description: Text(
                            "The video may have been removed from Photos or is not available on this device."
                        )
                    )
                    .foregroundStyle(.white)
                } else {
                    ProgressView("Loading recording…")
                        .tint(.white)
                        .foregroundStyle(.white)
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let roughCut, roughCut.isAvailable {
                    HStack(spacing: 8) {
                        Image(systemName: roughCut.hasCuts ? "scissors" : "checkmark.circle")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(
                                roughCut.hasCuts
                                    ? DantePalette(colorScheme: .dark).statusSuccess
                                    : DantePalette(colorScheme: .dark).accentText
                            )
                        Text(roughCut.badgeText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.88))
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(Color.white.opacity(0.14))
                            .frame(height: 1)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(roughCut.accessibilityDescription)
                }
            }
            .navigationTitle(recording.createdAt.formatted(date: .abbreviated, time: .shortened))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(.black, for: .navigationBar)
            .toolbar {
                if hasRoughCut || hasTranscript {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            if let roughCut, roughCut.isAvailable {
                                Section(roughCut.badgeText) {
                                    ForEach(TakeExportFormat.roughCutFormats) { format in
                                        ShareLink(
                                            item: store.exportTransferable(
                                                for: recording.assetIdentifier,
                                                format: format,
                                                roughCutOptions: roughCutOptions
                                            ),
                                            preview: SharePreview(format.label, image: Image(systemName: "scissors"))
                                        ) {
                                            Label(format.label, systemImage: "scissors")
                                        }
                                    }
                                }
                            }
                            if hasTranscript {
                                Section("Transcripts (JSON)") {
                                    ForEach(TakeExportFormat.transcriptFormats) { format in
                                        ShareLink(
                                            item: store.exportTransferable(
                                                for: recording.assetIdentifier,
                                                format: format,
                                                roughCutOptions: roughCutOptions,
                                                fallbackLocaleIdentifier: fallbackLocaleIdentifier,
                                                pronunciationDictionaryProvider: pronunciationDictionaryProvider
                                            ),
                                            preview: SharePreview(format.label, image: Image(systemName: "doc.text"))
                                        ) {
                                            Label(format.label, systemImage: "doc.text")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Label(
                                hasRoughCut && hasTranscript
                                    ? "Export Timeline & Transcript"
                                    : (hasRoughCut ? "Export Rough Cut" : "Export Transcript JSON"),
                                systemImage: "square.and.arrow.up"
                            )
                        }
                        .disabled(
                            isPreparingEditor
                                || isSavingEdit
                                || editorRequest != nil
                                || store.isEditing
                        )
                        .accessibilityHint(
                            hasRoughCut && hasTranscript
                                ? "Share Rough Cut timeline or exact-spelling Transcript JSON"
                                : (hasRoughCut ? "Share Rough Cut timeline" : "Share exact-spelling Transcript JSON")
                        )
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Edit") { prepareNativeEditor() }
                        .disabled(
                            player == nil
                                || didFail
                                || isPreparingEditor
                                || isSavingEdit
                        )
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .disabled(
                            isPreparingEditor
                                || isSavingEdit
                                || editorRequest != nil
                                || store.isEditing
                        )
                }
            }
        }
        .overlay {
            if isPreparingEditor || isSavingEdit {
                ZStack {
                    Color.black.opacity(0.35).ignoresSafeArea()
                    ProgressView(
                        isSavingEdit ? "Saving edited copy…" : "Preparing editor…"
                    )
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .background(.regularMaterial, in: .rect(cornerRadius: 16))
                }
            }
        }
        .task(id: recording.assetIdentifier) {
            await store.hydrateSidecarMetadata(for: recording.assetIdentifier, options: roughCutOptions)
            await loadAndPlayRecording()
        }
        .onDisappear {
            guard editorRequest == nil else { return }
            player?.pause()
        }
        .fullScreenCover(item: $editorRequest) { request in
            NativeVideoEditor(request: request) { result in
                finishNativeEditor(result, sourceURL: request.sourceURL)
            }
            .ignoresSafeArea()
        }
        .alert("Unable to Edit", isPresented: editingAlertBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(editingErrorMessage ?? "The recording could not be edited.")
        }
    }

    private var editingAlertBinding: Binding<Bool> {
        Binding(
            get: { editingErrorMessage != nil },
            set: { if !$0 { editingErrorMessage = nil } }
        )
    }

    private func loadAndPlayRecording() async {
        didFail = false
        player?.pause()
        player = nil
        // A newly-created Photos asset can be persisted before its AVAsset is
        // visible to the next synchronous fetch. Retry briefly so the edited
        // copy begins playing instead of showing a false unavailable state.
        for attempt in 0..<6 {
            if let asset = await store.videoAsset(for: recording), !Task.isCancelled {
                let loadedPlayer = AVPlayer(playerItem: AVPlayerItem(asset: asset.asset))
                player = loadedPlayer
                loadedPlayer.play()
                return
            }
            guard !Task.isCancelled else { return }
            if attempt < 5 {
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        didFail = true
    }

    private func prepareNativeEditor() {
        guard !isPreparingEditor, !isSavingEdit else { return }
        player?.pause()
        isPreparingEditor = true
        Task {
            do {
                let sourceURL = try await store.runPrepareEdit(for: recording)
                guard UIVideoEditorController.canEditVideo(atPath: sourceURL.path) else {
                    removeEditWorkspace(containing: sourceURL)
                    throw SavedRecordingsEditError.nativeEditorUnavailable
                }
                isPreparingEditor = false
                editorRequest = NativeVideoEditorRequest(sourceURL: sourceURL)
            } catch is CancellationError {
                isPreparingEditor = false
                store.finishEditing()
                player?.play()
            } catch {
                isPreparingEditor = false
                store.finishEditing()
                editingErrorMessage = error.localizedDescription
                player?.play()
            }
        }
    }

    private func finishNativeEditor(
        _ result: NativeVideoEditorResult,
        sourceURL: URL
    ) {
        editorRequest = nil
        switch result {
        case .cancelled:
            removeEditWorkspace(containing: sourceURL)
            store.finishEditing()
            player?.play()
        case .failed(let error):
            removeEditWorkspace(containing: sourceURL)
            store.finishEditing()
            editingErrorMessage = error.localizedDescription
            player?.play()
        case .saved(let editedURL):
            isSavingEdit = true
            let workspaceURL = sourceURL.deletingLastPathComponent()
            Task {
                defer {
                    isSavingEdit = false
                }
                do {
                    recording = try await store.runSaveEditedRecording(
                        at: editedURL,
                        sourceWorkspaceURL: workspaceURL
                    )
                } catch {
                    editingErrorMessage = error.localizedDescription
                    player?.play()
                }
            }
        }
    }

    private func removeEditWorkspace(containing videoURL: URL) {
        SavedRecordingsStore.removeTemporaryVideo(at: videoURL.deletingLastPathComponent())
    }
}

struct NativeVideoEditorRequest: Identifiable {
    let id = UUID()
    let sourceURL: URL
}

enum NativeVideoEditorResult {
    case saved(URL)
    case cancelled
    case failed(Error)
}

/// UIKit's public video editor provides the same native trimming timeline used
/// by the system media picker without relying on a private Photos URL scheme.
@MainActor
struct NativeVideoEditor: UIViewControllerRepresentable {
    let request: NativeVideoEditorRequest
    let completion: @MainActor (NativeVideoEditorResult) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(completion: completion)
    }

    func makeUIViewController(context: Context) -> UIVideoEditorController {
        Self.makeController(
            request: request,
            delegate: context.coordinator
        )
    }

    static func makeController(
        request: NativeVideoEditorRequest,
        delegate: Coordinator
    ) -> UIVideoEditorController {
        let editor = UIVideoEditorController()
        editor.delegate = delegate
        configure(editor, sourceURL: request.sourceURL)
        return editor
    }

    static func configure(_ editor: UIVideoEditorController, sourceURL: URL) {
        editor.videoPath = sourceURL.path
        editor.videoMaximumDuration = 0
        editor.videoQuality = .typeHigh
    }

    func updateUIViewController(
        _ uiViewController: UIVideoEditorController,
        context: Context
    ) {}

    final class Coordinator: NSObject,
        UIVideoEditorControllerDelegate,
        UINavigationControllerDelegate
    {
        private let completion: @MainActor (NativeVideoEditorResult) -> Void
        private var didComplete = false

        init(completion: @escaping @MainActor (NativeVideoEditorResult) -> Void) {
            self.completion = completion
        }

        func videoEditorController(
            _ editor: UIVideoEditorController,
            didSaveEditedVideoToPath editedVideoPath: String
        ) {
            finish(with: .saved(URL(fileURLWithPath: editedVideoPath)))
        }

        func videoEditorControllerDidCancel(_ editor: UIVideoEditorController) {
            finish(with: .cancelled)
        }

        func videoEditorController(
            _ editor: UIVideoEditorController,
            didFailWithError error: Error
        ) {
            finish(with: .failed(error))
        }

        private func finish(with result: NativeVideoEditorResult) {
            guard !didComplete else { return }
            didComplete = true
            completion(result)
        }
    }
}

#if DEBUG
#Preview("Mixed orientations") {
    SavedRecordingsGallery(
        store: SavedRecordingsStore(
            previewRecordings: [
                SavedRecording(
                    assetIdentifier: "landscape",
                    thumbnail: SavedRecordingsGallery.previewThumbnail(
                        size: CGSize(width: 640, height: 360),
                        color: .systemIndigo,
                        label: "16:9"
                    ),
                    createdAt: .now,
                    duration: 68
                ),
                SavedRecording(
                    assetIdentifier: "portrait",
                    thumbnail: SavedRecordingsGallery.previewThumbnail(
                        size: CGSize(width: 360, height: 640),
                        color: .systemOrange,
                        label: "9:16"
                    ),
                    createdAt: .now.addingTimeInterval(-3_600),
                    duration: 7
                ),
                SavedRecording(
                    assetIdentifier: "square",
                    thumbnail: SavedRecordingsGallery.previewThumbnail(
                        size: CGSize(width: 480, height: 480),
                        color: .systemGreen,
                        label: "1:1"
                    ),
                    createdAt: .now.addingTimeInterval(-7_200),
                    duration: 125
                )
            ]
        )
    )
}

@MainActor
private extension SavedRecordingsGallery {
    static func previewThumbnail(size: CGSize, color: UIColor, label: String) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let text = NSAttributedString(
                string: label,
                attributes: [
                    .font: UIFont.systemFont(ofSize: min(size.width, size.height) * 0.18, weight: .bold),
                    .foregroundColor: UIColor.white
                ]
            )
            let textSize = text.size()
            text.draw(
                at: CGPoint(
                    x: (size.width - textSize.width) / 2,
                    y: (size.height - textSize.height) / 2
                )
            )
        }
    }
}
#endif
