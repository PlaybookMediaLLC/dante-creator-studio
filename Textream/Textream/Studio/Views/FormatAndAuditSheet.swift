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
        HStack(spacing: 10) {
            Image(systemName: "slider.horizontal.below.rectangle")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(palette.accentText)
                .frame(width: 30, height: 30)
                .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("Format Conversion, Copyright & Brand Audits")
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                Text("On-device Apple Vision reframe & AVFoundation export + deterministic & Gemini publishing preflight.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            }
            Spacer()
            if isBusy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(statusMessage ?? "Working…")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(palette.surface)
    }

    private var footerBar: some View {
        HStack {
            Text(snapshot.isEnabled ? "Gemini AI + Local Deterministic Checks Active" : "Local On-Device Mode (Enable Gemini AI in Settings for Multimodal Audits)")
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
            Spacer()
            Button("Close") {
                requestGeneration &+= 1
                activeTask?.cancel()
                activeTask = nil
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(palette.surface)
    }

    // MARK: - 1. Formats Tab

    private var formatsTabView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button {
                    chooseSourceVideo()
                } label: {
                    Label(
                        selectedSourceVideoURL == nil ? "Choose Source Video (.mov / .mp4)" : (selectedSourceVideoURL?.lastPathComponent ?? "Video Selected"),
                        systemImage: "film"
                    )
                }
                .buttonStyle(.bordered)

                Picker("Target Format", selection: $selectedPreset) {
                    ForEach(PlatformMediaPreset.allPresets) { preset in
                        Text("\(preset.displayName) · \(preset.resolutionLabel)").tag(preset)
                    }
                }
                .frame(width: 280)

                Spacer()
            }

            HStack(spacing: 16) {
                Toggle("Apple Vision Auto-Reframe (Keep Speaker Centered)", isOn: $enableAutoReframe)
                    .disabled(selectedPreset.isAudioOnly)
                Toggle("Trim to Platform Max Duration", isOn: $enforceDurationTrim)
                    .disabled(selectedPreset.maxDurationSeconds == nil)
            }
            .font(.caption)

            Button {
                runFormatConversion()
            } label: {
                Label("Convert & Export \(selectedPreset.displayName)", systemImage: "film.stack")
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
            .disabled(isBusy || selectedSourceVideoURL == nil)
            .accessibilityIdentifier("macFormatConvertRunButton")

            if !formatOutputs.isEmpty {
                Text("Converted Outputs (\(formatOutputs.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                ForEach(formatOutputs) { output in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(output.platformName)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                            Text("\(output.outputFilename) · \(output.width > 0 ? "\(output.width)×\(output.height)" : "Audio M4A") · \(Int(output.durationSeconds.rounded()))s\(output.autoReframed ? " · Auto-Reframed" : "")")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: output.fileSizeBytes, countStyle: .file))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(palette.textTertiary)
                    }
                    .padding(10)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
    }

    // MARK: - 2. Copyright Tab

    private var copyrightTabView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(palette.statusWarningText)
                Text(CopyrightAuditReport.mandatoryNonLegalDisclaimer)
                    .font(.caption)
                    .foregroundStyle(palette.textPrimary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.statusWarningText.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 8) {
                Text("Add Music, Stock Clip, Image, or Font to Provenance Ledger")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                HStack(spacing: 8) {
                    TextField("Asset name (e.g., Lo-Fi Beat #4)", text: $newAssetName)
                        .textFieldStyle(.roundedBorder)
                    Picker("Kind", selection: $newAssetKind) {
                        ForEach(MediaAssetKind.allCases) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    .frame(width: 150)
                    Picker("License", selection: $newAssetStatus) {
                        ForEach(AssetLicenseStatus.allCases) { status in
                            Text(status.displayName).tag(status)
                        }
                    }
                    .frame(width: 190)
                }
                HStack(spacing: 8) {
                    TextField("Provider (e.g., Epidemic Sound)", text: $newAssetProvider)
                        .textFieldStyle(.roundedBorder)
                    TextField("License ID / URL", text: $newAssetLicenseRef)
                        .textFieldStyle(.roundedBorder)
                    TextField("Attribution (if CC)", text: $newAssetAttribution)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") { addAssetToLedger() }
                        .buttonStyle(.bordered)
                        .disabled(newAssetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(10)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            if !assetLedger.isEmpty {
                ForEach(assetLedger) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(entry.assetName) (\(entry.kind.displayName))")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                            Text("\(entry.licenseStatus.displayName)\(entry.sourceProvider.isEmpty ? "" : " · \(entry.sourceProvider)")\(entry.licenseReference.isEmpty ? "" : " · Ref: \(entry.licenseReference)")")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        Button {
                            removeAssetFromLedger(entry.id)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(palette.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(8)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                }
            }

            Button {
                runCopyrightAudit()
            } label: {
                Label("Run Copyright Verification Preflight", systemImage: "checkmark.shield")
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
            .disabled(isBusy)
            .accessibilityIdentifier("macCopyrightPreflightButton")

            if let report = copyrightAudit {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Preflight Result: \(report.overallSeverity.displayLabel)")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(severityColor(report.overallSeverity))
                        Spacer()
                        Text("\(report.unverifiedAssetCount) unverified asset(s)")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                    ForEach(report.findings) { finding in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("[\(finding.severity.displayLabel.uppercased())] \(finding.category)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(severityColor(finding.severity))
                                Spacer()
                                Text(finding.isDeterministicLocal ? "Local Rule" : "Gemini Preflight")
                                    .font(.caption2)
                                    .foregroundStyle(palette.textTertiary)
                            }
                            Text(finding.summary).font(.callout).foregroundStyle(palette.textPrimary)
                            Text(finding.recommendedAction).font(.caption).foregroundStyle(palette.textSecondary)
                        }
                        .padding(10)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                    }
                }
            }
        }
    }

    // MARK: - 3. Brand Consistency Tab

    private var brandAuditTabView: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Active Channel Brand Kit")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                HStack(spacing: 8) {
                    TextField("Brand Kit Name", text: $brandKit.name)
                        .textFieldStyle(.roundedBorder)
                    TextField("Primary #HEX", text: $brandKit.primaryHex)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                    TextField("Accent #HEX", text: $brandKit.accentHex)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                    TextField("Bg #HEX", text: $brandKit.backgroundHex)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                }
                HStack(spacing: 8) {
                    TextField("Headline Font", text: $brandKit.headlineFontName)
                        .textFieldStyle(.roundedBorder)
                    TextField("Tone of Voice", text: $brandKit.toneOfVoice)
                        .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: 8) {
                    TextField("Forbidden terms (comma-separated)", text: $forbiddenTermsText)
                        .textFieldStyle(.roundedBorder)
                    TextField("Required disclaimers (comma-separated)", text: $requiredDisclaimersText)
                        .textFieldStyle(.roundedBorder)
                }
                HStack {
                    Button("Save Brand Kit") { saveBrandKit() }
                        .buttonStyle(.bordered)
                    Button {
                        runBrandAudit()
                    } label: {
                        Label("Run 4-Pillar Brand Audit", systemImage: "paintpalette")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.accent)
                    .disabled(isBusy)
                    .accessibilityIdentifier("macBrandAuditRunButton")
                    Spacer()
                }
            }
            .padding(10)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

            if let report = brandAudit {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Brand Consistency Score: \(report.scores.overallScore)/100")
                            .font(.headline)
                            .foregroundStyle(palette.textPrimary)
                        Spacer()
                        Text("Typo \(report.scores.typographyScore) · Color \(report.scores.colorHarmonyScore) · Layout \(report.scores.layoutHierarchyScore) · Identity \(report.scores.visualIdentityScore)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                    }
                    ForEach(report.findings) { finding in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("[\(finding.severity.displayLabel.uppercased())] \(finding.pillar)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(severityColor(finding.severity))
                                Spacer()
                                Text(finding.isDeterministicLocal ? "Local Rule" : "Gemini Audit")
                                    .font(.caption2)
                                    .foregroundStyle(palette.textTertiary)
                            }
                            Text(finding.summary).font(.callout).foregroundStyle(palette.textPrimary)
                            Text(finding.remediation).font(.caption).foregroundStyle(palette.textSecondary)
                        }
                        .padding(10)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
        }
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
