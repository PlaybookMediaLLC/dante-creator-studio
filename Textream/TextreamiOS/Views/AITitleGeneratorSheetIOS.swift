//
//  AITitleGeneratorSheetIOS.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Native SwiftUI sheet bringing Phase 3 Anti-Clickbait Multi-Platform Title Generator
//  parity to iOS & iPadOS.
//

import SwiftUI

struct AITitleGeneratorSheetIOS: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let scriptText: String
    let viewerPromise: String
    let snapshot: GeminiSettingsSnapshot
    let onAddWorkingTitles: ([String]) -> Void

    @State private var selectedPlatforms: Set<PublishPlatform> = [.youtubeLongForm, .youtubeShorts, .linkedIn]
    @State private var isLoading = false
    @State private var titles: [PlatformTitleVariant] = []
    @State private var selectedIDs: Set<UUID> = []
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let service = PackagingAIService()

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(PublishPlatform.allCases) { platform in
                            let isOn = selectedPlatforms.contains(platform)
                            Button {
                                if isOn {
                                    if selectedPlatforms.count > 1 { selectedPlatforms.remove(platform) }
                                } else {
                                    selectedPlatforms.insert(platform)
                                }
                            } label: {
                                Text(platform.displayName)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isOn ? palette.accentText : palette.textSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(isOn ? palette.accentSubtle : palette.surface, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }

                if isLoading {
                    ProgressView("Crafting grounded titles…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundStyle(palette.statusDanger)
                        Text(errorMessage).multilineTextAlignment(.center)
                        Button("Try Again") { runGeneration() }
                            .buttonStyle(.bordered)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(titles) { item in
                        let isSelected = selectedIDs.contains(item.id)
                        Button {
                            if isSelected { selectedIDs.remove(item.id) } else { selectedIDs.insert(item.id) }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isSelected ? palette.accentText : palette.textTertiary)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(item.platform.displayName)
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(palette.accentText)
                                        Text(item.clickbaitRisk.displayLabel)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(item.clickbaitRisk == .low ? palette.statusSuccess : palette.statusWarningText)
                                        Spacer()
                                        Text("\(item.characterCount)/\(item.platform.recommendedTitleMaxChars)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    if !item.supportingClaimExcerpt.isEmpty {
                                        Text("Grounded in: \"\(item.supportingClaimExcerpt)\"")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Title Generator")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        requestGeneration &+= 1
                        activeTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add (\(selectedIDs.count))") {
                        let chosen = titles.filter { selectedIDs.contains($0.id) }.map(\.title)
                        onAddWorkingTitles(chosen)
                        dismiss()
                    }
                    .disabled(selectedIDs.isEmpty || isLoading || errorMessage != nil)
                }
            }
        }
        .onAppear { runGeneration() }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
    }

    private func runGeneration() {
        requestGeneration &+= 1
        let expectedGen = requestGeneration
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
                    guard requestGeneration == expectedGen else { return }
                    titles = generated
                    selectedIDs = Set(generated.filter { $0.clickbaitRisk != .high }.prefix(3).map(\.id))
                    isLoading = false
                    activeTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    isLoading = false
                    activeTask = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    errorMessage = error.localizedDescription
                    isLoading = false
                    activeTask = nil
                }
            }
        }
    }
}
