//
//  StudioRemoteView.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Native Studio Remote companion sheet for browsing and launching macOS Dante
//  scripts, controlling live teleprompter sessions, and syncing scripts over
//  local Wi-Fi Bonjour.
//

import Foundation
import SwiftUI
import UIKit

enum StudioRemoteTab: String, CaseIterable, Identifiable {
    case controls
    case scripts

    var id: String { rawValue }

    var label: String {
        switch self {
        case .controls: return "Controls"
        case .scripts:  return "Scripts"
        }
    }
}

struct StudioRemoteView: View {
    private enum FocusField: Hashable {
        case pin
        case manualHost
        case manualPort
        case scriptSearch
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase

    @Bindable var model: AppModel
    @State private var selectedTab: StudioRemoteTab
    @State private var pairingPIN: String = ""
    @State private var manualHost: String = ""
    @State private var manualPort: String = "7576"
    @State private var showManualEntry: Bool = false
    @State private var scriptSearchQuery: String = ""
    @State private var startingScriptID: UUID?
    @State private var idleTimerOwner = UUID()
    @FocusState private var focusedField: FocusField?

    let previewHostName: String?
    let previewState: StudioRemoteState?
    let previewScripts: [StudioRemoteScriptSummary]?
    let previewLANSyncEnabled: Bool?

    init(
        model: AppModel,
        previewHostName: String? = nil,
        previewState: StudioRemoteState? = nil,
        previewScripts: [StudioRemoteScriptSummary]? = nil,
        previewInitialTab: StudioRemoteTab = .controls,
        previewLANSyncEnabled: Bool? = nil
    ) {
        self.model = model
        self.previewHostName = previewHostName
        self.previewState = previewState
        self.previewScripts = previewScripts
        self.previewLANSyncEnabled = previewLANSyncEnabled
        _selectedTab = State(initialValue: previewInitialTab)
    }

    private var client: StudioRemoteClient {
        model.studioRemoteClient
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var isPreviewMode: Bool {
        previewHostName != nil
    }

    private var effectiveConnected: Bool {
        isPreviewMode || client.isAuthenticated
    }

    private var effectiveConnectionLabel: String {
        if let previewHostName {
            return "Connected to \(previewHostName)"
        }
        if case .failed = client.connectionState {
            return "Connection Error"
        }
        return client.connectionState.label
    }

    private var effectiveRemoteState: StudioRemoteState? {
        isPreviewMode ? previewState : client.remoteState
    }

    private var effectiveScripts: [StudioRemoteScriptSummary] {
        isPreviewMode ? (previewScripts ?? []) : client.remoteScripts
    }

    private var effectiveActiveScriptID: UUID? {
        if isPreviewMode {
            return previewState?.activeScriptID
        }
        return client.remoteActiveScriptID ?? client.remoteState?.activeScriptID
    }

    private var effectiveServerSupportsLANSync: Bool {
        if isPreviewMode {
            return previewLANSyncEnabled ?? false
        }
        return client.serverSupportsLANSync
    }

    private var effectiveLANSyncEnabledOnDevice: Bool {
        if isPreviewMode {
            return previewLANSyncEnabled ?? true
        }
        return model.lanSyncEnabled
    }

    private var trimmedPIN: String {
        pairingPIN.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredRemoteScripts: [StudioRemoteScriptSummary] {
        let query = scriptSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return effectiveScripts }
        return effectiveScripts.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.previewSnippet.localizedCaseInsensitiveContains(query)
        }
    }

