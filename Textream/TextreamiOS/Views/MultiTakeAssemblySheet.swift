//
//  MultiTakeAssemblySheet.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Scene-by-scene multi-take review, keeper take selection, inline clip playback,
//  burned-in kinetic caption styling, and stitched MP4 export to Photos or Share Sheet.
//

@preconcurrency import AVFoundation
import AVKit
import Foundation
import SwiftUI
import UIKit

struct MultiTakeAssemblySheet: View {
    let controller: PromptSessionController
    let recordingsStore: SavedRecordingsStore
    let onDismissComplete: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @State private var player: AVPlayer?
    @State private var previewingTakeID: UUID?
    @State private var captionsEnabled = true
    @State private var captionStyle: KineticCaptionStyle = .boldPop
    @State private var captionPosition: KineticCaptionPosition = .lowerThird

    @State private var composer = MultiTakeVideoComposer()
    @State private var isExporting = false
    @State private var exportProgress: Double = 0
    @State private var exportedResult: MultiTakeComposeResult?
    @State private var exportedSRTURL: URL?
    @State private var isSavingToPhotos = false
    @State private var savedToPhotosSuccess = false
    @State private var errorMessage: String?

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var session: MultiTakeSession? {
        controller.multiTakeSession
    }

    private var keeperCount: Int {
        session?.orderedKeeperTakes().count ?? 0
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let session {
                        summaryCard(session: session)

                        if let player, previewingTakeID != nil {
                            playerPreviewCard(player: player)
                        }

                        scenesSection(session: session)
                        captionOptionsSection
                        exportSection(session: session)
                    } else {
                        ContentUnavailableView(
                            "No Multi-Take Session",
                            systemImage: "film.stack",
                            description: Text("Enable Multi-Take Recording to capture and assemble scenes.")
                        )
                    }
                }
                .padding(18)
            }
            .background(palette.canvasBackground.ignoresSafeArea())
            .navigationTitle("Assemble & Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        composer.cancelActiveExport()
                        teardownPlayer()
                        dismiss()
                    }
                    .accessibilityIdentifier("multiTakeDoneButton")
                }
            }
        }
        .interactiveDismissDisabled(isExporting)
        .onDisappear {
            composer.cancelActiveExport()
            // Synchronously release AVPlayer BEFORE resuming AVCaptureSession.
            teardownPlayer()
            onDismissComplete()
        }
    }

    // MARK: - Summary

    private func summaryCard(session: MultiTakeSession) -> some View {
        let totalSecs = session.totalKeeperDurationSeconds
        let totalFormatted = PromptSessionController.durationString(totalSecs)
        return HStack(spacing: 14) {
            Image(systemName: "film.stack")
                .font(.title2.weight(.semibold))
                .foregroundStyle(palette.accent)
                .frame(width: 40, height: 40)
                .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(session.scriptTitle)
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Text("\(session.completedSceneCount) of \(session.scenes.count) scenes ready · \(totalFormatted)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(palette.textSecondary)
            }
            Spacer()
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    // MARK: - Inline Take Preview

    private func playerPreviewCard(player: AVPlayer) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            VideoPlayer(player: player)
                .frame(height: 220)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )

            Button {
                teardownPlayer()
            } label: {
                Text("Close Preview")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Scenes & Keeper Selection

    private func scenesSection(session: MultiTakeSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SCENES & KEEPER TAKES")
                .font(.caption.weight(.bold))
                .foregroundStyle(palette.textTertiary)

            ForEach(session.scenes) { scene in
                let takes = session.takes(for: scene.id)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("Scene \(scene.index + 1)")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(palette.accentSubtle, in: Capsule())

                        Text(scene.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)

                        Spacer()

                        if takes.isEmpty {
                            Text("Not recorded")
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                        }
                    }

                    if !takes.isEmpty {
                        VStack(spacing: 6) {
                            ForEach(takes) { take in
                                takeRow(session: session, scene: scene, take: take)
                            }
                        }
                    }
                }
                .padding(14)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
            }
        }
    }

    private func takeRow(
        session: MultiTakeSession,
        scene: RecordingScene,
        take: RecordedSceneTake
    ) -> some View {
        let isPreviewing = previewingTakeID == take.id
        return HStack(spacing: 8) {
            Button {
                controller.selectKeeperTake(sceneID: scene.id, takeID: take.id)
                exportedResult = nil
                savedToPhotosSuccess = false
            } label: {
                Image(systemName: take.isKeeper ? "star.fill" : "star")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(take.isKeeper ? palette.accent : palette.textTertiary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(take.isKeeper ? "Selected keeper take" : "Mark Take \(take.takeNumber) as keeper")

            VStack(alignment: .leading, spacing: 2) {
                Text("Take \(take.takeNumber)\(take.isKeeper ? " · Keeper" : "")")
                    .font(.subheadline.weight(take.isKeeper ? .semibold : .regular))
                    .foregroundStyle(palette.textPrimary)
                Text(PromptSessionController.durationString(take.durationSeconds))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.textSecondary)
            }

            Spacer()

            Button {
                if isPreviewing {
                    teardownPlayer()
                } else {
                    startPreview(sessionID: session.id, take: take)
                }
            } label: {
                Image(systemName: isPreviewing ? "stop.fill" : "play.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isPreviewing ? .white : palette.textPrimary)
                    .frame(width: 36, height: 36)
                    .background(
                        isPreviewing ? palette.accent : palette.canvasBackground,
                        in: Circle()
                    )
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPreviewing ? "Stop preview" : "Preview Take \(take.takeNumber)")

            Button(role: .destructive) {
                if previewingTakeID == take.id {
                    teardownPlayer()
                }
                controller.deleteTake(sceneID: scene.id, takeID: take.id)
                exportedResult = nil
                savedToPhotosSuccess = false
            } label: {
                Image(systemName: "trash")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.statusDanger)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete Take \(take.takeNumber)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            take.isKeeper ? palette.accentSubtle.opacity(0.55) : palette.canvasBackground,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    // MARK: - Kinetic Caption Options

    private var captionOptionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("BURNED-IN KINETIC CAPTIONS")
                .font(.caption.weight(.bold))
                .foregroundStyle(palette.textTertiary)

            VStack(alignment: .leading, spacing: 12) {
                Toggle("Burn captions into exported video", isOn: $captionsEnabled)
                    .font(.subheadline.weight(.semibold))
                    .tint(palette.accent)
                    .onChange(of: captionsEnabled) { _, _ in
                        exportedResult = nil
                        savedToPhotosSuccess = false
                    }

                if captionsEnabled {
                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Style")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        Picker("Caption Style", selection: $captionStyle) {
                            ForEach(KineticCaptionStyle.allCases) { style in
                                Text(style.label).tag(style)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: captionStyle) { _, _ in
                            exportedResult = nil
                            savedToPhotosSuccess = false
                        }
                        Text(captionStyle.subtitle)
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Position")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        Picker("Caption Position", selection: $captionPosition) {
                            ForEach(KineticCaptionPosition.allCases) { pos in
                                Text(pos.label).tag(pos)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: captionPosition) { _, _ in
                            exportedResult = nil
                            savedToPhotosSuccess = false
                        }
                    }
                }
            }
            .padding(14)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
        }
    }

    // MARK: - Export Controls

    private func exportSection(session: MultiTakeSession) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let errorMessage, !errorMessage.isEmpty {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(palette.statusDanger)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.statusDanger.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if isExporting {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(captionsEnabled ? "Stitching & burning captions…" : "Stitching keeper takes…")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        Spacer()
                        Text("\(Int((exportProgress * 100).rounded()))%")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(palette.accentText)
                    }
                    ProgressView(value: exportProgress, total: 1.0)
                        .tint(palette.accent)
                    Button(role: .destructive) {
                        composer.cancelActiveExport()
                    } label: {
                        Text("Cancel Export")
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
                .padding(14)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let result = exportedResult {
                VStack(alignment: .leading, spacing: 10) {
                    Label(
                        "Ready · \(PromptSessionController.durationString(result.durationSeconds)) (\(Int(result.renderSize.width))×\(Int(result.renderSize.height)))",
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.statusSuccess)

                    HStack(spacing: 10) {
                        Button {
                            Task { await saveExportedVideoToPhotos(result: result) }
                        } label: {
                            HStack(spacing: 6) {
                                if isSavingToPhotos {
                                    ProgressView()
                                        .tint(.white)
                                } else {
                                    Image(systemName: savedToPhotosSuccess ? "checkmark" : "photo.on.rectangle.angled")
                                }
                                Text(savedToPhotosSuccess ? "Saved to Photos" : "Save to Photos")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(
                                savedToPhotosSuccess ? palette.statusSuccess : palette.accent,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isSavingToPhotos || savedToPhotosSuccess)
                        .accessibilityIdentifier("multiTakeSavePhotosButton")

                        ShareLink(item: result.outputURL) {
                            Label("Share", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                                .frame(minWidth: 108, minHeight: 46)
                                .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(palette.borderStrong, lineWidth: 1)
                                )
                        }
                        .accessibilityIdentifier("multiTakeShareButton")
                    }

                    if let srtURL = exportedSRTURL {
                        ShareLink(item: srtURL) {
                            Label("Share Captions (.srt)", systemImage: "captions.bubble")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.accentText)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
                .padding(14)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(palette.statusSuccess.opacity(0.4), lineWidth: 1)
                )
            }

            Button {
                Task { await runExport(session: session) }
            } label: {
                Label(
                    exportedResult == nil
                        ? (captionsEnabled ? "Stitch & Burn Captions (\(keeperCount) Clips)" : "Stitch Keepers (\(keeperCount) Clips)")
                        : "Re-Export Video",
                    systemImage: "wand.and.stars"
                )
                .font(.headline)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(palette.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(keeperCount == 0 || isExporting)
            .opacity(keeperCount == 0 || isExporting ? 0.45 : 1)
            .accessibilityIdentifier("multiTakeExportButton")
        }
    }

    // MARK: - Actions

    private func startPreview(sessionID: UUID, take: RecordedSceneTake) {
        teardownPlayer()
        guard let url = try? controller.multiTakeStore.resolveTakeURL(
            sessionID: sessionID,
            relativeFilename: take.relativeFilename
        ) else {
            errorMessage = "Could not locate clip for Take \(take.takeNumber)."
            return
        }
        let nextPlayer = AVPlayer(url: url)
        player = nextPlayer
        previewingTakeID = take.id
        nextPlayer.play()
    }

    private func teardownPlayer() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        previewingTakeID = nil
    }

    private func runExport(session: MultiTakeSession) async {
        guard !isExporting else { return }
        teardownPlayer()
        errorMessage = nil
        savedToPhotosSuccess = false
        exportedSRTURL = nil

        let keepers = session.orderedKeeperTakes()
        guard !keepers.isEmpty else {
            errorMessage = "Record at least one scene take before exporting."
            return
        }

        var segments: [MultiTakeComposeSegment] = []
        segments.reserveCapacity(keepers.count)
        for pair in keepers {
            do {
                let url = try controller.multiTakeStore.resolveTakeURL(
                    sessionID: session.id,
                    relativeFilename: pair.take.relativeFilename
                )
                segments.append(
                    MultiTakeComposeSegment(
                        url: url,
                        sceneTitle: pair.scene.title,
                        spokenText: pair.scene.spokenText,
                        transcriptRecord: pair.take.transcriptRecord
                    )
                )
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }

        let outputURL: URL
        do {
            outputURL = try controller.multiTakeStore.makeStitchedExportURL(scriptTitle: session.scriptTitle)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        isExporting = true
        exportProgress = 0
        defer { isExporting = false }

        let options = MultiTakeComposeOptions(
            captionsEnabled: captionsEnabled,
            captionStyle: captionStyle,
            captionPosition: captionPosition,
            scriptTitle: session.scriptTitle,
            targetWPM: controller.configuration.targetWPM,
            scriptID: controller.configuration.scriptID
        )

        do {
            let result = try await composer.compose(
                segments: segments,
                outputURL: outputURL,
                options: options
            ) { fraction in
                exportProgress = fraction
            }
            exportedResult = result
            if !result.captionPlan.stitchedTranscriptRecord.wordTimings.isEmpty {
                exportedSRTURL = TakeSidecarPersistence().writeTemporaryExport(
                    record: result.captionPlan.stitchedTranscriptRecord,
                    format: .srt
                )
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveExportedVideoToPhotos(result: MultiTakeComposeResult) async {
        guard !isSavingToPhotos else { return }
        isSavingToPhotos = true
        errorMessage = nil
        defer { isSavingToPhotos = false }
        do {
            _ = try await recordingsStore.saveStitchedVideo(
                at: result.outputURL,
                transcriptRecord: result.captionPlan.stitchedTranscriptRecord
            )
            savedToPhotosSuccess = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
