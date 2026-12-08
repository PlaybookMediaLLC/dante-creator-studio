//
//  GeminiSettingsView.swift
//  Dante for Creators
//
//  macOS Settings → Connections → Gemini AI page (Phase 1).
//  - Zero-cloud-by-default opt-in toggle
//  - Dual transport: BYOK (Google AI Studio key in device-only Apple Keychain)
//    and Hosted Backend Proxy (authenticated HTTPS proxy with Bearer token in Keychain)
//  - Model tier routing readout, privacy/disclosure controls, and session usage meter
//  - Strictly ≤ 1,000 lines under `Textream/Textream/Studio/` guardrail
//

import SwiftUI

struct GeminiSettingsView: View {
    @Bindable var settings: NotchSettings
    let palette: DantePalette
    var credentialStore: any GeminiCredentialStoring = GeminiKeychainStore.shared
    var usageTracker: GeminiSessionUsageTracker = .shared

    @State private var apiKeyDraft = ""
    @State private var proxyTokenDraft = ""
    @State private var proxyURLDraft = ""
    @State private var storedKeyPreview: String?
    @State private var storedProxyTokenPreview: String?
    @State private var credentialError: String?
    @State private var credentialSavedMessage: String?

    @State private var isProbing = false
    @State private var probeSucceeded = false
    @State private var probeMessage: String?
    @State private var probeQuota: String?
    @State private var probeTask: Task<Void, Never>?
    @State private var sessionUsage: GeminiSessionUsage = GeminiSessionUsage()

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.geminiAI.label,
                subtitle: SettingsTab.geminiAI.subtitle,
                palette: palette
            )

            enableSection

            if settings.geminiEnabled {
                providerModeSection
                credentialsSection
                modelRoutingSection
                privacyAndUsageSection
            }
        }
        .onAppear {
            proxyURLDraft = settings.geminiHostedProxyBaseURL
            refreshCredentialPreviews()
            sessionUsage = usageTracker.snapshot()
        }
        .onDisappear {
            probeTask?.cancel()
            probeTask = nil
            isProbing = false
            apiKeyDraft = ""
            proxyTokenDraft = ""
        }
        .onChange(of: settings.geminiProviderMode) { _, _ in
            probeTask?.cancel()
            probeTask = nil
            isProbing = false
            probeMessage = nil
            probeQuota = nil
            credentialError = nil
            credentialSavedMessage = nil
            apiKeyDraft = ""
            proxyTokenDraft = ""
        }
        .onChange(of: settings.geminiEnabled) { _, enabled in
            if !enabled {
                probeTask?.cancel()
                probeTask = nil
                isProbing = false
                probeMessage = nil
                probeQuota = nil
                apiKeyDraft = ""
                proxyTokenDraft = ""
            }
        }
    }

    // MARK: - Enable & Disclosure Section

    private var enableSection: some View {
        SettingsSection(title: "Cloud AI (Opt-In)", palette: palette) {
            SettingsRow(
                title: "Enable Gemini AI Studio",
                subtitle: "Off by default. Zero scripts, audio, or images leave this Mac unless you enable Gemini and explicitly trigger an AI action.",
                icon: "sparkles",
                iconColor: settings.geminiEnabled ? palette.accentText : palette.textSecondary,
                palette: palette
            ) {
                Toggle("", isOn: Binding(
                    get: { settings.geminiEnabled },
                    set: { enabled in
                        settings.geminiEnabled = enabled
                        if enabled {
                            settings.geminiDisclosureAccepted = true
                        }
                    }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityLabel("Enable Gemini AI Studio")
                .accessibilityIdentifier("macSettingsGeminiEnabledToggle")
            }

            if settings.geminiEnabled {
                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Privacy notice",
                    subtitle: settings.geminiProviderMode == .byok
                        ? "In BYOK mode, only the content you explicitly submit is sent over HTTPS directly to Google's Gemini API (generativelanguage.googleapis.com). Live teleprompter Smart Follow stays 100% local."
                        : "In Hosted Proxy mode, requests are sent over HTTPS to your configured backend proxy for server-side Gemini processing. Live teleprompter Smart Follow stays 100% local.",
                    icon: "lock.shield",
                    iconColor: palette.accentText,
                    palette: palette
                ) {
                    SettingsStatusPill(
                        label: settings.geminiProviderMode.shortLabel,
                        color: palette.accentText,
                        palette: palette
                    )
                }
            }
        }
    }

    // MARK: - Dual Provider Mode Section

    private var providerModeSection: some View {
        SettingsSection(title: "Connection mode", palette: palette) {
            SettingsRow(
                title: "Provider transport",
                subtitle: settings.geminiProviderMode.description,
                icon: settings.geminiProviderMode == .byok ? "key.fill" : "server.rack",
                palette: palette
            ) {
                SettingsSegmentedPill(
                    options: GeminiProviderMode.allCases,
                    selection: $settings.geminiProviderMode,
                    palette: palette,
                    labelForOption: \.shortLabel
                )
            }

            if settings.geminiProviderMode == .hostedProxy {
                let validation = GeminiProxyEndpointValidator.validate(proxyURLDraft)
                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Hosted backend proxy URL",
                    subtitle: {
                        if case .failure(let error) = validation {
                            return error.localizedDescription
                        }
                        return "HTTPS endpoint for your hosted Dante AI backend (e.g. \(GeminiProxyEndpointValidator.defaultHostedProxyBaseURL)). HTTP and redirects are blocked."
                    }(),
                    palette: palette
                ) {
                    DanteStudioInputField(
                        placeholder: GeminiProxyEndpointValidator.defaultHostedProxyBaseURL,
                        text: $proxyURLDraft,
                        icon: "globe",
                        isMonospaced: true,
                        accessibilityLabel: "Hosted backend proxy URL",
                        palette: palette
                    )
                    .frame(width: 260)
                    .onChange(of: proxyURLDraft) { _, updated in
                        settings.geminiHostedProxyBaseURL = updated.trimmingCharacters(in: .whitespacesAndNewlines)
                        probeMessage = nil
                        probeQuota = nil
                    }
                }
            }
        }
    }

    // MARK: - Keychain Credentials & Connection Check

    private var isProxyEndpointValid: Bool {
        if settings.geminiProviderMode == .byok {
            return true
        }
        if case .success = GeminiProxyEndpointValidator.validate(proxyURLDraft) {
            return true
        }
        return false
    }

    private var credentialsSection: some View {
        let isBYOK = settings.geminiProviderMode == .byok
        let activeAccount: GeminiSecretAccount = isBYOK ? .byokAPIKey : .hostedProxyToken
        let preview = isBYOK ? storedKeyPreview : storedProxyTokenPreview

        return SettingsSection(title: "Credentials (Device-Only Apple Keychain)", palette: palette) {
            SettingsRow(
                title: activeAccount.label,
                subtitle: {
                    if let credentialError {
                        return credentialError
                    }
                    if let credentialSavedMessage {
                        return credentialSavedMessage
                    }
                    if let preview {
                        return "Stored securely in device-only Apple Keychain (\(preview)). Never saved to UserDefaults, CloudKit, or exports."
                    }
                    return isBYOK
                        ? "Paste a Google AI Studio API key. Stored exclusively in device-only Keychain and sent via x-goog-api-key header."
                        : "Paste your Hosted Backend Proxy bearer token. Stored exclusively in device-only Keychain."
                }(),
                icon: preview != nil ? "checkmark.shield.fill" : "key",
                iconColor: credentialError != nil
                    ? palette.statusDanger
                    : (preview != nil ? palette.statusSuccess : palette.textSecondary),
                palette: palette
            ) {
                HStack(spacing: 8) {
                    DanteStudioInputField(
                        placeholder: isBYOK ? "AIza…" : "Bearer token…",
                        text: isBYOK ? $apiKeyDraft : $proxyTokenDraft,
                        isMonospaced: true,
                        isSecure: true,
                        accessibilityLabel: activeAccount.label,
                        palette: palette
                    )
                    .frame(width: 180)

                    DanteStudioButton(
                        "Save",
                        icon: "lock.fill",
                        style: .primary,
                        compact: true,
                        palette: palette
                    ) {
                        saveDraftCredential(for: activeAccount)
                    }

                    if preview != nil {
                        DanteStudioButton(
                            "Remove",
                            style: .danger,
                            compact: true,
                            palette: palette
                        ) {
                            removeCredential(for: activeAccount)
                        }
                        .accessibilityLabel("Remove \(activeAccount.label)")
                    }
                }
            }

            SettingsRowDivider(palette: palette)

            SettingsRow(
                title: "Connection test",
                subtitle: {
                    if let probeMessage {
                        if let probeQuota {
                            return "\(probeMessage) · \(probeQuota)"
                        }
                        return probeMessage
                    }
                    return isBYOK
                        ? "Run a lightweight zero-token metadata check against Google Gemini API."
                        : "Verify your Hosted Backend Proxy health, authentication, and remaining credits."
                }(),
                icon: probeMessage == nil
                    ? "network"
                    : (probeSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"),
                iconColor: probeMessage == nil
                    ? palette.textSecondary
                    : (probeSucceeded ? palette.statusSuccess : palette.statusDanger),
                palette: palette
            ) {
                SettingsActionButton(
                    isProbing ? "Testing…" : "Test Connection",
                    icon: "bolt.horizontal",
                    isDisabled: isProbing || preview == nil || !isProxyEndpointValid,
                    palette: palette
                ) {
                    runConnectionProbe()
                }
            }
        }
    }

    // MARK: - Model Routing Section

    private var modelRoutingSection: some View {
        let snapshot = settings.geminiSettingsSnapshot
        return SettingsSection(title: "Model routing", palette: palette) {
            SettingsRow(
                title: "Quality tier",
                subtitle: settings.geminiModelTier.subtitle,
                icon: "slider.horizontal.3",
                palette: palette
            ) {
                SettingsSegmentedPill(
                    options: GeminiModelTier.allCases,
                    selection: $settings.geminiModelTier,
                    palette: palette,
                    labelForOption: \.label
                )
            }

            SettingsRowDivider(palette: palette)

            SettingsRow(
                title: "Active model assignments",
                subtitle: "Scripts & Chapters: \(snapshot.resolvedModelID(for: .fastStructured)) · Multimodal Audits: \(snapshot.resolvedModelID(for: .multimodalAudit)) · Thumbnail Studio: \(snapshot.resolvedModelID(for: .thumbnailGeneration)) (\(GeminiModelCatalog.defaultImageSize(for: settings.geminiModelTier)))",
                icon: "cpu",
                palette: palette
            ) {
                SettingsStatusPill(
                    label: settings.geminiModelTier.label,
                    color: palette.accentText,
                    palette: palette
                )
            }
        }
    }

    // MARK: - Privacy Controls & Usage Section

    private var privacyAndUsageSection: some View {
        SettingsSection(title: "Privacy & session usage", palette: palette) {
            SettingsRow(
                title: "Allow Google Search source grounding",
                subtitle: "Optional: allow Description Generator to suggest reference links via Google Search. Suggested URLs remain badged Unverified until you approve them.",
                icon: "magnifyingglass.circle",
                palette: palette
            ) {
                Toggle("", isOn: $settings.geminiAllowSearchGrounding)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel("Allow Google Search source grounding")
            }

            SettingsRowDivider(palette: palette)

            SettingsRow(
                title: "Allow temporary audio/video uploads for audits",
                subtitle: "Required only for multimodal Copyright & Brand audits on recorded takes. Uploaded previews are deleted immediately after analysis.",
                icon: "arrow.up.doc",
                palette: palette
            ) {
                Toggle("", isOn: $settings.geminiAllowMediaUpload)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel("Allow temporary audio and video uploads for audits")
            }

            SettingsRowDivider(palette: palette)

            SettingsRow(
                title: "This session",
                subtitle: sessionUsage.summaryLabel,
                icon: "chart.bar",
                palette: palette
            ) {
                Button("Reset Counter") {
                    usageTracker.reset()
                    sessionUsage = usageTracker.snapshot()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(sessionUsage.requestCount == 0)
            }
        }
    }

    // MARK: - Actions

    private func refreshCredentialPreviews() {
        if let key = try? credentialStore.load(for: .byokAPIKey) {
            storedKeyPreview = GeminiSecretRedactor.maskedPreview(for: key)
        } else {
            storedKeyPreview = nil
        }
        if let token = try? credentialStore.load(for: .hostedProxyToken) {
            storedProxyTokenPreview = GeminiSecretRedactor.maskedPreview(for: token)
        } else {
            storedProxyTokenPreview = nil
        }
    }

    private func saveDraftCredential(for account: GeminiSecretAccount) {
        let draft = (account == .byokAPIKey ? apiKeyDraft : proxyTokenDraft)
        credentialError = nil
        credentialSavedMessage = nil
        do {
            try credentialStore.save(draft, for: account)
            if account == .byokAPIKey {
                apiKeyDraft = ""
            } else {
                proxyTokenDraft = ""
            }
            refreshCredentialPreviews()
            credentialSavedMessage = "Saved to device-only Apple Keychain."
            probeMessage = nil
            probeQuota = nil
        } catch {
            credentialError = error.localizedDescription
        }
    }

    private func removeCredential(for account: GeminiSecretAccount) {
        credentialError = nil
        credentialSavedMessage = nil
        do {
            try credentialStore.delete(for: account)
            refreshCredentialPreviews()
            probeMessage = nil
            probeQuota = nil
        } catch {
            credentialError = error.localizedDescription
        }
    }

    private func runConnectionProbe() {
        guard !isProbing, isProxyEndpointValid else { return }
        probeTask?.cancel()
        isProbing = true
        probeMessage = nil
        probeQuota = nil
        let snapshot = settings.geminiSettingsSnapshot
        let store = credentialStore
        let tracker = usageTracker
        probeTask = Task {
            let client = GeminiAPIClient(credentialStore: store, usageTracker: tracker)
            do {
                let result = try await client.probeConnection(snapshot: snapshot)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    probeSucceeded = result.reachable
                    probeMessage = result.summary
                    probeQuota = result.quotaSummary
                    sessionUsage = tracker.snapshot()
                    isProbing = false
                    probeTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    isProbing = false
                    probeTask = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    probeSucceeded = false
                    probeMessage = error.localizedDescription
                    probeQuota = nil
                    isProbing = false
                    probeTask = nil
                }
            }
        }
    }
}