    private var activeErrorMessage: String? {
        if let cmdErr = client.lastCommandError, !cmdErr.isEmpty {
            return cmdErr
        }
        if case .failed(let msg) = client.connectionState, !msg.isEmpty {
            return msg
        }
        if client.isLocalNetworkDenied {
            return "Local Network access is disabled. Allow Dante in iOS Settings → Privacy & Security → Local Network."
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    statusBanner

                    if let errorMessage = activeErrorMessage, !isPreviewMode {
                        studioRemoteErrorBanner(message: errorMessage)
                    }

                    if effectiveConnected {
                        Picker("Studio Remote Section", selection: $selectedTab) {
                            ForEach(StudioRemoteTab.allCases) { tab in
                                Text(tab.label).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("studioRemoteTabPicker")

                        if selectedTab == .controls {
                            if horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize {
                                HStack(alignment: .top, spacing: 16) {
                                    telemetryCard
                                        .frame(maxWidth: .infinity)
                                    transportDeck
                                        .frame(maxWidth: .infinity)
                                }
                            } else {
                                telemetryCard
                                transportDeck
                            }
                        } else {
                            scriptsBrowserSection
                        }
                    } else {
                        if client.canReconnect {
                            reconnectCard
                        }
                        pairingCard
                        discoveryCard
                        manualConnectionCard
                    }
                }
                .padding(18)
                .frame(maxWidth: horizontalSizeClass == .regular ? 880 : .infinity)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(palette.canvasBackground.ignoresSafeArea())
            .navigationTitle("Studio Remote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        focusedField = nil
                        dismiss()
                    }
                }
                if effectiveConnected && !isPreviewMode {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Disconnect") {
                            focusedField = nil
                            client.disconnect(clearReconnectTarget: true)
                            client.startDiscovery()
                        }
                        .foregroundStyle(palette.statusDanger)
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        focusedField = nil
                    }
                }
            }
        }
        .onAppear {
            updateIdleTimer()
            guard !isPreviewMode else { return }
            if client.isAuthenticated {
                client.requestScriptList()
            } else {
                client.startDiscovery()
            }
        }
        .onChange(of: effectiveConnected) { _, connected in
            updateIdleTimer()
            if connected {
                focusedField = nil
            }
        }
        .onChange(of: scenePhase) { _, _ in
            updateIdleTimer()
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .scripts && client.isAuthenticated && !isPreviewMode {
                client.requestScriptList()
            }
        }
        .onDisappear {
            PromptSessionIdleTimerCoordinator.shared.release(owner: idleTimerOwner)
            if !isPreviewMode {
                client.stopDiscovery()
            }
        }
    }

    private func updateIdleTimer() {
        PromptSessionIdleTimerCoordinator.shared.update(
            isActive: effectiveConnected && !isPreviewMode && scenePhase == .active,
            owner: idleTimerOwner
        )
    }

    // MARK: - Status & Error Banners

    private var statusBanner: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)
            Text(effectiveConnectionLabel)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(2)
            Spacer()
            if (client.isSearching && !effectiveConnected) || client.connectionState.isBusy {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("studioRemoteStatusBanner")
    }

    private var statusDotColor: Color {
        if effectiveConnected { return palette.statusSuccess }
        if client.connectionState.isBusy { return palette.statusWarning }
        if case .failed = client.connectionState { return palette.statusDanger }
        return palette.textTertiary
    }

    private func studioRemoteErrorBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.statusDanger)
                .padding(.top, 2)
                .accessibilityHidden(true)

            Text(message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if client.lastCommandError != nil {
                Button {
                    client.clearCommandError()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }
        }
        .padding(12)
        .background(palette.statusDanger.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.statusDanger.opacity(0.45), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("studioRemoteErrorBanner")
    }

    // MARK: - Pairing & Discovery

    private var reconnectCard: some View {
        let hostHeader = HStack(spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.title3.weight(.semibold))
                .foregroundStyle(palette.accentText)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Previous Mac")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                Text(client.lastConnectedHostName ?? "Mac")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            }
        }

        let reconnectButton = Button {
            focusedField = nil
            client.reconnect()
        } label: {
            Text("Reconnect")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, minHeight: 44)
                .background(palette.accent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("studioRemoteReconnectButton")

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) {
                    hostHeader
                    reconnectButton
                }
            } else {
                HStack(spacing: 12) {
                    hostHeader
                    Spacer()
                    reconnectButton
                }
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.accent.opacity(0.35), lineWidth: 1)
        )
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("PAIRING PIN")
                .font(.caption.weight(.bold))
                .foregroundStyle(palette.textTertiary)

            TextField("6-digit PIN from Mac Settings → General or Director", text: $pairingPIN)
                .keyboardType(.numberPad)
                .focused($focusedField, equals: .pin)
                .font(.system(.title3, design: .monospaced).weight(.semibold))
                .padding(12)
                .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .accessibilityIdentifier("studioRemotePINField")

            Label("Use on a trusted local Wi-Fi network (unencrypted LAN ws://).", systemImage: "lock.open.trianglebadge.exclamationmark")
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var discoveryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("NEARBY MACS")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.textTertiary)
                Spacer()
                Button {
                    client.startDiscovery()
                } label: {
                    Text("Refresh")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accentText)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("studioRemoteRefreshDiscoveryButton")
            }

            if client.discoveredHosts.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Searching for Dante on your Wi-Fi…")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                    Text("Turn on Local Wi-Fi Script Sync (Settings → General) or Director Mode (Settings → Director) on your Mac.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 6)
            } else {
                ForEach(client.discoveredHosts) { host in
                    Button {
                        focusedField = nil
                        client.connect(to: host, pairingPIN: pairingPIN)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "laptopcomputer")
                                .font(.title3)
                                .foregroundStyle(palette.accentText)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(host.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)
                                    if host.lanSyncEnabled {
                                        Text("Wi-Fi Sync")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(palette.statusSuccess)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(palette.statusSuccess.opacity(0.14), in: Capsule())
                                    }
                                }
                                Text(trimmedPIN.isEmpty ? "Enter the 6-digit PIN above to connect" : "Tap to connect")
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textTertiary)
                                .accessibilityHidden(true)
                        }
                        .padding(12)
                        .frame(minHeight: 54)
                        .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(trimmedPIN.isEmpty || client.connectionState.isBusy)
                    .opacity(trimmedPIN.isEmpty ? 0.55 : 1)
                }
            }
        }
        .padding(16)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var manualConnectionCard: some View {
        let canConnectManual = !manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !trimmedPIN.isEmpty
            && !client.connectionState.isBusy

        let hostField = TextField("Mac IP (e.g. 192.168.1.24)", text: $manualHost)
            .focused($focusedField, equals: .manualHost)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(10)
            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

        let portField = TextField("WS Port", text: $manualPort)
            .focused($focusedField, equals: .manualPort)
            .keyboardType(.numberPad)
            .frame(minWidth: 82, maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 104)
            .padding(10)
            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityLabel("WebSocket port")

        return DisclosureGroup("Connect by IP Address", isExpanded: $showManualEntry) {
            VStack(spacing: 10) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 8) {
                        hostField
                        portField
                    }
                } else {
                    HStack(spacing: 8) {
                        hostField
                        portField
                    }
                }
                Button {
                    focusedField = nil
                    let port = UInt16(manualPort) ?? 7576
                    client.connectManual(host: manualHost, port: port, pairingPIN: pairingPIN)
                } label: {
                    Text("Connect")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(palette.accent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!canConnectManual)
                .opacity(canConnectManual ? 1 : 0.45)
                .accessibilityIdentifier("studioRemoteManualConnectButton")
            }
            .padding(.top, 10)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(palette.textPrimary)
        .padding(16)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    // MARK: - Controls Tab

    private var telemetryCard: some View {
        let state = effectiveRemoteState
        let progress = state?.progress ?? 0
        let wpm = state?.currentWPM ?? 0
        let elapsed = state?.elapsedSeconds ?? 0
        let retakes = state?.retakeCount ?? 0
        let preRollRemaining = state?.preRollRemaining ?? 0
        let isPreRollActive = preRollRemaining > 0
        let isTalkingPoints = state?.displayMode == PrompterDisplayMode.talkingPoints.rawValue
        let statusLabel: String
        let statusColor: Color
        if isPreRollActive {
            statusLabel = "Starting in \(preRollRemaining)…"
            statusColor = palette.accentText
        } else if state?.isDone == true {
            statusLabel = "Take Finished"
            statusColor = palette.textSecondary
        } else if state?.isActive == true {
            statusLabel = state?.isListening == true ? "Live & Following" : "Paused"
            statusColor = state?.isListening == true ? palette.statusSuccess : palette.textSecondary
        } else {
            statusLabel = "Standing By"
            statusColor = palette.textSecondary
        }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(state?.scriptTitle ?? "Mac Teleprompter")
                        .font(.headline)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(2)
                    Text(statusLabel)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(statusColor)
                }
                Spacer()
                Text("\(Int(progress * 100))%")
                    .font(.title3.monospacedDigit().weight(.bold))
                    .foregroundStyle(palette.accentText)
            }

            if isTalkingPoints, let cardTitle = state?.cardTitle, !cardTitle.isEmpty {
                let remaining = state?.cardRemainingSeconds ?? 0
                let target = max(1, state?.cardTargetSeconds ?? 20)
                let timerState = TalkingPointsTimerState(
                    targetDurationSeconds: target,
                    elapsedSeconds: max(0, target - remaining)
                )
                let timerColor: Color = switch timerState.urgency {
                case .normal:   palette.accentText
                case .warning:  palette.statusWarning
                case .overtime: palette.statusDanger
                }
                let cardLabel = HStack(spacing: 6) {
                    Image(systemName: "rectangle.stack")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accentText)
                    Text(cardTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(2)
                }
                let timerBadge = HStack(spacing: 4) {
                    if timerState.urgency == .overtime {
                        Image(systemName: "clock.badge.exclamationmark.fill")
                            .font(.caption2.weight(.bold))
                    } else if timerState.urgency == .warning {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2.weight(.bold))
                    }
                    Text(timerState.formattedDisplay)
                        .font(.caption.weight(.bold).monospacedDigit())
                }
                .foregroundStyle(timerColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(timerColor.opacity(0.16), in: Capsule())
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Card timer")
                .accessibilityValue(timerState.accessibilityValue)

                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 6) {
                            cardLabel
                            timerBadge
                        }
                    } else {
                        HStack(spacing: 8) {
                            cardLabel
                            Spacer(minLength: 6)
                            timerBadge
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            ProgressView(value: progress)
                .tint(palette.accent)
                .accessibilityLabel(isTalkingPoints ? "Deck progress" : "Script progress")
                .accessibilityValue("\(Int(progress * 100)) percent")

            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 8) {
                    telemetryMetric(title: "PACE", value: wpm > 0 ? "\(wpm) WPM" : "-- WPM")
                    telemetryMetric(title: "ELAPSED", value: String(format: "%d:%02d", elapsed / 60, elapsed % 60))
                    telemetryMetric(title: "RETAKES", value: "\(retakes)")
                }
            } else {
                HStack(spacing: 10) {
                    telemetryMetric(title: "PACE", value: wpm > 0 ? "\(wpm) WPM" : "-- WPM")
                    telemetryMetric(title: "ELAPSED", value: String(format: "%d:%02d", elapsed / 60, elapsed % 60))
                    telemetryMetric(title: "RETAKES", value: "\(retakes)")
                }
            }
        }
        .padding(16)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func telemetryMetric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.bold))
                .foregroundStyle(palette.textTertiary)
            Text(value)
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(palette.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var transportDeck: some View {
        let state = effectiveRemoteState
        let preRollRemaining = state?.preRollRemaining ?? 0
        let isPreRollActive = preRollRemaining > 0
        let isActive = state?.isActive ?? false
        let isDone = state?.isDone ?? false
        let isListening = state?.isListening ?? false
        let isTalkingPoints = state?.displayMode == PrompterDisplayMode.talkingPoints.rawValue
        let itemIndex = isTalkingPoints ? ((state?.cardIndex ?? 0) + 1) : ((state?.pageIndex ?? 0) + 1)
        let itemCount = isTalkingPoints ? max(1, state?.cardCount ?? 1) : max(1, state?.pageCount ?? 1)
        let speed = state?.scrollSpeed ?? 3.0

        let rewindButton = remoteButton(
            title: isTalkingPoints ? "Restart Card" : "Rewind Sentence",
            icon: "arrow.uturn.backward",
            isDisabled: isPreRollActive,
            accessibilityIdentifier: "studioRemoteRewindSentenceButton"
        ) {
            triggerHaptic(.light)
            guard !isPreviewMode else { return }
            client.rewindSentence()
        }

        let markerButton = remoteButton(
            title: "Drop Marker",
            icon: "flag.fill",
            isDisabled: isPreRollActive,
            accessibilityIdentifier: "studioRemoteDropMarkerButton"
        ) {
            triggerHaptic(.light)
            guard !isPreviewMode else { return }
            client.dropMarker()
        }

        let prevPageButton = remoteButton(
            title: isTalkingPoints ? "Prev Card" : "Prev Page",
            icon: "backward.end.fill",
            isDisabled: isPreRollActive,
            accessibilityLabel: isTalkingPoints ? "Previous Card" : "Previous Page",
            accessibilityIdentifier: "studioRemotePrevPageButton"
        ) {
            triggerHaptic(.light)
            guard !isPreviewMode else { return }
            client.previousPage()
        }

        let pageReadout = VStack(spacing: 2) {
            Text(isTalkingPoints ? "CARD" : "PAGE")
                .font(.caption2.weight(.bold))
                .foregroundStyle(palette.textTertiary)
            Text("\(itemIndex) / \(itemCount)")
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(palette.textPrimary)
        }
        .frame(minWidth: 72)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(isTalkingPoints ? "Card" : "Page") \(itemIndex) of \(itemCount)")

        let nextPageButton = remoteButton(
            title: isTalkingPoints ? "Next Card" : "Next Page",
            icon: "forward.end.fill",
            isDisabled: isPreRollActive,
            accessibilityIdentifier: "studioRemoteNextPageButton"
        ) {
            triggerHaptic(.light)
            guard !isPreviewMode else { return }
            client.nextPage()
        }

        let slowerButton = remoteButton(
            title: "Slower",
            icon: "minus.circle",
            isDisabled: isPreRollActive,
            accessibilityIdentifier: "studioRemoteSlowerButton"
        ) {
            triggerHaptic(.light)
            guard !isPreviewMode else { return }
            client.adjustSpeed(delta: -0.5)
        }

        let speedReadout = VStack(spacing: 2) {
            Text("SPEED")
                .font(.caption2.weight(.bold))
                .foregroundStyle(palette.textTertiary)
            Text(String(format: "%.1f wps", speed))
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(palette.textPrimary)
        }
        .frame(minWidth: 72)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(format: "Scroll speed %.1f words per second", speed))

        let fasterButton = remoteButton(
            title: "Faster",
            icon: "plus.circle",
            isDisabled: isPreRollActive,
            accessibilityIdentifier: "studioRemoteFasterButton"
        ) {
            triggerHaptic(.light)
            guard !isPreviewMode else { return }
            client.adjustSpeed(delta: 0.5)
        }

        let restartButton = Button {
            triggerHaptic(.medium)
            guard !isPreviewMode else { return }
            client.restartTake()
        } label: {
            Label("Restart Take", systemImage: "arrow.clockwise")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(isPreRollActive)
        .opacity(isPreRollActive ? 0.45 : 1)
        .accessibilityIdentifier("studioRemoteRestartTakeButton")

        let stopButton = Button {
            triggerHaptic(.heavy)
            guard !isPreviewMode else { return }
            client.stopSession()
        } label: {
            Label("Stop Mac Session", systemImage: "stop.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.statusDanger)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(palette.statusDanger.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("studioRemoteStopSessionButton")

        return VStack(spacing: 12) {
            Button {
                triggerHaptic(.medium)
                guard !isPreviewMode else { return }
                if isPreRollActive || (isActive && !isDone) {
                    client.toggleListening()
                } else {
                    client.restartTake()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(
                        systemName: isPreRollActive
                            ? "play.fill"
                            : (isActive && !isDone ? (isListening ? "pause.fill" : "play.fill") : "arrow.clockwise")
                    )
                    .font(.title3.weight(.bold))
                    Text(
                        isPreRollActive
                            ? "Start Now"
                            : (isActive && !isDone
                                ? (isListening ? "Pause Prompter" : "Resume Prompter")
                                : "Restart Take")
                    )
                    .font(.headline)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background(palette.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("studioRemotePrimaryActionButton")

            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 10) {
                    rewindButton
                    markerButton
                }
                VStack(spacing: 10) {
                    pageReadout
                    prevPageButton
                    nextPageButton
                }
                if !isTalkingPoints {
                    VStack(spacing: 10) {
                        speedReadout
                        slowerButton
                        fasterButton
                    }
                }
                VStack(spacing: 10) {
                    restartButton
                    stopButton
                }
            } else {
                HStack(spacing: 12) {
                    rewindButton
                    markerButton
                }
                HStack(spacing: 12) {
                    prevPageButton
                    pageReadout
                    nextPageButton
                }
                if !isTalkingPoints {
                    HStack(spacing: 12) {
                        slowerButton
                        speedReadout
                        fasterButton
                    }
                }
                HStack(spacing: 12) {
                    restartButton
                    stopButton
                }
            }
        }
    }

    private func remoteButton(
        title: String,
        icon: String,
        isDisabled: Bool = false,
        accessibilityLabel: String? = nil,
        accessibilityIdentifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .foregroundStyle(palette.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 62)
            .padding(.horizontal, 6)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .accessibilityLabel(accessibilityLabel ?? title)
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    // MARK: - Mac Scripts Browser & Wi-Fi Sync Tab

    private var scriptsBrowserSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            wifiSyncStrip

            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(palette.textTertiary)
                        .accessibilityHidden(true)

                    TextField("Search Mac scripts", text: $scriptSearchQuery)
                        .focused($focusedField, equals: .scriptSearch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline)
                        .accessibilityIdentifier("studioRemoteScriptSearch")

                    if !scriptSearchQuery.isEmpty {
                        Button {
                            scriptSearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(palette.textTertiary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, scriptSearchQuery.isEmpty ? 12 : 0)
                .frame(minHeight: 44)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )

                Button {
                    if !isPreviewMode {
                        client.requestScriptList()
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .frame(width: 44, height: 44)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Refresh Mac scripts")
                .accessibilityIdentifier("studioRemoteRefreshScriptsButton")
            }

            if client.isLoadingScripts && effectiveScripts.isEmpty && !isPreviewMode {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Loading scripts from Mac…")
                        .font(.subheadline)
                        .foregroundStyle(palette.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(24)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if effectiveScripts.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text")
                        .font(.title2)
                        .foregroundStyle(palette.textTertiary)
                    Text("No Scripts on Mac")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Create a script on your Mac or sync your iOS library over Wi-Fi.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(24)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if filteredRemoteScripts.isEmpty {
                VStack(spacing: 6) {
                    Text("No Matching Scripts")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Try a different title or keyword.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(24)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if horizontalSizeClass == .regular {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 12),
                        GridItem(.flexible(), spacing: 12)
                    ],
                    spacing: 12
                ) {
                    ForEach(filteredRemoteScripts) { item in
                        remoteScriptRow(item)
                    }
                }
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(filteredRemoteScripts) { item in
                        remoteScriptRow(item)
                    }
                }
            }
        }
    }

    private var wifiSyncStrip: some View {
        Group {
            if model.isSyncingLAN && !isPreviewMode {
                HStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Syncing Scripts over Wi-Fi…")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text("Merging your Mac and device libraries.")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                    Spacer()
                }
            } else if effectiveServerSupportsLANSync && effectiveLANSyncEnabledOnDevice {
                let infoBlock = HStack(spacing: 12) {
                    Image(systemName: "wifi")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.statusSuccess)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Local Wi-Fi Script Sync")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text(
                            isPreviewMode
                                ? "Ready to sync directly with this Mac"
                                : (model.lastLANSyncAt.map { "Synced \($0.formatted(.relative(presentation: .named)))" }
                                    ?? "Ready to sync directly with this Mac")
                        )
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                    }
                }

                let syncButton = Button {
                    triggerHaptic(.light)
                    guard !isPreviewMode else { return }
                    Task {
                        await model.syncScripts()
                        client.requestScriptList()
                    }
                } label: {
                    Text("Sync Now")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, minHeight: 44)
                        .background(palette.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("studioRemoteSyncNowButton")

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 10) {
                        infoBlock
                        syncButton
                    }
                } else {
                    HStack(spacing: 12) {
                        infoBlock
                        Spacer()
                        syncButton
                    }
                }
            } else if effectiveServerSupportsLANSync && !effectiveLANSyncEnabledOnDevice {
                let infoBlock = HStack(spacing: 12) {
                    Image(systemName: "wifi.slash")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Wi-Fi Sync Off on This Device")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text("Enable to sync scripts directly with your Mac.")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                }

                let enableButton = Button {
                    guard !isPreviewMode else { return }
                    model.lanSyncEnabled = true
                } label: {
                    Text("Enable")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accentText)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, minHeight: 44)
                        .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 10) {
                        infoBlock
                        enableButton
                    }
                } else {
                    HStack(spacing: 12) {
                        infoBlock
                        Spacer()
                        enableButton
                    }
                }
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "wifi")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textTertiary)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Wi-Fi Sync Off on Mac")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text("Turn on Local Wi-Fi Script Sync in Mac Settings → General to sync without iCloud.")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                }
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("studioRemoteWiFiSyncStrip")
    }

    private func remoteScriptRow(_ item: StudioRemoteScriptSummary) -> some View {
        let isLiveOnMac = effectiveActiveScriptID == item.id && (effectiveRemoteState?.isActive == true)
        let isStarting = startingScriptID == item.id
        let preset = item.presetID.map { CreatorPreset.preset(for: $0) }

        let localeName = item.localeIdentifier.map { ScriptLanguageVariants.localizedDisplayName(for: $0) }
        let titleHeader: AnyView = dynamicTypeSize.isAccessibilitySize
            ? AnyView(
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if item.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(palette.accentText)
                                .accessibilityLabel("Pinned")
                        }
                        Text(item.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(2)
                    }
                    HStack(spacing: 6) {
                        if let locale = item.localeIdentifier {
                            Text(ScriptLanguageVariants.compactBadge(for: locale))
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(palette.accentText)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(palette.accentSubtle, in: Capsule())
                                .accessibilityLabel(localeName ?? locale)
                        }
                        if isLiveOnMac {
                            Text("LIVE")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(palette.statusSuccess)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(palette.statusSuccess.opacity(0.14), in: Capsule())
                        }
                    }
                }
            )
            : AnyView(
                HStack(spacing: 6) {
                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(palette.accentText)
                            .accessibilityLabel("Pinned")
                    }
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let locale = item.localeIdentifier {
                        Text(ScriptLanguageVariants.compactBadge(for: locale))
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(palette.accentText)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(palette.accentSubtle, in: Capsule())
                            .accessibilityLabel(localeName ?? locale)
                    }
                    if isLiveOnMac {
                        Text("LIVE")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(palette.statusSuccess)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.statusSuccess.opacity(0.14), in: Capsule())
                    }
                }
            )

        let metadataBlock = VStack(alignment: .leading, spacing: 5) {
            titleHeader

            if !item.previewSnippet.isEmpty {
                Text(item.previewSnippet)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                if let preset {
                    Label(preset.shortName, systemImage: preset.systemImage)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(palette.textTertiary)
                }
                Text("\(item.spokenWordCount)w · \(item.formattedDuration)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(palette.textTertiary)
                if item.pageCount > 1 {
                    Text("\(item.pageCount) pages")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(palette.textTertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)

        let actionButton = Button {
            triggerHaptic(.medium)
            guard !isPreviewMode else { return }
            startingScriptID = item.id
            if isLiveOnMac {
                client.restartTake()
            } else {
                client.startScript(id: item.id, pageIndex: 0)
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                if startingScriptID == item.id {
                    startingScriptID = nil
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isLiveOnMac ? "arrow.clockwise" : "play.fill")
                    .font(.caption.weight(.bold))
                Text(isLiveOnMac ? "Restart" : "Start")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(isLiveOnMac ? palette.textPrimary : .white)
            .padding(.horizontal, 12)
            .frame(minWidth: 74, maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, minHeight: 44)
            .background(
                isLiveOnMac ? palette.canvasBackground : palette.accent,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isLiveOnMac ? palette.borderStrong : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(isStarting)
        .opacity(isStarting ? 0.6 : 1)
        .accessibilityLabel(
            localeName.map { "\(isLiveOnMac ? "Restart" : "Start") \(item.title), \($0), on Mac" }
                ?? "\(isLiveOnMac ? "Restart" : "Start") \(item.title) on Mac"
        )
        .accessibilityIdentifier("studioRemoteStartScript_\(item.id.uuidString)")

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) {
                    metadataBlock
                    actionButton
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    metadataBlock
                    actionButton
                }
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isLiveOnMac ? palette.accent.opacity(0.55) : palette.borderSubtle, lineWidth: 1)
        )
    }

    private func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
    }
}
