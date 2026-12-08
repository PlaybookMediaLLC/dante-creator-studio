//
//  GeminiSettingsSectionIOS.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Native SwiftUI Settings section inside `IOSSettingsGroup.connections` (Phase 1):
//  - Zero-cloud-by-default opt-in toggle
//  - Dual transport: BYOK (device-only Apple Keychain) & Hosted Backend Proxy
//  - Connection test probe, model tier picker, privacy toggles, and session usage readout
//

import SwiftUI

struct GeminiSettingsSectionIOS: View {
    @Bindable var model: AppModel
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
    @State private var sessionUsage = GeminiSessionUsage()

    private var isProxyEndpointValid: Bool {
        if model.geminiProviderMode == .byok {
            return true
        }
        if case .success = GeminiProxyEndpointValidator.validate(proxyURLDraft) {
            return true
        }
        return false
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { model.geminiEnabled },
                set: { enabled in
                    model.geminiEnabled = enabled
                    if enabled {
                        model.geminiDisclosureAccepted = true
                    }
                }
            )) {
                Label("Enable Gemini AI Studio", systemImage: "sparkles")
            }
            .tint(Color.accentColor)
            .accessibilityIdentifier("iosSettingsGeminiEnabledToggle")

            if model.geminiEnabled {
                Picker("Provider Mode", selection: $model.geminiProviderMode) {
                    ForEach(GeminiProviderMode.allCases) { mode in
                        Text(mode.shortLabel).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("iosSettingsGeminiProviderPicker")

                if model.geminiProviderMode == .hostedProxy {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField(
                            GeminiProxyEndpointValidator.defaultHostedProxyBaseURL,
                            text: $proxyURLDraft
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.footnote.monospaced())
                        .onChange(of: proxyURLDraft) { _, updated in
                            model.geminiHostedProxyBaseURL = updated.trimmingCharacters(in: .whitespacesAndNewlines)
                            probeMessage = nil
                            probeQuota = nil
                        }

                        if case .failure(let error) = GeminiProxyEndpointValidator.validate(proxyURLDraft) {
                            Text(error.localizedDescription)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }

                credentialEditorRows
                connectionProbeRow
            }
        } header: {
            Text("Gemini AI (Opt-In)")
        } footer: {
            Text(
                model.geminiEnabled
                    ? (model.geminiProviderMode == .byok
                        ? "BYOK sends only content you explicitly submit over HTTPS directly to Google's Gemini API. Credentials stay in device-only Apple Keychain."
                        : "Hosted Proxy sends requests over HTTPS to your configured backend proxy. Live teleprompter Smart Follow stays 100% local.")
                    : "Off by default. Zero scripts, audio, or images leave this device unless you enable Gemini and run an AI action."
            )
        }
        .onAppear {
            proxyURLDraft = model.geminiHostedProxyBaseURL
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
        .onChange(of: model.geminiProviderMode) { _, _ in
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
        .onChange(of: model.geminiEnabled) { _, enabled in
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

        if model.geminiEnabled {
            Section {
                Picker("Model Tier", selection: $model.geminiModelTier) {
                    ForEach(GeminiModelTier.allCases) { tier in
                        Text(tier.label).tag(tier)
                    }
                }
                .pickerStyle(.segmented)

                let snapshot = model.geminiSettingsSnapshot
                LabeledContent("Scripts & Chapters") {
                    Text(snapshot.resolvedModelID(for: .fastStructured))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Multimodal Audits") {
                    Text(snapshot.resolvedModelID(for: .multimodalAudit))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Thumbnail Studio") {
                    Text("\(snapshot.resolvedModelID(for: .thumbnailGeneration)) (\(GeminiModelCatalog.defaultImageSize(for: model.geminiModelTier)))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                Toggle("Allow Google Search Grounding", isOn: $model.geminiAllowSearchGrounding)
                    .tint(Color.accentColor)
                Toggle("Allow Temporary Media Uploads", isOn: $model.geminiAllowMediaUpload)
                    .tint(Color.accentColor)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("This Session")
                        Text(sessionUsage.summaryLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reset Counter") {
                        usageTracker.reset()
                        sessionUsage = usageTracker.snapshot()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(sessionUsage.requestCount == 0)
                }
            } header: {
                Text("Gemini Models & Privacy")
            } footer: {
                Text(model.geminiModelTier.subtitle)
            }
        }
    }

    @ViewBuilder
    private var credentialEditorRows: some View {
        let isBYOK = model.geminiProviderMode == .byok
        let account: GeminiSecretAccount = isBYOK ? .byokAPIKey : .hostedProxyToken
        let preview = isBYOK ? storedKeyPreview : storedProxyTokenPreview

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    account.label,
                    systemImage: preview != nil ? "checkmark.shield.fill" : "key.fill"
                )
                .font(.subheadline.weight(.medium))
                .foregroundStyle(preview != nil ? Color.green : Color.primary)
                Spacer()
                if let preview {
                    Text(preview)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                SecureField(
                    isBYOK ? "Paste Google AI Studio key…" : "Paste Hosted Proxy token…",
                    text: isBYOK ? $apiKeyDraft : $proxyTokenDraft
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())

                Button("Save") {
                    saveDraftCredential(for: account)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if let credentialError {
                Text(credentialError)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let credentialSavedMessage {
                Text(credentialSavedMessage)
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            if preview != nil {
                Button(role: .destructive) {
                    removeCredential(for: account)
                } label: {
                    Label("Remove Stored Credential", systemImage: "trash")
                        .font(.caption)
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var connectionProbeRow: some View {
        let isBYOK = model.geminiProviderMode == .byok
        let hasCredential = (isBYOK ? storedKeyPreview : storedProxyTokenPreview) != nil

        VStack(alignment: .leading, spacing: 6) {
            Button {
                runConnectionProbe()
            } label: {
                HStack {
                    if isProbing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "bolt.horizontal.circle")
                    }
                    Text(isProbing ? "Testing Connection…" : "Test Gemini Connection")
                }
            }
            .disabled(isProbing || !hasCredential || !isProxyEndpointValid)
            .accessibilityIdentifier("iosSettingsGeminiProbeButton")

            if let probeMessage {
                Text(probeQuota.map { "\(probeMessage) · \($0)" } ?? probeMessage)
                    .font(.caption)
                    .foregroundStyle(probeSucceeded ? .green : .red)
            }
        }
    }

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
        let draft = account == .byokAPIKey ? apiKeyDraft : proxyTokenDraft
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
            credentialSavedMessage = "Saved securely in device-only Apple Keychain."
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
        let snapshot = model.geminiSettingsSnapshot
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
