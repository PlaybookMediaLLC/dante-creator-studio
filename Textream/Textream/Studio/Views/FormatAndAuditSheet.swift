//
//  FormatAndAuditSheet.swift
//  Dante for Creators (macOS)
//
//  Phase 5 Format Conversion, Copyright Provenance Preflight & Brand Consistency Validator
//  (Primary Home: Review stage `⌘4`, `AGENTS.md §6.1`):
//  - Formats tab: On-device AVFoundation + Apple Vision Auto-Reframe multi-platform converter
//  - Copyright tab: Media asset license ledger + mandatory non-legal-advice disclaimer + deterministic/AI preflight
//  - Brand Audit tab: BrandKitProfile editor (`BrandKitStore`) + deterministic + 4-pillar multimodal brand audit
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum FormatAndAuditTab: String, CaseIterable, Identifiable {
    case formats = "Format Convert"
    case copyright = "Copyright Check"
    case brand = "Brand Audit"

    var id: String { rawValue }
}

struct FormatAndAuditSheet: View {
    @Environment(\.dismiss) private var dismiss

    let scriptID: UUID
    let scriptText: String
    let workingTitle: String
    let winningThumbnailAssetID: String?
    let thumbnailStore: ScriptThumbnailStore
    let snapshot: GeminiSettingsSnapshot
    let palette: DantePalette

    @State private var selectedTab: FormatAndAuditTab = .formats

    // Format Conversion state
    @State private var selectedSourceVideoURL: URL?
    @State private var selectedPreset: PlatformMediaPreset = .youtubeShorts9x16
    @State private var enableAutoReframe = true
    @State private var enforceDurationTrim = true
    @State private var formatOutputs: [FormatConversionOutput] = []

    // Copyright Ledger & Audit state
    @State private var assetLedger: [MediaAssetLicenseEntry] = []
    @State private var newAssetName = ""
    @State private var newAssetKind: MediaAssetKind = .music
    @State private var newAssetStatus: AssetLicenseStatus = .licensedOwned
    @State private var newAssetProvider = ""
    @State private var newAssetLicenseRef = ""
    @State private var newAssetAttribution = ""
    @State private var copyrightAudit: CopyrightAuditReport?

    // Brand Kit & Audit state
    @State private var brandKit: BrandKitProfile = .danteDefault
    @State private var forbiddenTermsText = ""
    @State private var requiredDisclaimersText = ""
    @State private var brandAudit: BrandConsistencyReport?

    @State private var isBusy = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var ledgerPersistTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let auditService = AuditAIService()
    private let bundleStore: PublishingBundleStore
    private let brandKitStore: BrandKitStore

    private let hasPreviewSeed: Bool

