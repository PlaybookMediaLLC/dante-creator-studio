//
//  FormatAndAuditSheetIOS.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Native SwiftUI Phase 5 parity sheet on iOS & iPadOS:
//  - Multi-platform format presets & duration compliance checklist
//  - Copyright provenance ledger + mandatory non-legal-advice disclaimer + deterministic/AI preflight
//  - Channel Brand Kit editor + 4-pillar Brand Consistency validator
//

import SwiftUI

enum FormatAndAuditTabIOS: String, CaseIterable, Identifiable {
    case formats = "Formats"
    case copyright = "Copyright"
    case brand = "Brand"

    var id: String { rawValue }
}

struct FormatAndAuditSheetIOS: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let scriptID: UUID
    let scriptText: String
    let workingTitle: String
    let estimatedDurationSeconds: Double
    let winningThumbnailAssetID: String?
    let thumbnailStore: ScriptThumbnailStore
    let snapshot: GeminiSettingsSnapshot

    @State private var selectedTab: FormatAndAuditTabIOS = .formats
    @State private var formatOutputs: [FormatConversionOutput] = []

    @State private var assetLedger: [MediaAssetLicenseEntry] = []
    @State private var newAssetName = ""
    @State private var newAssetKind: MediaAssetKind = .music
    @State private var newAssetStatus: AssetLicenseStatus = .licensedOwned
    @State private var newAssetLicenseRef = ""
    @State private var copyrightAudit: CopyrightAuditReport?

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

    init(
        scriptID: UUID,
        scriptText: String,
        workingTitle: String,
        estimatedDurationSeconds: Double,
        winningThumbnailAssetID: String?,
        thumbnailStore: ScriptThumbnailStore,
        snapshot: GeminiSettingsSnapshot
    ) {
        self.scriptID = scriptID
        self.scriptText = scriptText
        self.workingTitle = workingTitle
        self.estimatedDurationSeconds = estimatedDurationSeconds
        self.winningThumbnailAssetID = winningThumbnailAssetID
        self.thumbnailStore = thumbnailStore
        self.snapshot = snapshot
        self.bundleStore = PublishingBundleStore(
            directoryURL: PublishingBundleStore.directoryURL(alongsideThumbnailStore: thumbnailStore)
        )
        self.brandKitStore = BrandKitStore(
            catalogFileURL: BrandKitStore.catalogURL(alongsideThumbnailStore: thumbnailStore)
        )
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Section", selection: $selectedTab) {
                    ForEach(FormatAndAuditTabIOS.allCases) { tab in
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
                        case .formats:
                            formatsSection
                        case .copyright:
                            copyrightSection
                        case .brand:
                            brandSection
                        }
                    }
                    .padding(16)
                }
            }
            .background(palette.canvasBackground.ignoresSafeArea())
            .navigationTitle("Formats & Audits")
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
        .task { await loadInitialState() }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
    }

    private var formatsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Platform Delivery Specs & Duration Compliance")
                .font(.subheadline.weight(.semibold))
            ForEach(PlatformMediaPreset.allPresets) { preset in
                let compliance = preset.validateDuration(estimatedDurationSeconds)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(preset.displayName).font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(preset.resolutionLabel)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(palette.accentText)
                    }
                    Text(compliance.warningMessage ?? "Within duration limit (\(Int(estimatedDurationSeconds.rounded()))s read)")
                        .font(.caption)
                        .foregroundStyle(compliance.withinLimit ? palette.statusSuccess : palette.statusWarningText)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
            }
            if !formatOutputs.isEmpty {
                Text("Saved Outputs (\(formatOutputs.count))").font(.caption.weight(.semibold))
                ForEach(formatOutputs) { output in
                    Text("\(output.platformName): \(output.outputFilename)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var copyrightSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(CopyrightAuditReport.mandatoryNonLegalDisclaimer)
                .font(.caption)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.statusWarningText.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 10) {
                DanteIOSInputField(
                    label: "Asset Name",
                    placeholder: "Asset name (music, stock clip, image)",
                    text: $newAssetName,
                    palette: palette
                )
                Picker("Kind", selection: $newAssetKind) {
                    ForEach(MediaAssetKind.allCases) { Text($0.displayName).tag($0) }
                }
                Picker("License", selection: $newAssetStatus) {
                    ForEach(AssetLicenseStatus.allCases) { Text($0.displayName).tag($0) }
                }
                DanteIOSInputField(
                    label: "License Reference",
                    placeholder: "License ID / Receipt Reference",
                    text: $newAssetLicenseRef,
                    isMonospaced: true,
                    palette: palette
                )
                DanteIOSButton(
                    "Add to Provenance Ledger",
                    icon: "plus",
                    style: .secondary,
                    fullWidth: true,
                    isDisabled: newAssetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    palette: palette
                ) {
                    addAsset()
                }
            }
            .padding(12)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

            ForEach(assetLedger) { entry in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.assetName).font(.caption.weight(.semibold))
                        Text("\(entry.kind.displayName) · \(entry.licenseStatus.displayName)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        assetLedger.removeAll { $0.id == entry.id }
                        persistLedger()
                    } label: {
                        Image(systemName: "trash")
                    }
                }
                .padding(10)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
            }

            DanteIOSButton(
                "Run Copyright Preflight",
                icon: "checkmark.shield",
                style: .primary,
                fullWidth: true,
                isDisabled: isBusy,
                palette: palette
            ) {
                runCopyrightAudit()
            }
            .accessibilityIdentifier("iosCopyrightPreflightButton")

            if let report = copyrightAudit {
                DanteIOSStatusPill(
                    label: "Result: \(report.overallSeverity.displayLabel) · \(report.unverifiedAssetCount) unverified",
                    color: report.overallSeverity == .pass ? palette.statusSuccess : (report.overallSeverity == .warning ? palette.statusWarningText : palette.statusDanger)
                )
                ForEach(report.findings) { f in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("[\(f.severity.displayLabel.uppercased())] \(f.category)")
                            .font(.caption.weight(.bold))
                        Text(f.summary).font(.caption)
                        Text(f.recommendedAction).font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                }
            }
        }
    }

    private var brandSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                DanteIOSInputField(
                    label: "Brand Kit Name",
                    placeholder: "Brand Kit Name",
                    text: $brandKit.name,
                    palette: palette
                )
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        brandHexField(
                            label: "Primary",
                            accessibilityLabel: "Primary color hex",
                            placeholder: "#FFFFFF",
                            text: $brandKit.primaryHex
                        )
                        .frame(minWidth: 116)
                        brandHexField(
                            label: "Accent",
                            accessibilityLabel: "Accent color hex",
                            placeholder: "#38BDF8",
                            text: $brandKit.accentHex
                        )
                        .frame(minWidth: 116)
                        brandHexField(
                            label: "Background",
                            accessibilityLabel: "Background color hex",
                            placeholder: "#0B1120",
                            text: $brandKit.backgroundHex
                        )
                        .frame(minWidth: 116)
                    }

                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            brandHexField(
                                label: "Primary",
                                accessibilityLabel: "Primary color hex",
                                placeholder: "#FFFFFF",
                                text: $brandKit.primaryHex
                            )
                            brandHexField(
                                label: "Accent",
                                accessibilityLabel: "Accent color hex",
                                placeholder: "#38BDF8",
                                text: $brandKit.accentHex
                            )
                        }
                        brandHexField(
                            label: "Background",
                            accessibilityLabel: "Background color hex",
                            placeholder: "#0B1120",
                            text: $brandKit.backgroundHex
                        )
                    }
                }
                DanteIOSInputField(
                    label: "Forbidden Terms",
                    placeholder: "Comma-separated",
                    text: $forbiddenTermsText,
                    palette: palette
                )
                DanteIOSInputField(
                    label: "Required Disclaimers",
                    placeholder: "Comma-separated",
                    text: $requiredDisclaimersText,
                    palette: palette
                )
            }
            .padding(12)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

            HStack(spacing: 10) {
                DanteIOSButton("Save Kit", icon: "square.and.arrow.down", style: .secondary, isDisabled: isBusy, palette: palette) {
                    saveBrandKit()
                }

                DanteIOSButton(
                    "Run 4-Pillar Brand Audit",
                    icon: "paintpalette",
                    style: .primary,
                    fullWidth: true,
                    isDisabled: isBusy,
                    palette: palette
                ) {
                    runBrandAudit()
                }
                .accessibilityIdentifier("iosBrandAuditRunButton")
            }

            if let report = brandAudit {
                Text("Brand Score: \(report.scores.overallScore)/100")
                    .font(.headline)
                ForEach(report.findings) { f in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("[\(f.severity.displayLabel.uppercased())] \(f.pillar)").font(.caption.weight(.bold))
                        Text(f.summary).font(.caption)
                        Text(f.remediation).font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }

    private func brandHexField(
        label: String,
        accessibilityLabel: String,
        placeholder: String,
        text: Binding<String>
    ) -> some View {
        DanteIOSInputField(
            label: label,
            placeholder: placeholder,
            text: text,
            colorSwatchHex: text.wrappedValue,
            isMonospaced: true,
            accessibilityLabel: accessibilityLabel,
            palette: palette
        )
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

    private func addAsset() {
        let entry = MediaAssetLicenseEntry(
            assetName: newAssetName,
            kind: newAssetKind,
            licenseStatus: newAssetStatus,
            licenseReference: newAssetLicenseRef
        )
        guard !entry.assetName.isEmpty else { return }
        assetLedger.insert(entry, at: 0)
        newAssetName = ""
        newAssetLicenseRef = ""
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

    private func runCopyrightAudit() {
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Running copyright preflight…"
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

    private func runBrandAudit() {
        let normalizedKit = buildNormalizedBrandKit()
        brandKit = normalizedKit
        requestGeneration &+= 1
        let expectedGen = requestGeneration
        activeTask?.cancel()
        isBusy = true
        statusMessage = "Running brand audit…"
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
