import Foundation
import Speech
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

nonisolated enum IOSSettingsGroup: String, CaseIterable, Identifiable, Sendable {
    case general
    case prompter
    case voice
    case connections
    case shortcutsHardware

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general:           return "General"
        case .prompter:          return "Prompter"
        case .voice:             return "Voice"
        case .connections:       return "Connections"
        case .shortcutsHardware: return "Shortcuts & Hardware"
        }
    }

    var subtitle: String {
        switch self {
        case .general:           return "Appearance, import, rough-cut export, about"
        case .prompter:          return "Display, ergonomics, mirror, Smart Text Fit, font"
        case .voice:             return "Smart Follow language, pace, speakability, voices"
        case .connections:       return "iCloud sync, Wi-Fi sync, iOS Studio Remote, Dante Cloud, Gemini AI"
        case .shortcutsHardware: return "Camera rig, resolution, framing guides, overlay"
        }
    }

    var systemImage: String {
        switch self {
        case .general:           return "gearshape.fill"
        case .prompter:          return "text.alignleft"
        case .voice:             return "waveform"
        case .connections:       return "antenna.radiowaves.left.and.right"
        case .shortcutsHardware: return "camera.metering.center.weighted"
        }
    }

    var searchKeywords: [String] {
        switch self {
        case .general:
            return ["general", "appearance", "theme", "light", "dark", "import", "markdown", "docx", "rough cut", "silence", "fcpxml", "edl", "about", "privacy", "support", "onboarding"]
        case .prompter:
            return ["prompter", "mirror", "display", "talking points", "multi-take", "reading position", "margins", "line spacing", "eye-line", "bold", "emphasis", "pre-roll", "countdown", "smart text fit", "font", "size", "color", "cues", "stage directions"]
        case .voice:
            return ["voice", "pace", "wpm", "calibrate", "speakability", "breath", "pronunciation", "phonetic", "speech", "language", "smart follow", "synthesis", "kokoro", "voiceover"]
        case .connections:
            return ["connections", "icloud", "sync", "wifi", "lan", "bonjour", "studio remote", "mac", "pair", "dante cloud", "device code", "sign in", "nda", "enterprise", "gemini", "ai", "google", "api key", "byok", "keychain", "proxy", "hosted", "thumbnail", "nano banana"]
        case .shortcutsHardware:
            return ["shortcuts", "hardware", "camera", "resolution", "frame rate", "fps", "safe zone", "rule of thirds", "audio", "microphone", "overlay", "opacity", "rig"]
        }
    }

    static func matching(query: String) -> [IOSSettingsGroup] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return allCases }
        return allCases.filter { group in
            group.title.lowercased().contains(trimmed)
                || group.subtitle.lowercased().contains(trimmed)
                || group.searchKeywords.contains(where: { $0.contains(trimmed) })
        }
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var model: AppModel
    var onOpenStudioRemote: (() -> Void)? = nil
    @State private var locales: [Locale] = []
    @State private var isShowingPaceCalibration = false
    @State private var isShowingPronunciationEditor = false
    @State private var searchQuery = ""

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Group {
                if trimmedSearchQuery.isEmpty {
                    List {
                        Section {
                            ForEach(IOSSettingsGroup.allCases) { group in
                                NavigationLink {
                                    Form {
                                        sections(for: group)
                                    }
                                    .navigationTitle(group.title)
                                    .navigationBarTitleDisplayMode(.inline)
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: group.systemImage)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 28, height: 28)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(group.title)
                                                .font(.body.weight(.semibold))
                                            Text(group.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    .padding(.vertical, 4)
                                }
                                .accessibilityIdentifier("iosSettingsGroup_\(group.rawValue)")
                            }
                        } header: {
                            Text("Categories")
                        } footer: {
                            Text("All settings organized into 5 groups. Pull down or use Search to jump directly to any setting.")
                        }
                    }
                } else {
                    let matched = IOSSettingsGroup.matching(query: trimmedSearchQuery)
                    if matched.isEmpty {
                        ContentUnavailableView.search(text: trimmedSearchQuery)
                    } else {
                        Form {
                            ForEach(matched) { group in
                                sections(for: group)
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchQuery, prompt: "Search settings")
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .buttonStyle(.glassProminent)
                }
            }
        }
        .preferredColorScheme(model.appAppearance.colorScheme)
        .sheet(isPresented: $isShowingPaceCalibration) {
            PaceCalibrationSheet(model: model)
        }
        .sheet(isPresented: $isShowingPronunciationEditor) {
            PronunciationEditorSheet(
                scriptID: model.selectedScriptID,
                rawScriptText: model.activePages.joined(separator: "\n\n"),
                localeIdentifier: model.effectiveSpeechLocaleIdentifier,
                dictionary: Binding(
                    get: { model.pronunciationDictionary },
                    set: { _ in }
                ),
                onSave: { updated in
                    model.savePronunciationDictionary(updated)
                }
            )
            .preferredColorScheme(model.appAppearance.colorScheme)
        }
        .task {
            guard locales.isEmpty else { return }
            let supported = await Task.detached(priority: .userInitiated) {
                let currentLocale = Locale.current
                return SFSpeechRecognizer.supportedLocales().sorted {
                    let first = currentLocale.localizedString(forIdentifier: $0.identifier) ?? $0.identifier
                    let second = currentLocale.localizedString(forIdentifier: $1.identifier) ?? $1.identifier
                    return first.localizedStandardCompare(second) == .orderedAscending
                }
            }.value
            guard !Task.isCancelled else { return }
            locales = supported
            if !supported.contains(where: { $0.identifier == model.speechLocaleIdentifier }),
               let fallback = Self.bestLocale(in: supported, matching: Locale.current) {
                model.speechLocaleIdentifier = fallback.identifier
            }
        }
    }

    @ViewBuilder
    private func sections(for group: IOSSettingsGroup) -> some View {
        switch group {
        case .general:
            generalSections
        case .prompter:
            prompterSections
        case .voice:
            voiceSections
        case .connections:
            connectionsSections
        case .shortcutsHardware:
            shortcutsHardwareSections
        }
    }

    @ViewBuilder
    private var generalSections: some View {
        appearanceSection
        scriptImportSection
        roughCutSection
        aboutSection
    }

    @ViewBuilder
    private var prompterSections: some View {
        displayAndMultiTakeSection
        readingPositionSection
        readingErgonomicsSection
        mirrorModeSection
        preRollSection
        smartTextFitSection
        fontAndColorsSections
    }

    @ViewBuilder
    private var voiceSections: some View {
        PaceCalibrationSettingsSection(model: model) {
            isShowingPaceCalibration = true
        }
        speakabilitySection
        pronunciationSection
        speechAndSmartFollowSection
        speechSynthesisSection
    }

    @ViewBuilder
    private var connectionsSections: some View {
        scriptSyncSection
        DanteCloudSettingsSectionIOS(model: model)
        GeminiSettingsSectionIOS(model: model)
    }

    @ViewBuilder
    private var shortcutsHardwareSections: some View {
        cameraAndAudioRigSection
        cameraOverlaySection
    }

    private var appearanceSection: some View {
                Section {
                    Picker("Theme", selection: $model.appAppearance) {
                        ForEach(AppAppearance.allCases) { appearance in
                            Label(appearance.label, systemImage: appearance.systemImage)
                                .tag(appearance)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("appAppearancePicker")
                } header: {
                    Text("Appearance")
                } footer: {
                    Text("Choose Light, Dark, or follow your device System appearance. Live teleprompter playback stays dark for lens contrast.")
                }
    }

    private var scriptSyncSection: some View {
                Section {
                    Toggle("iCloud Script Sync", isOn: $model.iCloudSyncEnabled)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsICloudSyncToggle")

                    if model.iCloudSyncEnabled {
                        LabeledContent("iCloud Status") {
                            Label(model.syncStatus.label, systemImage: model.syncStatus.systemImage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle("Local Wi-Fi Script Sync", isOn: $model.lanSyncEnabled)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsLANSyncToggle")

                    if model.lanSyncEnabled {
                        LabeledContent("Local Wi-Fi") {
                            if let host = model.studioRemoteClient.connectedHostDisplayName {
                                Text(model.studioRemoteClient.serverSupportsLANSync ? "Connected · \(host)" : "Off on \(host)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Pair in Studio Remote")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        Task { await model.syncScripts() }
                    } label: {
                        HStack {
                            Label("Sync Scripts Now", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if model.isSyncingLAN || model.syncStatus == .syncing {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(model.isSyncingLAN || model.syncStatus == .syncing)
                    .accessibilityIdentifier("settingsSyncNowButton")

                    Button {
                        onOpenStudioRemote?()
                        dismiss()
                    } label: {
                        Label("Open Studio Remote", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .accessibilityIdentifier("settingsOpenStudioRemoteButton")
                } header: {
                    Text("Script Sync")
                } footer: {
                    Text("App Store builds receive real-time iCloud push updates automatically. Direct DMG Mac users can pair over local Wi-Fi (Bonjour) to sync without iCloud.")
                }
    }

    private var mirrorModeSection: some View {
                Section {
                    Toggle("Mirror prompt in landscape", isOn: $model.mirrorEnabled)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsMirrorModeToggle")

                    if model.mirrorEnabled {
                        Picker("Axis", selection: $model.mirrorAxis) {
                            ForEach(PromptMirrorAxis.allCases) { axis in
                                Text(axis.label).tag(axis)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("settingsMirrorAxisPicker")

                        Text(model.mirrorAxis.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Mirror mode")
                } footer: {
                    Text("Available in a landscape Read session. The prompt is pre-flipped for use with teleprompter glass.")
                }
    }

    private var displayAndMultiTakeSection: some View {
                Section {
                    Picker("Display mode", selection: $model.displayMode) {
                        ForEach(PrompterDisplayMode.allCases) { mode in
                            Label(mode.label, systemImage: mode.systemImage).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settingsDisplayModePicker")

                    if model.displayMode == .talkingPoints {
                        Picker("Default card timer", selection: $model.talkingPointsDefaultCardSeconds) {
                            ForEach([15, 20, 30, 45, 60], id: \.self) { seconds in
                                Text("\(seconds)s").tag(seconds)
                            }
                        }
                        .accessibilityIdentifier("settingsTalkingPointsDurationPicker")
                    }

                    Toggle("Multi-Take Scene Assembly", isOn: $model.multiTakeEnabled)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsMultiTakeToggle")
                } header: {
                    Text("Display & Multi-Take")
                } footer: {
                    Text("Talking Points displays bullet cues with section timers. Multi-Take lets you record scene-by-scene in Record mode, select keeper takes, and export stitched videos with optional burned-in kinetic captions.")
                }
    }

    private var readingPositionSection: some View {
                Section {
                    Picker("Reading position", selection: $model.readingPosition) {
                        ForEach(PromptReadingPosition.allCases) { position in
                            Text(position.label).tag(position)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("readingPositionPicker")
                } header: {
                    Text("Reading position")
                } footer: {
                    Text("Near Camera keeps the active line just below the camera and controls for better eye contact. Center keeps it in the middle of the screen.")
                }
    }

    private var speakabilitySection: some View {
                Section {
                    Toggle("Live speakability linter", isOn: $model.speakabilityLinterEnabled)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsSpeakabilityLinterToggle")

                    Stepper(
                        "Breath trap limit: \(model.speakabilityMaxWordsPerSentence) words",
                        value: $model.speakabilityMaxWordsPerSentence,
                        in: SpeakabilityConfiguration.minWordsPerSentence...SpeakabilityConfiguration.maxWordsPerSentenceLimit
                    )
                    .accessibilityIdentifier("settingsBreathThresholdStepper")

                    Toggle("Pronunciation hints on format", isOn: $model.speakabilityIncludePronunciationHints)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsPronunciationHintsToggle")
                } header: {
                    Text("Script Speakability")
                } footer: {
                    Text("Highlights breath traps, tongue-twisters, and dense paragraphs while writing. Optional pronunciation hints add Smart-Follow-safe cues like [one thousand two hundred dollars] when formatting for teleprompter.")
                }
    }

    private var pronunciationSection: some View {
                Section {
                    Toggle("Show phonetic guides on teleprompter", isOn: $model.showPhoneticHints)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsShowPhoneticHintsToggle")

                    Button {
                        isShowingPronunciationEditor = true
                    } label: {
                        HStack {
                            Label("Pronunciation Dictionary", systemImage: "character.book.closed")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("\(model.pronunciationDictionary.activeEntries.count)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityValue("\(model.pronunciationDictionary.activeEntries.count) entries")
                    .accessibilityIdentifier("settingsPronunciationDictionaryButton")
                } header: {
                    Text("Pronunciation Dictionary")
                } footer: {
                    Text("Displays subtle phonetic guides above matched terms on the teleprompter and teaches Smart Follow how you pronounce names, acronyms, and jargon. Syncs via iCloud.")
                }
    }

    private var readingErgonomicsSection: some View {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Side Margins")
                            Spacer()
                            Text("\(Int((model.readingMarginPercent * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: $model.readingMarginPercent,
                            in: ReadingErgonomicsBounds.marginRange,
                            step: 0.01
                        )
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsReadingMarginSlider")
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Line Spacing")
                            Spacer()
                            Text(String(format: "%.1f×", model.lineSpacingMultiplier))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: $model.lineSpacingMultiplier,
                            in: ReadingErgonomicsBounds.lineSpacingRange,
                            step: 0.1
                        )
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsLineSpacingSlider")
                    }

                    if dynamicTypeSize.isAccessibilitySize {
                        Picker("Eye-Line Guide", selection: $model.eyeLineIndicatorStyle) {
                            ForEach(EyeLineIndicatorStyle.allCases) { style in
                                Text(style.displayName).tag(style)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("settingsEyeLineGuidePicker")
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Eye-Line Guide")
                            Picker("Eye-Line Guide", selection: $model.eyeLineIndicatorStyle) {
                                ForEach(EyeLineIndicatorStyle.allCases) { style in
                                    Text(style.shortLabel).tag(style)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .accessibilityIdentifier("settingsEyeLineGuidePicker")
                        }
                    }

                    Picker("Vocal Emphasis (**bold**)", selection: $model.emphasisColorPreset) {
                        ForEach(EmphasisColorPreset.allCases) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }
                    .accessibilityIdentifier("settingsEmphasisColorPicker")
                } header: {
                    Text("Reading ergonomics")
                } footer: {
                    Text("Tighter margins reduce horizontal eye scan near the lens. Wrap phrases in **bold** to make key words stand out while reading.")
                }
    }

    private var roughCutSection: some View {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Silence Cut Threshold")
                            Spacer()
                            Text(String(format: "%.1fs", model.roughCutMinSilenceSeconds))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityHidden(true)
                        Slider(
                            value: $model.roughCutMinSilenceSeconds,
                            in: RoughCutOptions.uiSilenceSliderRange,
                            step: RoughCutOptions.uiSilenceSliderStep
                        )
                        .tint(Color.accentColor)
                        .accessibilityLabel("Silence Cut Threshold")
                        .accessibilityValue(String(format: "%.1f seconds", model.roughCutMinSilenceSeconds))
                        .accessibilityIdentifier("settingsRoughCutSilenceSlider")
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Pre-Word Breath Pad")
                            Spacer()
                            Text(String(format: "%.2fs", model.roughCutPrePadSeconds))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityHidden(true)
                        Slider(
                            value: $model.roughCutPrePadSeconds,
                            in: RoughCutOptions.uiPadSliderRange,
                            step: RoughCutOptions.uiPadSliderStep
                        )
                        .tint(Color.accentColor)
                        .accessibilityLabel("Pre-Word Breath Pad")
                        .accessibilityValue(String(format: "%.2f seconds", model.roughCutPrePadSeconds))
                        .accessibilityIdentifier("settingsRoughCutPrePadSlider")
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Post-Word Breath Pad")
                            Spacer()
                            Text(String(format: "%.2fs", model.roughCutPostPadSeconds))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityHidden(true)
                        Slider(
                            value: $model.roughCutPostPadSeconds,
                            in: RoughCutOptions.uiPadSliderRange,
                            step: RoughCutOptions.uiPadSliderStep
                        )
                        .tint(Color.accentColor)
                        .accessibilityLabel("Post-Word Breath Pad")
                        .accessibilityValue(String(format: "%.2f seconds", model.roughCutPostPadSeconds))
                        .accessibilityIdentifier("settingsRoughCutPostPadSlider")
                    }

                    if !model.roughCutOptions.hasDefaultTiming {
                        Button("Reset Rough Cut Defaults") {
                            model.resetRoughCutDefaults()
                        }
                        .accessibilityIdentifier("settingsRoughCutResetButton")
                    }
                } header: {
                    Text("Auto-Rough-Cut Export")
                } footer: {
                    Text("Dead air longer than the threshold is automatically pre-cut in exported .FCPXML and .EDL timelines while preserving breath padding around spoken lines.")
                }
    }

    private var preRollSection: some View {
                Section {
                    Picker("Countdown", selection: $model.preRollCountdown) {
                        ForEach(PreRollCountdownDuration.allCases) { duration in
                            Text(duration.label)
                                .accessibilityLabel(duration.accessibilityLabel)
                                .tag(duration)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settingsPreRollPicker")

                    if model.preRollCountdown.isEnabled {
                        Toggle("Audio cue", isOn: $model.preRollAudioCueEnabled)
                            .tint(Color.accentColor)
                            .accessibilityIdentifier("settingsPreRollAudioCueToggle")
                    }
                } header: {
                    Text("Pre-roll countdown")
                } footer: {
                    Text("Counts down before Read playback or camera recording begins. Optional audio cues play gentle beats and stop a full second before recording starts so nothing bleeds into your clip.")
                }
    }

    private var smartTextFitSection: some View {
                Section {
                    let previewScript = model.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? SmartTextFitLivePreviewCard.defaultSampleScript
                        : model.script
                    let refOrientation: SmartTextFitPreviewOrientation =
                        model.smartTextFit.lensPreset == .smartphone ? .portrait : .landscape
                    let refViewport = refOrientation.referenceViewport(for: model.smartTextFit.lensPreset)
                    let refBounds = refOrientation.referenceBounds(for: model.smartTextFit.lensPreset)
                    let refBaseFont = refOrientation.referenceBaseFont(
                        for: model.smartTextFit.lensPreset,
                        configuredBaseFont: model.fontSize.pointSize,
                        alreadyFullscreen: true
                    )
                    let liveFitResult = SmartTextFitCache.resolve(
                        script: previewScript,
                        baseFontSize: refBaseFont,
                        viewport: refViewport,
                        configuration: model.smartTextFit,
                        bounds: refBounds
                    )
                    let activeAdjustment = model.smartTextFit.autoFit
                        ? liveFitResult.effectiveAdjustment
                        : model.smartTextFit.adjustment

                    SmartTextFitLivePreviewCard(
                        scriptText: model.script,
                        configuration: model.smartTextFit,
                        baseFontSize: model.fontSize.pointSize,
                        textColor: model.textColor.color,
                        mirrored: model.mirrorEnabled,
                        baseFontAlreadyFullscreen: true
                    )
                    .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))

                    Toggle("Enable Smart Text Fit", isOn: $model.smartTextFit.isEnabled)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsSmartFitEnabledToggle")

                    Toggle(
                        "Automatic fitting",
                        isOn: Binding(
                            get: { model.smartTextFit.autoFit },
                            set: { enabled in
                                if enabled { model.smartTextFit.isEnabled = true }
                                model.smartTextFit.autoFit = enabled
                            }
                        )
                    )
                    .tint(Color.accentColor)
                    .accessibilityIdentifier("settingsSmartAutoFitToggle")

                    Toggle("Show viewing-area guide", isOn: $model.smartTextFit.showViewingGuide)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsSmartGuideToggle")

                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            Button {
                                let optimal = SmartTextFitEngine.computeOptimalFitAdjustment(
                                    script: previewScript,
                                    baseFontSize: refBaseFont,
                                    viewport: refViewport,
                                    safeZone: model.smartTextFit.safeZone,
                                    bounds: refBounds
                                )
                                model.smartTextFit.isEnabled = true
                                model.smartTextFit.autoFit = false
                                model.smartTextFit.adjustment = optimal
                            } label: {
                                Label("Fit Text", systemImage: "sparkles")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .accessibilityIdentifier("settingsFitTextButton")

                            Button("Reset") {
                                model.smartTextFit.resetFormatting()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            .accessibilityIdentifier("settingsSmartResetButton")
                        }

                        HStack(spacing: 8) {
                            Button {
                                model.smartTextFit.stepCompress()
                            } label: {
                                Label("Compress", systemImage: "arrow.down.right.and.arrow.up.left")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            .accessibilityIdentifier("settingsCompressButton")

                            Button {
                                model.smartTextFit.stepExpand()
                            } label: {
                                Label("Expand", systemImage: "arrow.up.left.and.arrow.down.right")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            .accessibilityIdentifier("settingsExpandButton")
                        }
                    }
                    .padding(.vertical, 4)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Compression / Expansion")
                            Spacer()
                            Text("\(Int(liveFitResult.fontSize.rounded())) pt · \(Int((activeAdjustment * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { activeAdjustment },
                                set: { val in
                                    model.smartTextFit.isEnabled = true
                                    model.smartTextFit.autoFit = false
                                    model.smartTextFit.adjustment = val
                                }
                            ),
                            in: SmartTextFitConfiguration.minAdjustment...SmartTextFitConfiguration.maxAdjustment
                        )
                        .tint(Color.accentColor)
                        .accessibilityLabel("Text compression and expansion")
                        .accessibilityValue("\(Int((activeAdjustment * 100).rounded())) percent")
                    }

                    Picker(
                        "Camera / Lens Setup",
                        selection: Binding(
                            get: { model.smartTextFit.lensPreset },
                            set: { preset in
                                model.smartTextFit.isEnabled = true
                                model.smartTextFit.applyPreset(preset)
                            }
                        )
                    ) {
                        ForEach(CameraLensPreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .accessibilityIdentifier("settingsLensPresetPicker")

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Horizontal safe zone")
                            Spacer()
                            Text("\(Int((model.smartTextFit.safeZone.widthRatio * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { model.smartTextFit.safeZone.widthRatio },
                                set: { val in
                                    model.smartTextFit.isEnabled = true
                                    model.smartTextFit.lensPreset = .custom
                                    model.smartTextFit.safeZone = CameraSafeZone(
                                        widthRatio: val,
                                        heightRatio: model.smartTextFit.safeZone.heightRatio,
                                        verticalOffsetRatio: model.smartTextFit.safeZone.verticalOffsetRatio
                                    )
                                }
                            ),
                            in: CameraSafeZone.minWidthRatio...CameraSafeZone.maxWidthRatio
                        )
                        .tint(Color.accentColor)
                        .accessibilityLabel("Horizontal safe zone")
                        .accessibilityValue("\(Int((model.smartTextFit.safeZone.widthRatio * 100).rounded())) percent")
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Vertical safe zone")
                            Spacer()
                            Text("\(Int((model.smartTextFit.safeZone.heightRatio * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { model.smartTextFit.safeZone.heightRatio },
                                set: { val in
                                    model.smartTextFit.isEnabled = true
                                    model.smartTextFit.lensPreset = .custom
                                    model.smartTextFit.safeZone = CameraSafeZone(
                                        widthRatio: model.smartTextFit.safeZone.widthRatio,
                                        heightRatio: val,
                                        verticalOffsetRatio: model.smartTextFit.safeZone.verticalOffsetRatio
                                    )
                                }
                            ),
                            in: CameraSafeZone.minHeightRatio...CameraSafeZone.maxHeightRatio
                        )
                        .tint(Color.accentColor)
                        .accessibilityLabel("Vertical safe zone")
                        .accessibilityValue("\(Int((model.smartTextFit.safeZone.heightRatio * 100).rounded())) percent")
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Lens vertical offset")
                            Spacer()
                            Text(String(format: "%+d%%", Int((model.smartTextFit.safeZone.verticalOffsetRatio * 100).rounded())))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { model.smartTextFit.safeZone.verticalOffsetRatio },
                                set: { val in
                                    model.smartTextFit.isEnabled = true
                                    model.smartTextFit.lensPreset = .custom
                                    model.smartTextFit.safeZone = CameraSafeZone(
                                        widthRatio: model.smartTextFit.safeZone.widthRatio,
                                        heightRatio: model.smartTextFit.safeZone.heightRatio,
                                        verticalOffsetRatio: val
                                    )
                                }
                            ),
                            in: CameraSafeZone.minVerticalOffsetRatio...CameraSafeZone.maxVerticalOffsetRatio
                        )
                        .tint(Color.accentColor)
                        .accessibilityLabel("Lens vertical offset")
                        .accessibilityValue(String(format: "%+d percent", Int((model.smartTextFit.safeZone.verticalOffsetRatio * 100).rounded())))
                    }
                } header: {
                    Text("Smart Text Fit")
                } footer: {
                    Text("Prioritizes line spacing, paragraph spacing, and safe-zone width before adjusting font size so your eyes stay close to the camera lens.")
                }
    }

    @ViewBuilder
    private var fontAndColorsSections: some View {
                Section("Font") {
                    Picker("Family", selection: $model.fontFamily) {
                        ForEach(PromptFontFamily.allCases) { family in
                            Text(family.label)
                                .font(family.swiftUIFont(size: 17))
                                .tag(family)
                        }
                    }

                    Picker("Size", selection: $model.fontSize) {
                        ForEach(PromptFontSize.allCases) { size in
                            Text(size.label).tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Text color") {
                    ColorPresetPicker(selection: $model.textColor)
                }

                Section("Stage directions") {
                    ColorPresetPicker(selection: $model.cueColor)
                    Picker("Brightness", selection: $model.cueBrightness) {
                        ForEach(CueBrightness.allCases) { brightness in
                            Text(brightness.label).tag(brightness)
                        }
                    }
                }
    }

    private var cameraAndAudioRigSection: some View {
                Section {
                    Picker("Resolution", selection: $model.captureResolution) {
                        ForEach(CaptureResolution.allCases) { resolution in
                            Text(resolution.label).tag(resolution)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settingsCaptureResolutionPicker")

                    Picker("Frame rate", selection: $model.captureFrameRate) {
                        ForEach(CaptureFrameRate.allCases) { fps in
                            Text(fps.label).tag(fps)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settingsCaptureFrameRatePicker")

                    Toggle("9:16 social safe zones", isOn: $model.showSocialSafeZones)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsSocialSafeZonesToggle")

                    Toggle("Rule of thirds grid", isOn: $model.showRuleOfThirdsGrid)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsRuleOfThirdsToggle")

                    if model.preferredAudioInputUID != nil {
                        Button("Reset Microphone to Automatic") {
                            model.preferredAudioInputUID = nil
                        }
                        .accessibilityIdentifier("settingsResetAudioInputButton")
                    }
                } header: {
                    Text("Camera & Audio Rig")
                } footer: {
                    Text("Unsupported formats automatically step down per lens without changing your saved preference. Framing guides appear in preview only and are never recorded into video.")
                }
    }

    private var cameraOverlaySection: some View {
                Section("Camera overlay") {
                    HStack {
                        Text("Opacity")
                        Slider(value: $model.overlayOpacity, in: 0.3...0.8, step: 0.05)
                            .tint(Color.accentColor)
                        Text("\(Int(model.overlayOpacity * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 38, alignment: .trailing)
                    }
                }
    }

    private var scriptImportSection: some View {
                Section {
                    Toggle("Split headings into pages", isOn: $model.splitMarkdownOnHeadings)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("settingsSplitMarkdownToggle")

                    if model.splitMarkdownOnHeadings {
                        if dynamicTypeSize.isAccessibilitySize {
                            Picker("Split level", selection: $model.markdownHeadingSplitLevel) {
                                ForEach(MarkdownHeadingSplitLevel.allCases) { level in
                                    Text(level.displayName).tag(level)
                                }
                            }
                            .pickerStyle(.menu)
                            .accessibilityIdentifier("settingsMarkdownSplitLevelPicker")
                        } else {
                            Picker("Split level", selection: $model.markdownHeadingSplitLevel) {
                                ForEach(MarkdownHeadingSplitLevel.allCases) { level in
                                    Text(level.displayName).tag(level)
                                }
                            }
                            .pickerStyle(.segmented)
                            .accessibilityIdentifier("settingsMarkdownSplitLevelPicker")
                        }
                    }
                } header: {
                    Text("Script import")
                } footer: {
                    Text("Applies when importing Markdown (.md) and Word (.docx) files. Also supports Rich Text (.rtf), Plain Text (.txt), PowerPoint (.pptx), and Keynote (.key).")
                }
    }

    private var speechAndSmartFollowSection: some View {
                Section {
                    if locales.isEmpty {
                        HStack {
                            Text("Language")
                            Spacer()
                            ProgressView()
                        }
                        .accessibilityLabel("Loading speech languages")
                    } else {
                        Picker("Language", selection: $model.speechLocaleIdentifier) {
                            ForEach(locales, id: \.identifier) { locale in
                                Text(localizedName(for: locale)).tag(locale.identifier)
                            }
                        }
                    }
                } header: {
                    Text("Speech & Smart Follow")
                } footer: {
                    Text("Smart Follow uses Apple Speech Recognition to recover naturally when you pause, ad-lib, skip, or re-read lines. Classic mode works without microphone or speech access.")
                }
    }

    private var speechSynthesisSection: some View {
                Section {
                    NavigationLink {
                        SpeechSynthesisSettingsView()
                    } label: {
                        Label("Speech Synthesis & Voices", systemImage: "waveform.and.person.filled")
                    }
                    .accessibilityIdentifier("settingsSpeechSynthesisLink")
                } header: {
                    Text("On-Device Speech Synthesis")
                } footer: {
                    Text("Manage verified offline Kokoro voice packs, Apple System Speech fallback, and live cue isolation.")
                }
    }

    private var aboutSection: some View {
                Section("About") {
                    VStack(spacing: 12) {
                        Image("DanteLogo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 100, height: 100)
                            .accessibilityHidden(true)

                        VStack(spacing: 3) {
                            Text(DanteAppLinks.appName)
                                .font(.title3.bold())
                            Text(DanteAppInfo.versionLabel)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Text("A studio-grade teleprompter with Smart Follow speech tracking, creator format presets, and presenter-only camera recording.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .accessibilityElement(children: .combine)

                    AboutLink(
                        title: "Dante for Creators on Mac",
                        subtitle: "Included with Universal Purchase",
                        systemImage: "macbook",
                        destination: DanteAppInfo.macAppStoreURL,
                        accessibilityHint: "Opens Dante for Creators on the App Store"
                    )

                    AboutLink(
                        title: "Privacy Policy",
                        systemImage: "hand.raised.fill",
                        destination: DanteAppLinks.privacyURL
                    )

                    AboutLink(
                        title: "Support",
                        systemImage: "questionmark.circle.fill",
                        destination: DanteAppLinks.supportURL
                    )

                    Button {
                        dismiss()
                        Task { @MainActor in
                            await Task.yield()
                            model.isShowingOnboarding = true
                        }
                    } label: {
                        Label("Creator Setup Guide", systemImage: "sparkles")
                    }
                    .foregroundStyle(.primary)

                    NavigationLink {
                        AcknowledgementsView()
                    } label: {
                        Label("Acknowledgements", systemImage: "doc.text.fill")
                    }
                    .accessibilityHint("Shows open-source licenses and attributions")

                    VStack(spacing: 4) {
                        Text(DanteAppLinks.companyName)
                            .font(.footnote.weight(.medium))
                        Text(DanteAppLinks.copyrightNotice)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .multilineTextAlignment(.center)
                }
    }

    private func localizedName(for locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    private static func bestLocale(in supported: [Locale], matching preferred: Locale) -> Locale? {
        let normalized = preferred.identifier.replacingOccurrences(of: "_", with: "-").lowercased()
        if let exact = supported.first(where: {
            $0.identifier.replacingOccurrences(of: "_", with: "-").lowercased() == normalized
        }) {
            return exact
        }
        let language = preferred.language.languageCode?.identifier
        return supported.first(where: { $0.language.languageCode?.identifier == language })
            ?? supported.first(where: { $0.identifier == "en-US" })
            ?? supported.first
    }
}

enum DanteAppInfo {
    static let macAppStoreURL = DanteAppLinks.appStoreURL

    static var versionLabel: String {
        versionLabel(from: Bundle.main.infoDictionary ?? [:])
    }

    static func versionLabel(from infoDictionary: [String: Any]) -> String {
        guard let version = infoDictionary["CFBundleShortVersionString"] as? String,
              !version.isEmpty else {
            return "Version unknown"
        }
        guard let build = infoDictionary["CFBundleVersion"] as? String,
              !build.isEmpty else {
            return "Version \(version)"
        }
        return "Version \(version) (\(build))"
    }
}

private struct AboutLink: View {
    let title: String
    let subtitle: String?
    let systemImage: String
    let destination: URL
    let accessibilityHint: String

    init(
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        destination: URL,
        accessibilityHint: String = "Opens in your browser"
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.destination = destination
        self.accessibilityHint = accessibilityHint
    }

    var body: some View {
        Link(destination: destination) {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                        if let subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: systemImage)
                }
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
        .accessibilityHint(accessibilityHint)
    }
}

private struct ColorPresetPicker: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var selection: PromptColorPreset

    var body: some View {
        HStack(spacing: 8) {
            ForEach(PromptColorPreset.allCases) { preset in
                Button {
                    selection = preset
                } label: {
                    ZStack {
                        Circle()
                            .fill(preset.color)
                            .frame(width: 28, height: 28)
                            .overlay {
                                Circle()
                                    .strokeBorder(
                                        colorScheme == .light
                                            ? Color.black.opacity(preset == .white ? 0.28 : 0.12)
                                            : Color.white.opacity(0.18),
                                        lineWidth: 1
                                    )
                            }
                        if selection == preset {
                            Circle()
                                .stroke(colorScheme == .light ? Color.primary : Color.white, lineWidth: 2)
                                .frame(width: 36, height: 36)
                        }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(preset.label)
                .accessibilityAddTraits(selection == preset ? .isSelected : [])
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Dante Cloud Section (iOS Settings → Connections)

struct DanteCloudSettingsSectionIOS: View {
    @Environment(\.openURL) private var openURL
    @Bindable var model: AppModel
    let tokenStore: any DanteCloudTokenStoring

    private static let fallbackApprovalURLString = "https://creators.usedante.app/app/security#device-auth"

    @State private var deviceClient: BetterAuthDeviceClient
    @State private var activeAttemptID: UUID?
    @State private var storedSession: DanteCloudAuthSession?
    @State private var activeUserCode: String?
    @State private var activeApprovalURL: URL?
    @State private var isRequestingCode = false
    @State private var isPollingApproval = false
    @State private var copiedCode = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var authTask: Task<Void, Never>?
    @State private var resetTask: Task<Void, Never>?

    init(
        model: AppModel,
        tokenStore: any DanteCloudTokenStoring = DanteCloudKeychainStore.shared,
        deviceClient: BetterAuthDeviceClient = BetterAuthDeviceClient()
    ) {
        self.model = model
        self.tokenStore = tokenStore
        _deviceClient = State(initialValue: deviceClient)
    }

    var body: some View {
        let ndaPolicy = model.effectiveEnterpriseNDAPolicy

        Section {
            if let session = storedSession {
                LabeledContent("Account") {
                    Text(session.userEmail ?? "Signed In")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                LabeledContent("Status") {
                    let needsReauth = session.isExpired() && !session.canRefresh()
                    Label(
                        needsReauth ? "Session Expired" : "Signed In",
                        systemImage: needsReauth ? "exclamationmark.circle.fill" : "checkmark.shield.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(needsReauth ? .orange : .green)
                }

                Button(role: .destructive) {
                    signOut()
                } label: {
                    Label("Sign Out of Dante Cloud", systemImage: "rectangle.portrait.and.arrow.right")
                }
                .accessibilityIdentifier("iosSettingsDanteCloudSignOutButton")
            } else {
                LabeledContent("Status") {
                    Text(isPollingApproval ? "Awaiting Approval" : "Signed Out")
                        .font(.caption)
                        .foregroundStyle(isPollingApproval ? .orange : .secondary)
                }

                if let userCode = activeUserCode {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(userCode)
                                .font(.title3.weight(.semibold).monospaced())
                            Spacer()
                            Button {
                                #if canImport(UIKit)
                                UIPasteboard.general.setItems(
                                    [[UIPasteboard.typeAutomatic: userCode]],
                                    options: [
                                        .localOnly: true,
                                        .expirationDate: Date().addingTimeInterval(300)
                                    ]
                                )
                                #endif
                                copiedCode = true
                            } label: {
                                Label(copiedCode ? "Copied" : "Copy", systemImage: copiedCode ? "checkmark" : "doc.on.doc")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        HStack(spacing: 8) {
                            Button {
                                openApprovalPage()
                            } label: {
                                Label("Open Approval Page", systemImage: "safari")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button("Cancel", role: .cancel) {
                                cancelDeviceAuthorization()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                } else {
                    Button {
                        beginDeviceCodeSignIn()
                    } label: {
                        HStack {
                            if isRequestingCode {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "key.horizontal")
                            }
                            Text(isRequestingCode ? "Requesting Device Code…" : "Sign in with 6-Character Device Code")
                        }
                    }
                    .disabled(isRequestingCode)
                    .accessibilityIdentifier("iosSettingsDanteCloudSignInButton")
                }
            }

            Toggle("Cloud Script Sync (Opt-In)", isOn: $model.cloudSyncEnabled)
                .tint(Color.accentColor)
                .accessibilityIdentifier("iosSettingsDanteCloudSyncToggle")

            Toggle("Enforce Local-Only Media (Enterprise NDA)", isOn: $model.enterpriseNDALocalOnly)
                .tint(Color.accentColor)
                .accessibilityIdentifier("iosSettingsEnterpriseNDAToggle")

            LabeledContent("Enterprise NDA") {
                Label(
                    ndaPolicy.shieldStatusLabel,
                    systemImage: ndaPolicy.localOnlyNDAMode ? "lock.shield.fill" : "shield"
                )
                .font(.caption)
                .foregroundStyle(ndaPolicy.localOnlyNDAMode ? .green : .secondary)
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
            }
            .accessibilityIdentifier("iosSettingsEnterpriseNDABadge")

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Dante Cloud")
        } footer: {
            Text("Off by default. Session tokens are stored exclusively in device-only Apple Keychain. Local Scripts stored on this device are never deleted when you sign out.")
        }
        .onAppear {
            storedSession = try? tokenStore.loadSession()
        }
        .onDisappear {
            cancelDeviceAuthorization()
        }
    }

    private func openApprovalPage() {
        if let url = activeApprovalURL ?? URL(string: Self.fallbackApprovalURLString) {
            openURL(url)
        }
    }

    private static func resolvedApprovalURL(from response: DeviceAuthCodeResponse) -> URL? {
        if let verified = BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(response.verificationURI),
           var components = URLComponents(url: verified, resolvingAgainstBaseURL: false) {
            if components.path == "/app/security" {
                components.fragment = "device-auth"
            }
            if let urlWithFragment = components.url {
                return urlWithFragment
            }
            return verified
        }
        return URL(string: fallbackApprovalURLString)
    }

    private func beginDeviceCodeSignIn() {
        let attemptID = UUID()
        activeAttemptID = attemptID
        resetTask?.cancel()
        resetTask = nil
        authTask?.cancel()
        authTask = nil

        errorMessage = nil
        statusMessage = nil
        activeUserCode = nil
        activeApprovalURL = nil
        isPollingApproval = false
        copiedCode = false
        isRequestingCode = true

        let client = deviceClient
        let store = tokenStore

        authTask = Task { @MainActor in
            do {
                await client.reset()
                guard activeAttemptID == attemptID, !Task.isCancelled else { return }

                let codeResponse = try await client.requestDeviceCode()
                guard activeAttemptID == attemptID, !Task.isCancelled else { return }

                let approvalURL = Self.resolvedApprovalURL(from: codeResponse)
                let displayCode = codeResponse.normalizedUserCode

                isRequestingCode = false
                isPollingApproval = true
                activeUserCode = displayCode
                activeApprovalURL = approvalURL
                statusMessage = "Approve \(displayCode) at creators.usedante.app/app/security#device-auth."
                if let approvalURL {
                    openURL(approvalURL)
                }

                let envelope = try await client.pollUntilAuthorized()
                guard activeAttemptID == attemptID, !Task.isCancelled else { return }

                let session = DanteCloudAuthSession(envelope: envelope)
                try store.saveSession(session)

                storedSession = session
                activeUserCode = nil
                activeApprovalURL = nil
                isPollingApproval = false
                isRequestingCode = false
                copiedCode = false
                authTask = nil
                activeAttemptID = nil
                errorMessage = nil
                statusMessage = "Signed in. Session saved securely in device-only Apple Keychain."
            } catch is CancellationError {
                guard activeAttemptID == attemptID else { return }
                await client.reset()
                guard activeAttemptID == attemptID else { return }
                isRequestingCode = false
                isPollingApproval = false
                activeUserCode = nil
                activeApprovalURL = nil
                copiedCode = false
                authTask = nil
                activeAttemptID = nil
            } catch {
                guard activeAttemptID == attemptID else { return }
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    await client.reset()
                    guard activeAttemptID == attemptID else { return }
                    isRequestingCode = false
                    isPollingApproval = false
                    activeUserCode = nil
                    activeApprovalURL = nil
                    copiedCode = false
                    authTask = nil
                    activeAttemptID = nil
                    return
                }
                await client.reset()
                guard activeAttemptID == attemptID, !Task.isCancelled else { return }
                isRequestingCode = false
                isPollingApproval = false
                activeUserCode = nil
                activeApprovalURL = nil
                copiedCode = false
                authTask = nil
                activeAttemptID = nil
                statusMessage = nil
                errorMessage = "Could not complete Dante Cloud sign-in. Please try again."
            }
        }
    }

    private func cancelDeviceAuthorization() {
        let wasActive = activeAttemptID != nil || authTask != nil || isRequestingCode || isPollingApproval
        activeAttemptID = nil
        authTask?.cancel()
        authTask = nil
        resetTask?.cancel()
        resetTask = nil
        isRequestingCode = false
        isPollingApproval = false
        activeUserCode = nil
        activeApprovalURL = nil
        copiedCode = false
        guard wasActive else { return }
        let client = deviceClient
        resetTask = Task { @MainActor in
            guard !Task.isCancelled, activeAttemptID == nil else { return }
            await client.reset()
            guard !Task.isCancelled, activeAttemptID == nil else { return }
            resetTask = nil
        }
    }

    private func signOut() {
        cancelDeviceAuthorization()
        errorMessage = nil
        let loadedSession = try? tokenStore.loadSession()
        let existingToken = loadedSession?.refreshToken
            ?? loadedSession?.accessToken
            ?? storedSession?.refreshToken
            ?? storedSession?.accessToken
        do {
            try tokenStore.clearSession()
            storedSession = nil
            model.cloudSyncEnabled = false
            statusMessage = "Signed out. Local Scripts stored on this device are never deleted."
            if let token = existingToken, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let client = deviceClient
                Task {
                    await client.signOut(accessToken: token)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
