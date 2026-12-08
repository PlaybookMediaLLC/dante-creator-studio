//
//  AITitleGeneratorSheet.swift
//  Dante for Creators (macOS)
//
//  Phase 3 Anti-Clickbait Multi-Platform Title Generator sheet:
//  generates truthful platform-specific titles grounded in verbatim script excerpts,
//  displays character length budgets & clickbait risk badges, and adds selected titles
//  directly to `ScriptPackaging.workingTitles`.
//

import SwiftUI

struct AITitleGeneratorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let scriptText: String
    let viewerPromise: String
    let snapshot: GeminiSettingsSnapshot
    let palette: DantePalette
    let onAddWorkingTitles: ([String]) -> Void

    @State private var selectedPlatforms: Set<PublishPlatform> = [.youtubeLongForm, .youtubeShorts, .linkedIn]
    @State private var isLoading = false
    @State private var titles: [PlatformTitleVariant]
    @State private var selectedIDs: Set<UUID>
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let hasPreviewTitles: Bool
    private let service = PackagingAIService()

    init(
        scriptText: String,
        viewerPromise: String,
        snapshot: GeminiSettingsSnapshot,
        palette: DantePalette,
        initialPreviewTitles: [PlatformTitleVariant]? = nil,
        onAddWorkingTitles: @escaping ([String]) -> Void
    ) {
        self.scriptText = scriptText
        self.viewerPromise = viewerPromise
        self.snapshot = snapshot
        self.palette = palette
        self.hasPreviewTitles = initialPreviewTitles != nil
        self.onAddWorkingTitles = onAddWorkingTitles
        let seeded = initialPreviewTitles ?? []
        _titles = State(initialValue: seeded)
        _selectedIDs = State(initialValue: Set(seeded.prefix(2).map(\.id)))
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(palette.borderSubtle)
            platformSelectorBar
            Divider().overlay(palette.borderSubtle)
            contentArea
            Divider().overlay(palette.borderSubtle)
            footerBar
        }
        .frame(width: 680, height: 520)
        .background(palette.canvasBackground)
        .onAppear {
            if !hasPreviewTitles {
                runGeneration()
            }
        }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "text.badge.star")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(palette.accentText)
                .frame(width: 30, height: 30)
                .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("Anti-Clickbait Title Generator")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Text("Platform-tailored titles grounded in verifiable excerpts from your script.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            }
            Spacer()
            Button {
                runGeneration()
            } label: {
                Label(isLoading ? "Generating…" : "Regenerate", systemImage: "sparkles")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isLoading || selectedPlatforms.isEmpty)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(palette.surface)
    }

    private var platformSelectorBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(PublishPlatform.allCases) { platform in
                    let isOn = selectedPlatforms.contains(platform)
                    Button {
                        if isOn {
                            if selectedPlatforms.count > 1 {
                                selectedPlatforms.remove(platform)
                            }
                        } else {
                            selectedPlatforms.insert(platform)
                        }
                    } label: {
                        Text(platform.displayName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isOn ? palette.accentText : palette.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(isOn ? palette.accentSubtle : palette.surface, in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(isOn ? palette.accentText.opacity(0.45) : palette.borderSubtle, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .background(palette.surface.opacity(0.4))
    }

    @ViewBuilder
    private var contentArea: some View {
        if isLoading {
            VStack(spacing: 10) {
                ProgressView()
                Text("Crafting grounded titles and verifying script claims…")
                    .font(.callout)
                    .foregroundStyle(palette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(palette.statusDanger)
                Text(errorMessage)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                Button("Try Again") { runGeneration() }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(titles) { item in
                        titleRow(item)
                    }
                }
                .padding(16)
            }
        }
    }

    private func titleRow(_ item: PlatformTitleVariant) -> some View {
        let isSelected = selectedIDs.contains(item.id)
        let riskColor: Color = {
            switch item.clickbaitRisk {
            case .low:    return palette.statusSuccess
            case .medium: return palette.statusWarningText
            case .high:   return palette.statusDanger
            }
        }()

        return Button {
            if isSelected { selectedIDs.remove(item.id) } else { selectedIDs.insert(item.id) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isSelected ? palette.accentText : palette.textTertiary)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(item.platform.displayName)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.accentSubtle, in: Capsule())

                        Text(item.clickbaitRisk.displayLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(riskColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(riskColor.opacity(0.14), in: Capsule())

                        Label(
                            item.claimVerifiedInScript ? "Verified in script" : "Check claim",
                            systemImage: item.claimVerifiedInScript ? "checkmark.seal.fill" : "exclamationmark.circle"
                        )
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(item.claimVerifiedInScript ? palette.statusSuccess : palette.statusWarningText)

                        Spacer()

                        Text("\(item.characterCount)/\(item.platform.recommendedTitleMaxChars) chars")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(item.exceedsRecommendedLength ? palette.statusWarningText : palette.textTertiary)
                    }

                    Text(item.title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .multilineTextAlignment(.leading)

                    if !item.supportingClaimExcerpt.isEmpty {
                        Text("Grounded in: \"\(item.supportingClaimExcerpt)\"")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .multilineTextAlignment(.leading)
                    }

                    if !item.promiseAlignmentNote.isEmpty {
                        Text(item.promiseAlignmentNote)
                            .font(.caption2)
                            .foregroundStyle(palette.textTertiary)
                            .multilineTextAlignment(.leading)
                    }
                }
            }
            .padding(12)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? palette.accentText.opacity(0.5) : palette.borderSubtle, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var footerBar: some View {
        HStack {
            Text("Adds selected titles to Working Titles (up to \(ScriptPackaging.maxWorkingTitlesCount) total).")
                .font(.caption)
                .foregroundStyle(palette.textTertiary)
            Spacer()
            Button("Cancel") {
                requestGeneration &+= 1
                activeTask?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            Button("Add Selected (\(selectedIDs.count))") {
                let chosen = titles.filter { selectedIDs.contains($0.id) }.map(\.title)
                onAddWorkingTitles(chosen)
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
            .disabled(selectedIDs.isEmpty || isLoading || errorMessage != nil)
            .accessibilityIdentifier("macAITitleGeneratorAddButton")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(palette.surface)
    }

    private func runGeneration() {
        requestGeneration &+= 1
        let expectedGeneration = requestGeneration
        activeTask?.cancel()
        isLoading = true
        titles = []
        selectedIDs = []
        errorMessage = nil
        let text = scriptText
        let promise = viewerPromise
        let platforms = Array(selectedPlatforms)
        let snap = snapshot

        activeTask = Task {
            do {
                let generated = try await service.generatePlatformTitles(
                    scriptText: text,
                    viewerPromise: promise,
                    platforms: platforms,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGeneration else { return }
                    titles = generated
                    selectedIDs = Set(generated.filter { $0.clickbaitRisk != .high }.prefix(3).map(\.id))
                    isLoading = false
                    activeTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard requestGeneration == expectedGeneration else { return }
                    isLoading = false
                    activeTask = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGeneration else { return }
                    errorMessage = error.localizedDescription
                    isLoading = false
                    activeTask = nil
                }
            }
        }
    }
}
