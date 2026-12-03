//
//  CreatorOnboardingView.swift
//  Dante for Creators
//
//  Streamlined 3-step first-run onboarding (`#146` D3, D4, D22, UX-6, COR-4, SIMP-4):
//  - Step 1 ("What do you make?"): Pick 1 of 4 creator format presets.
//  - Step 2 ("Enable Voice Follow"): Live permission status badges (refreshed on
//    `NSApplication.didBecomeActiveNotification`), explicit Classic Auto-Scroll fallback
//    when permissions are denied, and zero-analytics privacy note.
//  - Step 3 ("Try It — Read 3 Lines"): Live 3-line voice-follow / Classic sandbox using
//    `DictationManager` + `PromptMatcher` reusing `PaceCalibrationPassageView` &
//    `PaceCalibrationMacWaveformView`, 5-second no-speech recovery tip, read-only
//    screen-share privacy callout (`D22`), and journey next-action routing (`J1/J2/J3/J7`).
//

import AppKit
import AVFoundation
import Foundation
import Speech
import SwiftUI

enum OnboardingNextAction: Equatable, Sendable {
    case writeScript      // J1
    case importScript     // J2
    case rambleIdea       // J3
    case setupRig         // J7
}

struct CreatorOnboardingView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    let onApplyPreset: (CreatorPreset) -> Void
    var onNextAction: ((OnboardingNextAction) -> Void)? = nil

    @State private var settings = NotchSettings.shared
    @State private var step = 0
    @State private var selectedPresetID: CreatorPresetID = .youtubeStudio
    @State private var micStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var speechStatus: SFSpeechRecognizerAuthorizationStatus = SFSpeechRecognizer.authorizationStatus()
    @State private var hasMicrophoneHardware: Bool = true
    @State private var preferClassicFallback = false
    @State private var userExplicitlyChoseClassic = false

    // Step 3 ("Try It") sandbox state driven by DictationManager + PromptMatcher (`COR-4`, `SIMP-4`)
    @State private var sandboxDictation = DictationManager()
    @State private var sandboxMatcher = PromptMatcher(source: PromptScript(""))
    @State private var sandboxRecognizedChars: Int = 0
    @State private var sandboxWordsMatched: Int = 0
    @State private var sandboxIsActive = false
    @State private var sandboxUsingClassicDemo = false
    @State private var sandboxShowNoSpeechHint = false
    @State private var sandboxCompletedTryIt = false
    @State private var sandboxPreflightMessage: String? = nil
    @State private var sandboxNoSpeechTask: Task<Void, Never>? = nil
    @State private var sandboxClassicTask: Task<Void, Never>? = nil

    static let completedDefaultsKey = "dante.mac.hasCompletedOnboarding"
    static let explicitPresetChosenDefaultsKey = "dante.mac.hasExplicitlyChosenPreset"

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var selectedPreset: CreatorPreset {
        CreatorPreset.preset(for: selectedPresetID)
    }

    private static func detectMicrophoneHardware() -> Bool {
        !AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices.isEmpty
    }

    private var hasAuthorizedLocalModel: Bool {
        settings.speechEngine == .local
            && !settings.localModelFilename.isEmpty
            && LocalSpeechModelStore.shared.model(named: settings.localModelFilename) != nil
    }

    private var canUseVoiceFollowNow: Bool {
        guard !preferClassicFallback, hasMicrophoneHardware, micStatus == .authorized else {
            return false
        }
        return speechStatus == .authorized || hasAuthorizedLocalModel
    }

    private var hasAnyDeniedPermission: Bool {
        micStatus == .denied || micStatus == .restricted
            || (!hasAuthorizedLocalModel && (speechStatus == .denied || speechStatus == .restricted))
    }

    private var practiceText: String {
        switch selectedPresetID {
        case .youtubeStudio:
            return "Welcome to Dante for Creators.\nAs you read this sentence aloud, each word highlights in sync with your voice.\nPause whenever you want—Dante waits right here for you."
        case .shortsReels:
            return "Stop scrolling—here is the fastest way to nail a 60-second take.\nRead naturally at your own pace while Dante tracks every word.\nHit the punchline cleanly without losing eye contact."
        case .podcastInterview:
            return "Thanks for joining today's episode.\nKeep your outline visible near the camera so every question flows naturally.\nPause, ad-lib, and Dante stays right beside you."
        case .keynoteLive:
            return "Good morning everyone, and thank you for being here.\nSpeak calmly and let the teleprompter follow your natural cadence.\nEvery key point stays right at your eye line."
        }
    }

    private var practiceScript: PromptScript {
        PromptScript(practiceText)
    }

    var body: some View {
        VStack(spacing: 0) {
            stepHeaderBar

            Rectangle().fill(palette.borderSubtle).frame(height: 1)

            Group {
                switch step {
                case 0:
                    welcomeStep
                case 1:
                    permissionsStep
                default:
                    tryItStep
                }
            }

            Rectangle().fill(palette.borderSubtle).frame(height: 1)

            footerBar
        }
        .frame(minWidth: 580, idealWidth: 600, minHeight: 540, idealHeight: 560)
        .background(palette.canvasBackground)
        .onAppear {
            refreshPermissions()
        }
        .onDisappear {
            stopSandbox()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            stopSandbox()
        }
        .onChange(of: TextreamService.shared.isPrompterActive) { _, isActive in
            if isActive {
                stopSandbox()
            }
        }
        .onChange(of: sandboxDictation.error) { _, newError in
            guard let newError, !newError.isEmpty, sandboxIsActive, !sandboxUsingClassicDemo else { return }
            sandboxPreflightMessage = "\(newError) Switching to Classic Auto-Scroll preview."
            startClassicDemo()
        }
    }

    // MARK: - Step Header

    private var stepHeaderBar: some View {
        HStack(spacing: 12) {
            Text("Step \(step + 1) of 3")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.accentText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(palette.accentSubtle, in: Capsule())

            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { index in
                    Capsule()
                        .fill(index <= step ? palette.accent : palette.borderSubtle)
                        .frame(width: index == step ? 24 : 10, height: 4)
                }
            }
            .accessibilityHidden(true)

            Spacer()

            Text(stepTitle)
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(palette.surface)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Setup step \(step + 1) of 3: \(stepTitle)")
    }

    private var stepTitle: String {
        switch step {
        case 0: return "What do you make?"
        case 1: return "Enable Voice Follow"
        default: return "Try It — Read 3 Lines"
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            if step > 0 {
                Button("Back") {
                    stopSandbox()
                    withAnimation(.easeInOut(duration: 0.2)) { step -= 1 }
                }
            } else {
                Button("Skip Setup") {
                    completeOnboarding(applySelectedPreset: false, nextAction: nil)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(palette.textSecondary)
                .accessibilityIdentifier("macOnboardingSkipButton")
            }

            Spacer()

            if step == 0 {
                Button("Continue") {
                    withAnimation(.easeInOut(duration: 0.2)) { step = 1 }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("macOnboardingContinueButton")
            } else if step == 1 {
                if !canUseVoiceFollowNow {
                    Button("Use Classic Auto-Scroll") {
                        userExplicitlyChoseClassic = true
                        preferClassicFallback = true
                        withAnimation(.easeInOut(duration: 0.2)) { step = 2 }
                        startSandboxIfEligible()
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("macOnboardingUseClassicButton")
                }
                Button(canUseVoiceFollowNow ? "Try It (3 Lines)" : "Continue") {
                    if !canUseVoiceFollowNow {
                        preferClassicFallback = true
                    }
                    withAnimation(.easeInOut(duration: 0.2)) { step = 2 }
                    startSandboxIfEligible()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("macOnboardingTryItButton")
            } else {
                if !sandboxCompletedTryIt {
                    Button("Skip Try It") {
                        completeOnboarding(applySelectedPreset: true, nextAction: .writeScript)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(palette.textSecondary)
                }
                Button("Start Creating") {
                    completeOnboarding(applySelectedPreset: true, nextAction: .writeScript)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("macOnboardingFinishButton")
            }
        }
        .padding(16)
        .background(palette.surface)
    }

    // MARK: - Step 1: Welcome & Format Preset

    private var welcomeStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    if let icon = NSImage(named: "AppIcon") {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Welcome to Dante for Creators")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(palette.textPrimary)
                        Text("Voice-synced teleprompter built for natural, camera-ready delivery.")
                            .font(.callout)
                            .foregroundStyle(palette.textSecondary)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Label("Smart Follow stays locked to your voice", systemImage: "waveform.path.ecg")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.accentText)
                    Text("Pause naturally, ad-lib a thought, or re-read a line—Dante aligns to your speech automatically, or scrolls smoothly in Classic mode without a microphone.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 8) {
                    Text("What do you make?")
                        .font(.headline)
                        .foregroundStyle(palette.textPrimary)

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        ForEach(CreatorPreset.all) { preset in
                            let isSelected = selectedPresetID == preset.id
                            Button {
                                selectedPresetID = preset.id
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Image(systemName: preset.systemImage)
                                            .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
                                        Text(preset.name)
                                            .font(.callout.weight(.semibold))
                                            .foregroundStyle(palette.textPrimary)
                                        Spacer()
                                        if isSelected {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(palette.accentText)
                                        }
                                    }
                                    Text(preset.tagline)
                                        .font(.caption)
                                        .foregroundStyle(palette.textSecondary)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(preset.badgeLabel(forBaseline: settings.calibratedBaselineWPM))
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.textTertiary)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, minHeight: 102, alignment: .topLeading)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(isSelected ? palette.accentSubtle : palette.surface)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(isSelected ? palette.accentText.opacity(0.7) : palette.borderSubtle, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("macOnboardingPreset_\(preset.id.rawValue)")
                        }
                    }
                }
            }
            .padding(22)
        }
    }

    // MARK: - Step 2: Permissions & Fallback

    private var permissionsStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Enable Voice Follow")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Allow Microphone and Speech access so words follow your voice automatically—or continue with Classic Auto-Scroll without a microphone.")
                        .font(.callout)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                permissionCard(
                    icon: "mic.fill",
                    title: "Microphone",
                    detail: "Used only while reading or dictating so Dante follows your voice and shows live audio levels.",
                    statusLabel: micStatusLabel,
                    isGranted: micStatus == .authorized,
                    isDenied: micStatus == .denied || micStatus == .restricted
                ) {
                    if micStatus == .denied || micStatus == .restricted {
                        if let url = SpeechRecognizer.microphoneSettingsURL {
                            NSWorkspace.shared.open(url)
                        }
                    } else {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in
                            DispatchQueue.main.async { refreshPermissions() }
                        }
                    }
                }

                permissionCard(
                    icon: "text.bubble.fill",
                    title: "Apple Speech Recognition",
                    detail: "Powers instant Smart Follow (voice-synced scrolling) out of the box. You can also switch to a 100% offline Local AI Model in Settings → Voice.",
                    statusLabel: speechStatusLabel,
                    isGranted: speechStatus == .authorized,
                    isDenied: speechStatus == .denied || speechStatus == .restricted
                ) {
                    if speechStatus == .denied || speechStatus == .restricted {
                        if let url = SpeechRecognizer.speechRecognitionSettingsURL {
                            NSWorkspace.shared.open(url)
                        }
                    } else {
                        SFSpeechRecognizer.requestAuthorization { _ in
                            DispatchQueue.main.async { refreshPermissions() }
                        }
                    }
                }

                if hasAnyDeniedPermission {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(palette.statusWarningText)
                        Text("Voice follow needs both permissions enabled. Open System Settings to allow access (Dante updates automatically when you return), or click \"Use Classic Auto-Scroll\" below to start immediately.")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.statusWarningText.opacity(0.4), lineWidth: 1)
                    )
                }

                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(palette.accentText)
                    Text("Dante for Creators collects zero analytics and requires no account. Your scripts stay on your Mac.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8))
            }
            .padding(22)
        }
    }

    // MARK: - Step 3: Interactive "Try It" (D3 + D22 + J1–J3/J7 Routing)

    private var tryItStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(sandboxCompletedTryIt ? "You're ready to film!" : "Try reading these 3 lines aloud")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(palette.textPrimary)
                        Text(
                            sandboxUsingClassicDemo
                                ? "Previewing Classic Auto-Scroll (no microphone needed). You can enable Voice Follow anytime in Settings → Voice."
                                : "Speak naturally at your normal pace and watch the words follow your voice."
                        )
                        .font(.callout)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if sandboxCompletedTryIt {
                        Label("Voice follow verified", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.statusSuccess)
                    }
                }

                if let preflight = sandboxPreflightMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(palette.statusWarningText)
                        Text(preflight)
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 8))
                }

                let isRTL = PromptTextDirection.inferred(from: practiceText) == .rightToLeft
                PaceCalibrationPassageView(
                    script: practiceScript,
                    languageCode: settings.speechLocale,
                    recognizedCharacterCount: sandboxRecognizedChars,
                    palette: palette,
                    minHeight: 112,
                    accessibilityID: "macOnboardingTryItPassage"
                )
                .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)

                HStack(spacing: 12) {
                    if !sandboxUsingClassicDemo {
                        PaceCalibrationMacWaveformView(
                            dictation: sandboxDictation,
                            isActive: sandboxIsActive,
                            reduceMotion: reduceMotion,
                            palette: palette
                        )
                        .frame(maxWidth: 220)
                    }

                    Spacer()

                    Button(sandboxIsActive ? "Restart" : "Start Reading") {
                        startSandboxIfEligible(forceRestart: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("macOnboardingRestartTryItButton")

                    if !sandboxUsingClassicDemo {
                        Button("Switch to Classic") {
                            userExplicitlyChoseClassic = true
                            preferClassicFallback = true
                            startClassicDemo()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                    }
                }

                if sandboxShowNoSpeechHint && !sandboxCompletedTryIt && !sandboxUsingClassicDemo {
                    HStack(spacing: 8) {
                        Image(systemName: "mic.badge.exclamationmark")
                            .foregroundStyle(palette.statusWarningText)
                        Text("No speech detected yet. Check your input device in System Settings → Sound, speak closer to your mic, or switch to Classic Auto-Scroll.")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 8))
                }

                // D22 read-only privacy callout (UX-3 / SEC-6: never place persistent toggle in onboarding)
                HStack(spacing: 8) {
                    Image(systemName: "eye.slash.fill")
                        .foregroundStyle(palette.accentText)
                    Text("Screen-share privacy is on by default: Dante hides the teleprompter from Zoom, OBS, and screen recordings. You can change this anytime in the Film stage.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("macOnboardingScreenShareNotice")

                // Completion journey routing (UX-6: J1 / J2 / J3 / J7)
                VStack(alignment: .leading, spacing: 8) {
                    Text("What would you like to do next?")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)

                    HStack(spacing: 8) {
                        nextActionPill("Bring my script", icon: "doc.badge.plus") {
                            completeOnboarding(applySelectedPreset: true, nextAction: .importScript)
                        }
                        nextActionPill("Ramble an idea", icon: "waveform") {
                            completeOnboarding(applySelectedPreset: true, nextAction: .rambleIdea)
                        }
                        nextActionPill("Set up my rig", icon: "display.2") {
                            completeOnboarding(applySelectedPreset: true, nextAction: .setupRig)
                        }
                    }
                }
            }
            .padding(22)
        }
    }

    private func nextActionPill(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Sandbox Lifecycle (`COR-4`, `FAIL-4`)

    private func startSandboxIfEligible(forceRestart: Bool = false) {
        if forceRestart {
            stopSandbox()
        }
        guard !TextreamService.shared.isPrompterActive else { return }
        refreshPermissions()
        sandboxRecognizedChars = 0
        sandboxWordsMatched = 0
        sandboxShowNoSpeechHint = false
        sandboxPreflightMessage = nil

        if preferClassicFallback || !canUseVoiceFollowNow {
            if !hasMicrophoneHardware {
                sandboxPreflightMessage = "No microphone detected on this Mac — previewing Classic Auto-Scroll."
            } else if !canUseVoiceFollowNow && !preferClassicFallback {
                sandboxPreflightMessage = "Voice follow permissions aren't enabled yet — previewing Classic Auto-Scroll."
            }
            startClassicDemo()
            return
        }

        sandboxUsingClassicDemo = false
        sandboxIsActive = true
        sandboxMatcher = PromptMatcher(source: practiceScript, smartRetakeEnabled: false)

        let engineToUse: SpeechEngine = hasAuthorizedLocalModel ? .local : .apple
        sandboxDictation.onTextUpdate = { spokenText in
            let nextChars = sandboxMatcher.match(transcript: spokenText)
            if nextChars > sandboxRecognizedChars {
                sandboxRecognizedChars = nextChars
                sandboxShowNoSpeechHint = false
                let matchedWords = practiceScript.words.prefix { $0.characterRange.upperBound <= nextChars }.count
                sandboxWordsMatched = matchedWords
                if matchedWords >= 3 && !sandboxCompletedTryIt {
                    sandboxCompletedTryIt = true
                    settings.hasCompletedFirstSession = true
                }
                if nextChars >= practiceScript.characterCount {
                    stopSandbox()
                }
            }
        }
        sandboxDictation.start(
            engine: engineToUse,
            requireOnDevice: false,
            localeIdentifier: settings.speechLocale
        )

        sandboxNoSpeechTask?.cancel()
        sandboxNoSpeechTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, sandboxIsActive, sandboxWordsMatched < 3 else { return }
            sandboxShowNoSpeechHint = true
        }
    }

    private func startClassicDemo() {
        stopSandbox()
        sandboxUsingClassicDemo = true
        sandboxIsActive = true
        let words = practiceScript.words
        sandboxClassicTask = Task { @MainActor in
            for (index, word) in words.enumerated() {
                try? await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled else { return }
                sandboxRecognizedChars = word.characterRange.upperBound
                sandboxWordsMatched = index + 1
                if index >= 2 && !sandboxCompletedTryIt {
                    sandboxCompletedTryIt = true
                }
            }
            sandboxIsActive = false
        }
    }

    private func stopSandbox() {
        sandboxNoSpeechTask?.cancel()
        sandboxNoSpeechTask = nil
        sandboxClassicTask?.cancel()
        sandboxClassicTask = nil
        sandboxDictation.onTextUpdate = nil
        sandboxDictation.stop()
        sandboxIsActive = false
    }

    // MARK: - Permission Card (Renders `statusLabel` per D4)

    private func permissionCard(
        icon: String,
        title: String,
        detail: String,
        statusLabel: String,
        isGranted: Bool,
        isDenied: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(isGranted ? palette.statusSuccess : palette.accentText)
                .frame(width: 36, height: 36)
                .background((isGranted ? palette.statusSuccess : palette.accent).opacity(0.12), in: RoundedRectangle(cornerRadius: 9))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(palette.textPrimary)
                    Text(statusLabel)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(
                            isGranted
                                ? palette.statusSuccess
                                : (isDenied ? palette.statusDanger : palette.textSecondary)
                        )
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(palette.elevatedSurface, in: Capsule())
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)

            if isGranted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.statusSuccess)
            } else {
                Button(isDenied ? "Open Settings" : "Allow") {
                    action()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var micStatusLabel: String {
        switch micStatus {
        case .authorized: return "Allowed"
        case .denied, .restricted: return "Denied"
        default: return "Not Asked"
        }
    }

    private var speechStatusLabel: String {
        switch speechStatus {
        case .authorized: return "Allowed"
        case .denied, .restricted: return "Denied"
        default: return "Not Asked"
        }
    }

    private func refreshPermissions() {
        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        speechStatus = SFSpeechRecognizer.authorizationStatus()
        hasMicrophoneHardware = Self.detectMicrophoneHardware()
        if !userExplicitlyChoseClassic
            && hasMicrophoneHardware
            && micStatus == .authorized
            && (speechStatus == .authorized || hasAuthorizedLocalModel) {
            preferClassicFallback = false
        }
    }

    private func completeOnboarding(
        applySelectedPreset: Bool,
        nextAction: OnboardingNextAction?
    ) {
        stopSandbox()
        UserDefaults.standard.set(true, forKey: Self.completedDefaultsKey)
        // Fresh onboarding already introduces the 4-stage Studio workspace — suppress the upgrade "What Moved" sheet on subsequent launches.
        UserDefaults.standard.set(true, forKey: StudioFeatureFlags.whatMovedSeenDefaultsKey)
        if applySelectedPreset {
            UserDefaults.standard.set(true, forKey: Self.explicitPresetChosenDefaultsKey)
            let useClassic = preferClassicFallback || !canUseVoiceFollowNow
            settings.apply(
                preset: selectedPreset,
                preserveClassicFallback: useClassic,
                preserveScreenSharePreference: false
            )
            onApplyPreset(selectedPreset)
            if useClassic {
                settings.listeningMode = .classic
            }
        } else {
            // Preserve explicit "Skip Setup" so the setup checklist can still remind the creator to pick a preset.
            UserDefaults.standard.set(false, forKey: Self.explicitPresetChosenDefaultsKey)
        }
        dismiss()
        if let nextAction {
            DispatchQueue.main.async {
                onNextAction?(nextAction)
            }
        }
    }
}