    init(
        scriptID: UUID,
        scriptText: String,
        workingTitle: String,
        winningThumbnailAssetID: String?,
        thumbnailStore: ScriptThumbnailStore,
        snapshot: GeminiSettingsSnapshot,
        palette: DantePalette,
        initialTab: FormatAndAuditTab = .formats,
        initialPreviewBundle: ScriptPublishingBundle? = nil,
        initialPreviewBrandKit: BrandKitProfile? = nil
    ) {
        self.scriptID = scriptID
        self.scriptText = scriptText
        self.workingTitle = workingTitle
        self.winningThumbnailAssetID = winningThumbnailAssetID
        self.thumbnailStore = thumbnailStore
        self.snapshot = snapshot
        self.palette = palette
        self.hasPreviewSeed = initialPreviewBundle != nil || initialPreviewBrandKit != nil
        self.bundleStore = PublishingBundleStore(
            directoryURL: PublishingBundleStore.directoryURL(alongsideThumbnailStore: thumbnailStore)
        )
        self.brandKitStore = BrandKitStore(
            catalogFileURL: BrandKitStore.catalogURL(alongsideThumbnailStore: thumbnailStore)
        )
        _selectedTab = State(initialValue: initialTab)
        if let preview = initialPreviewBundle {
            _formatOutputs = State(initialValue: preview.formatOutputs)
            _assetLedger = State(initialValue: preview.assetLicenseLedger)
            _copyrightAudit = State(initialValue: preview.copyrightAudit)
            _brandAudit = State(initialValue: preview.brandAudit)
        }
        if let kit = initialPreviewBrandKit {
            _brandKit = State(initialValue: kit)
            _forbiddenTermsText = State(initialValue: kit.forbiddenTerms.joined(separator: ", "))
            _requiredDisclaimersText = State(initialValue: kit.requiredDisclaimers.joined(separator: ", "))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(palette.borderSubtle)

            HStack {
                SettingsSegmentedPill(
                    options: FormatAndAuditTab.allCases,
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
                    case .formats:
                        formatsTabView
                    case .copyright:
                        copyrightTabView
                    case .brand:
                        brandAuditTabView
                    }
                }
                .padding(18)
            }

            Divider().overlay(palette.borderSubtle)
            footerBar
        }
        .frame(width: 820, height: 630)
        .background(palette.canvasBackground)
        .task {
            if !hasPreviewSeed { await loadInitialState() }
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
            icon: "slider.horizontal.below.rectangle",
            title: "Formats, Copyright & Brand Audits",
            subtitle: "On-device Apple Vision reframe & AVFoundation export + deterministic & Gemini publishing preflight.",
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
            HStack(spacing: 6) {
                Circle()
                    .fill(snapshot.isEnabled ? palette.statusSuccess : palette.textTertiary)
                    .frame(width: 6, height: 6)
                Text(snapshot.isEnabled ? "Gemini AI + Local Deterministic Checks Active" : "Local On-Device Mode (Enable Gemini AI in Settings for Multimodal Audits)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textSecondary)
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

    // MARK: - 1. Formats Tab

    private var formatsTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    DanteStudioButton(
                        selectedSourceVideoURL == nil ? "Choose Source Video (.mov / .mp4)" : (selectedSourceVideoURL?.lastPathComponent ?? "Video Selected"),
                        icon: "film",
                        style: .secondary,
                        palette: palette
                    ) {
                        chooseSourceVideo()
                    }

                    DanteStudioMenuPill(
                        icon: "rectangle.portrait.and.arrow.right",
                        options: PlatformMediaPreset.allPresets,
                        selection: $selectedPreset,
                        palette: palette,
                        compact: false
                    ) { preset in
                        "\(preset.displayName) · \(preset.resolutionLabel)"
                    }
                    .accessibilityLabel("Export format preset")

                    Spacer()
                }

                HStack(spacing: 16) {
                    Toggle("Apple Vision Auto-Reframe (Keep Speaker Centered)", isOn: $enableAutoReframe)
                        .disabled(selectedPreset.isAudioOnly)
                    Toggle("Trim to Platform Max Duration", isOn: $enforceDurationTrim)
                        .disabled(selectedPreset.maxDurationSeconds == nil)
                }
                .font(.system(size: 12))
                .foregroundStyle(palette.textSecondary)

                DanteStudioButton(
                    "Convert & Export \(selectedPreset.displayName)",
                    icon: "film.stack",
                    style: .primary,
                    isDisabled: isBusy || selectedSourceVideoURL == nil,
                    palette: palette
                ) {
                    runFormatConversion()
                }
                .accessibilityIdentifier("macFormatConvertRunButton")
            }
            .padding(14)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

            if !formatOutputs.isEmpty {
                Text("CONVERTED OUTPUTS (\(formatOutputs.count))")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .tracking(0.5)
                ForEach(formatOutputs) { output in
                    HStack(spacing: 12) {
                        Image(systemName: output.width > 0 ? "film.fill" : "waveform")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.accentText)
                            .frame(width: 30, height: 30)
                            .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(output.platformName)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.textPrimary)
                                if output.autoReframed {
                                    DanteStudioStatusPill(label: "Auto-Reframed", color: palette.accentText, showDot: false)
                                }
                            }
                            Text("\(output.outputFilename) · \(output.width > 0 ? "\(output.width)×\(output.height)" : "Audio M4A") · \(Int(output.durationSeconds.rounded()))s")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: output.fileSizeBytes, countStyle: .file))
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(palette.canvasBackground, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.borderSubtle, lineWidth: 1))
                    }
                    .padding(11)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                }
            }
        }
    }

    // MARK: - 2. Copyright Tab

    private var copyrightTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(palette.statusWarningText)
                Text(CopyrightAuditReport.mandatoryNonLegalDisclaimer)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.statusWarningText.opacity(0.11), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.statusWarningText.opacity(0.3), lineWidth: 1))

            VStack(alignment: .leading, spacing: 10) {
                Text("PROVENANCE LEDGER ENTRY")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .tracking(0.5)
                HStack(alignment: .bottom, spacing: 8) {
                    DanteStudioInputField(
                        label: "Asset Name",
                        placeholder: "e.g., Lo-Fi Beat #4",
                        text: $newAssetName,
                        palette: palette
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Kind")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.textTertiary)
                        DanteStudioMenuPill(
                            options: MediaAssetKind.allCases,
                            selection: $newAssetKind,
                            palette: palette,
                            compact: false,
                            labelForOption: \.displayName
                        )
                        .accessibilityLabel("Asset kind")
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("License")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.textTertiary)
                        DanteStudioMenuPill(
                            options: AssetLicenseStatus.allCases,
                            selection: $newAssetStatus,
                            palette: palette,
                            compact: false,
                            labelForOption: \.displayName
                        )
                        .accessibilityLabel("Asset license status")
                    }
                }
                HStack(alignment: .bottom, spacing: 8) {
                    DanteStudioInputField(label: "Provider", placeholder: "Epidemic Sound", text: $newAssetProvider, palette: palette)
                    DanteStudioInputField(label: "License ID / URL", placeholder: "ES-2026-88412", text: $newAssetLicenseRef, isMonospaced: true, palette: palette)
                    DanteStudioInputField(label: "Attribution (if CC)", placeholder: "Optional credit", text: $newAssetAttribution, palette: palette)
                    DanteStudioButton(
                        "Add",
                        icon: "plus",
                        style: .secondary,
                        isDisabled: newAssetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        palette: palette
                    ) {
                        addAssetToLedger()
                    }
                }
            }
            .padding(14)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

            if !assetLedger.isEmpty {
                ForEach(assetLedger) { entry in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(entry.assetName)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(palette.textPrimary)
                                DanteStudioStatusPill(label: entry.kind.displayName, color: palette.accentText, showDot: false)
                            }
                            Text("\(entry.licenseStatus.displayName)\(entry.sourceProvider.isEmpty ? "" : " · \(entry.sourceProvider)")\(entry.licenseReference.isEmpty ? "" : " · Ref: \(entry.licenseReference)")")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        Button {
                            removeAssetFromLedger(entry.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(11)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                }
            }

            DanteStudioButton(
                "Run Copyright Verification Preflight",
                icon: "checkmark.shield",
                style: .primary,
                isDisabled: isBusy,
                palette: palette
            ) {
                runCopyrightAudit()
            }
            .accessibilityIdentifier("macCopyrightPreflightButton")

            if let report = copyrightAudit {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        DanteStudioStatusPill(
                            label: "Preflight Result: \(report.overallSeverity.displayLabel)",
                            color: severityColor(report.overallSeverity)
                        )
                        Spacer()
                        Text("\(report.unverifiedAssetCount) unverified asset(s)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.textSecondary)
                    }
                    ForEach(report.findings) { finding in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                DanteStudioStatusPill(
                                    label: "\(finding.severity.displayLabel) · \(finding.category)",
                                    color: severityColor(finding.severity)
                                )
                                Spacer()
                                Text(finding.isDeterministicLocal ? "Local Rule" : "Gemini Preflight")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(palette.textTertiary)
                            }
                            Text(finding.summary).font(.system(size: 12.5)).foregroundStyle(palette.textPrimary)
                            Text(finding.recommendedAction).font(.system(size: 11.5)).foregroundStyle(palette.textSecondary)
                        }
                        .padding(11)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                    }
                }
            }
        }
    }

    // MARK: - 3. Brand Consistency Tab

    private var brandAuditTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text("ACTIVE CHANNEL BRAND KIT")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .tracking(0.5)
                HStack(spacing: 8) {
                    DanteStudioInputField(label: "Brand Kit Name", placeholder: "Channel Brand Kit", text: $brandKit.name, palette: palette)
                    DanteStudioInputField(label: "Primary", placeholder: "#FFFFFF", text: $brandKit.primaryHex, colorSwatchHex: brandKit.primaryHex, isMonospaced: true, palette: palette)
                        .frame(width: 116)
                    DanteStudioInputField(label: "Accent", placeholder: "#38BDF8", text: $brandKit.accentHex, colorSwatchHex: brandKit.accentHex, isMonospaced: true, palette: palette)
                        .frame(width: 116)
                    DanteStudioInputField(label: "Background", placeholder: "#0B1120", text: $brandKit.backgroundHex, colorSwatchHex: brandKit.backgroundHex, isMonospaced: true, palette: palette)
                        .frame(width: 116)
                }
                HStack(spacing: 8) {
                    DanteStudioInputField(label: "Headline Font", placeholder: "HelveticaNeue-CondensedBlack", text: $brandKit.headlineFontName, palette: palette)
                    DanteStudioInputField(label: "Tone of Voice", placeholder: "Direct, trustworthy, high-signal", text: $brandKit.toneOfVoice, palette: palette)
                }
                HStack(spacing: 8) {
                    DanteStudioInputField(label: "Forbidden Terms", placeholder: "Comma-separated", text: $forbiddenTermsText, palette: palette)
                    DanteStudioInputField(label: "Required Disclaimers", placeholder: "Comma-separated", text: $requiredDisclaimersText, palette: palette)
                }
                HStack(spacing: 10) {
                    DanteStudioButton("Save Brand Kit", icon: "tray.and.arrow.down", style: .secondary, palette: palette) {
                        saveBrandKit()
                    }
                    DanteStudioButton(
                        "Run 4-Pillar Brand Audit",
                        icon: "paintpalette",
                        style: .primary,
                        isDisabled: isBusy,
                        palette: palette
                    ) {
                        runBrandAudit()
                    }
                    .accessibilityIdentifier("macBrandAuditRunButton")
                    Spacer()
                }
            }
            .padding(14)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

            if let report = brandAudit {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 14) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Brand Consistency Score")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text("\(report.scores.overallScore)")
                                    .font(.system(size: 24, weight: .bold).monospacedDigit())
                                    .foregroundStyle(palette.textPrimary)
                                Text("/ 100")
                                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                                    .foregroundStyle(palette.textTertiary)
                            }
                        }

                        Spacer()

                        HStack(spacing: 14) {
                            brandMiniPillar("Typography", score: report.scores.typographyScore)
                            brandMiniPillar("Color", score: report.scores.colorHarmonyScore)
                            brandMiniPillar("Layout", score: report.scores.layoutHierarchyScore)
                            brandMiniPillar("Identity", score: report.scores.visualIdentityScore)
                        }
                    }
                    .padding(12)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

                    ForEach(report.findings) { finding in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                DanteStudioStatusPill(
                                    label: "\(finding.severity.displayLabel) · \(finding.pillar)",
                                    color: severityColor(finding.severity)
                                )
                                Spacer()
                                Text(finding.isDeterministicLocal ? "Local Rule" : "Gemini Audit")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(palette.textTertiary)
                            }
                            Text(finding.summary).font(.system(size: 12.5)).foregroundStyle(palette.textPrimary)
                            Text(finding.remediation).font(.system(size: 11.5)).foregroundStyle(palette.textSecondary)
                        }
                        .padding(11)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                    }
                }
            }
        }
    }

    private func brandMiniPillar(_ title: String, score: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(score)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(palette.textPrimary)
            }
            DanteStudioThinProgressBar(
                progress: Double(score) / 100.0,
                tint: score >= 85 ? palette.statusSuccess : palette.accentText,
                palette: palette,
                height: 4
            )
        }
        .frame(width: 94)
    }

    private func severityColor(_ severity: AuditSeverity) -> Color {
        switch severity {
        case .pass:    return palette.statusSuccess
        case .warning: return palette.statusWarningText
        case .blocker: return palette.statusDanger
        }
    }

    // MARK: - Actions

    private func loadInitialState() async {
        async let bundleLoad = bundleStore.load(scriptID: scriptID)
        async let kitLoad = brandKitStore.loadSnapshot()
        let (bundle, kitSnap) = await (bundleLoad, kitLoad)
        await MainActor.run {
            guard requestGeneration == 0 else { return }
            formatOutputs = bundle.formatOutputs
            assetLedger = bundle.assetLicenseLedger
            copyrightAudit = bundle.copyrightAudit
            brandAudit = bundle.brandAudit
            brandKit = kitSnap.activeKit
            forbiddenTermsText = kitSnap.activeKit.forbiddenTerms.joined(separator: ", ")
            requiredDisclaimersText = kitSnap.activeKit.requiredDisclaimers.joined(separator: ", ")
        }
    }

    private func chooseSourceVideo() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        if panel.runModal() == .OK {
            selectedSourceVideoURL = panel.url
        }
    }

    private static func sanitizedExportStem(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
        let stem = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? "dante-export" : String(stem.prefix(80))
    }

    private func runFormatConversion() {
        guard let inputURL = selectedSourceVideoURL else { return }
        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        let stem = Self.sanitizedExportStem(inputURL.deletingPathExtension().lastPathComponent)
        savePanel.nameFieldStringValue = "\(stem)-\(selectedPreset.id).\(selectedPreset.fileExtension)"
        if let utType = UTType(filenameExtension: selectedPreset.fileExtension) {
            savePanel.allowedContentTypes = [utType]
        }
        guard savePanel.runModal() == .OK, let outputURL = savePanel.url else { return }

        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Converting to \(selectedPreset.displayName)…"
        errorMessage = nil

        let preset = selectedPreset
        let autoReframe = enableAutoReframe
        let trim = enforceDurationTrim
        let sID = scriptID

        activeTask = Task {
            do {
                let output = try await StudioMediaConverter.convert(
                    inputURL: inputURL,
                    preset: preset,
                    outputURL: outputURL,
                    enableAutoReframe: autoReframe,
                    enforceMaxDurationTrim: trim
                )
                guard !Task.isCancelled else { return }
                let updatedBundle = try? await bundleStore.update(scriptID: sID) { bundle in
                    bundle.formatOutputs.insert(output, at: 0)
                }
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    if let updatedBundle {
                        formatOutputs = updatedBundle.formatOutputs
                    } else {
                        formatOutputs.insert(output, at: 0)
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

    private func addAssetToLedger() {
        let entry = MediaAssetLicenseEntry(
            assetName: newAssetName,
            kind: newAssetKind,
            licenseStatus: newAssetStatus,
            sourceProvider: newAssetProvider,
            licenseReference: newAssetLicenseRef,
            attributionText: newAssetAttribution
        )
        guard !entry.assetName.isEmpty else { return }
        assetLedger.insert(entry, at: 0)
        newAssetName = ""
        newAssetProvider = ""
        newAssetLicenseRef = ""
        newAssetAttribution = ""
        persistLedger()
    }

    private func removeAssetFromLedger(_ id: UUID) {
        assetLedger.removeAll { $0.id == id }
        persistLedger()
    }

    private func persistLedger() {
        let current = assetLedger
        let sID = scriptID
        ledgerPersistTask?.cancel()
        ledgerPersistTask = Task {
            guard !Task.isCancelled else { return }
            _ = try? await bundleStore.update(scriptID: sID) { bundle in
                bundle.assetLicenseLedger = current
            }
        }
    }

    private func runCopyrightAudit() {
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Running copyright provenance preflight…"
        errorMessage = nil

        let text = scriptText
        let ledger = assetLedger
        let thumbID = winningThumbnailAssetID
        let store = thumbnailStore
        let snap = snapshot
        let sID = scriptID

        activeTask = Task {
            do {
                let thumbData: Data? = if let thumbID {
                    await store.storedData(forAssetID: thumbID)
                } else { nil }
                let report = try await auditService.runCopyrightPreflight(
                    scriptText: text,
                    assetLedger: ledger,
                    thumbnailOrFrameJPEG: thumbData,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                _ = try? await bundleStore.update(scriptID: sID) { bundle in
                    bundle.assetLicenseLedger = ledger
                    bundle.copyrightAudit = report
                }
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    copyrightAudit = report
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

    private func buildNormalizedBrandKit() -> BrandKitProfile {
        BrandKitProfile(
            id: brandKit.id,
            name: brandKit.name.isEmpty ? "Default Brand Kit" : brandKit.name,
            primaryHex: brandKit.primaryHex,
            secondaryHex: brandKit.secondaryHex,
            accentHex: brandKit.accentHex,
            backgroundHex: brandKit.backgroundHex,
            headlineFontName: brandKit.headlineFontName,
            bodyFontName: brandKit.bodyFontName,
            toneOfVoice: brandKit.toneOfVoice,
            forbiddenTerms: forbiddenTermsText.split(separator: ",").map { String($0) },
            requiredDisclaimers: requiredDisclaimersText.split(separator: ",").map { String($0) },
            logoAssetID: brandKit.logoAssetID
        )
    }

    private func saveBrandKit() {
        let normalized = buildNormalizedBrandKit()
        brandKit = normalized
        Task {
            do {
                _ = try await brandKitStore.upsertKit(normalized, setActive: true)
            } catch {
                await MainActor.run { errorMessage = error.localizedDescription }
            }
        }
    }

    private func runBrandAudit() {
        let normalizedKit = buildNormalizedBrandKit()
        brandKit = normalizedKit
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Running 4-pillar brand audit…"
        errorMessage = nil

        let text = scriptText
        let title = workingTitle
        let thumbID = winningThumbnailAssetID
        let store = thumbnailStore
        let snap = snapshot
        let sID = scriptID

        activeTask = Task {
            do {
                _ = try? await brandKitStore.upsertKit(normalizedKit, setActive: true)
                let thumbData: Data? = if let thumbID {
                    await store.storedData(forAssetID: thumbID)
                } else { nil }
                let report = try await auditService.runBrandConsistencyAudit(
                    brandKit: normalizedKit,
                    scriptText: text,
                    workingTitle: title,
                    thumbnailJPEG: thumbData,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                _ = try? await bundleStore.update(scriptID: sID) { bundle in
                    bundle.brandKitID = normalizedKit.id
                    bundle.brandAudit = report
                }
                await MainActor.run {
                    guard requestGeneration == expectedGen else { return }
                    brandAudit = report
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
