//
//  NotchSettings.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import Foundation
import SwiftUI

// MARK: - Font Size Preset

enum FontSizePreset: String, CaseIterable, Identifiable {
    case xs, sm, lg, xl

    var id: String { rawValue }

    var label: String {
        switch self {
        case .xs: return "XS"
        case .sm: return "SM"
        case .lg: return "LG"
        case .xl: return "XL"
        }
    }

    var pointSize: CGFloat {
        switch self {
        case .xs: return 14
        case .sm: return 16
        case .lg: return 20
        case .xl: return 24
        }
    }

    static func exactMatch(for pointSize: CGFloat) -> FontSizePreset? {
        allCases.first { abs($0.pointSize - pointSize) < 0.5 }
    }

    static func closest(to pointSize: CGFloat) -> FontSizePreset {
        allCases.min { abs($0.pointSize - pointSize) < abs($1.pointSize - pointSize) } ?? .lg
    }
}

// MARK: - Font Family Preset

enum FontFamilyPreset: String, CaseIterable, Identifiable {
    case sans, serif, mono, dyslexia

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sans:     return "Sans"
        case .serif:    return "Serif"
        case .mono:     return "Mono"
        case .dyslexia: return "Dyslexia"
        }
    }

    var sampleText: String {
        switch self {
        case .sans:     return "Aa"
        case .serif:    return "Aa"
        case .mono:     return "Aa"
        case .dyslexia: return "Aa"
        }
    }

    func font(size: CGFloat, weight: NSFont.Weight = .semibold) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        let descriptor = base.fontDescriptor
        switch self {
        case .sans:
            return base
        case .serif:
            if let designed = descriptor.withDesign(.serif) {
                return NSFont(descriptor: designed, size: size) ?? base
            }
            return base
        case .mono:
            if let designed = descriptor.withDesign(.monospaced) {
                return NSFont(descriptor: designed, size: size) ?? base
            }
            return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        case .dyslexia:
            if let dyslexicFont = NSFont(name: "OpenDyslexicThree-Regular", size: size)
                ?? NSFont(name: "OpenDyslexic3", size: size) {
                return dyslexicFont
            }
            // Fallback to rounded system font if OpenDyslexic not available
            if let designed = descriptor.withDesign(.rounded) {
                return NSFont(descriptor: designed, size: size) ?? base
            }
            return base
        }
    }

    /// Bold/heavy emphasis font matching the active family. Keeps OpenDyslexic3 intact
    /// (differentiated via emphasis color & subtle stroke) since only Regular is bundled.
    func emphasizedFont(size: CGFloat) -> NSFont {
        switch self {
        case .sans, .serif, .mono:
            return font(size: size, weight: .heavy)
        case .dyslexia:
            return font(size: size, weight: .bold)
        }
    }
}

// MARK: - Font Color Preset

enum FontColorPreset: String, CaseIterable, Identifiable {
    case white, yellow, green, blue, pink, orange

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .white:  return .white
        case .yellow: return Color(red: 1.0, green: 0.84, blue: 0.04)
        case .green:  return Color(red: 0.2, green: 0.84, blue: 0.29)
        case .blue:   return Color(red: 0.31, green: 0.55, blue: 1.0)
        case .pink:   return Color(red: 1.0, green: 0.38, blue: 0.57)
        case .orange: return Color(red: 1.0, green: 0.62, blue: 0.04)
        }
    }

    var label: String {
        switch self {
        case .white:  return "White"
        case .yellow: return "Yellow"
        case .green:  return "Green"
        case .blue:   return "Blue"
        case .pink:   return "Pink"
        case .orange: return "Orange"
        }
    }

    var cssColor: String {
        switch self {
        case .white:  return "#ffffff"
        case .yellow: return "rgb(255,214,10)"
        case .green:  return "rgb(51,214,74)"
        case .blue:   return "rgb(79,140,255)"
        case .pink:   return "rgb(255,97,145)"
        case .orange: return "rgb(255,158,10)"
        }
    }

    var hexString: String {
        switch self {
        case .white:  return "#FFFFFF"
        case .yellow: return "#FFD60A"
        case .green:  return "#33D64A"
        case .blue:   return "#4F8CFF"
        case .pink:   return "#FF6191"
        case .orange: return "#FF9E0A"
        }
    }
}

// MARK: - Cue Brightness

enum CueBrightness: String, CaseIterable, Identifiable {
    case dim, low, medium, bright

    var id: String { rawValue }

    var label: String {
        switch self {
        case .dim:    return "Dim"
        case .low:    return "Low"
        case .medium: return "Medium"
        case .bright: return "Bright"
        }
    }

    /// Opacity for unread annotations
    var unreadOpacity: Double {
        switch self {
        case .dim:    return 0.2
        case .low:    return 0.35
        case .medium: return 0.5
        case .bright: return 0.8
        }
    }

    /// Opacity for already-read annotations
    var readOpacity: Double {
        switch self {
        case .dim:    return 0.5
        case .low:    return 0.6
        case .medium: return 0.7
        case .bright: return 1.0
        }
    }
}

// MARK: - Overlay Mode

enum OverlayMode: String, CaseIterable, Identifiable {
    case pinned, floating, fullscreen

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pinned:     return "Pinned to Notch"
        case .floating:   return "Floating Window"
        case .fullscreen: return "Fullscreen"
        }
    }

    var description: String {
        switch self {
        case .pinned:     return "Anchored below the notch at the top of your screen."
        case .floating:   return "A draggable window you can place anywhere. Always on top."
        case .fullscreen: return "Fullscreen teleprompter on the selected display. Press Esc to stop."
        }
    }

    var icon: String {
        switch self {
        case .pinned:     return "rectangle.topthird.inset.filled"
        case .floating:   return "macwindow.on.rectangle"
        case .fullscreen: return "rectangle.fill"
        }
    }
}

// MARK: - Notch Display Mode

enum NotchDisplayMode: String, CaseIterable, Identifiable {
    case followMouse, fixedDisplay

    var id: String { rawValue }

    var label: String {
        switch self {
        case .followMouse:  return "Follow Mouse"
        case .fixedDisplay: return "Fixed Display"
        }
    }

    var description: String {
        switch self {
        case .followMouse:  return "The notch moves to whichever display your mouse is on."
        case .fixedDisplay: return "The notch stays on the selected display."
        }
    }
}

// MARK: - External Display Mode

enum ExternalDisplayMode: String, CaseIterable, Identifiable {
    case off, teleprompter, mirror

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off:          return "Off"
        case .teleprompter: return "Teleprompter"
        case .mirror:       return "Mirror"
        }
    }

    var description: String {
        switch self {
        case .off:          return "No external display output."
        case .teleprompter: return "Fullscreen teleprompter on the selected display."
        case .mirror:       return "Horizontally flipped for use with a prompter mirror rig."
        }
    }
}

// MARK: - Mirror Axis

enum MirrorAxis: String, CaseIterable, Identifiable {
    case horizontal, vertical, both

    var id: String { rawValue }

    var label: String {
        switch self {
        case .horizontal: return "Horizontal"
        case .vertical:   return "Vertical"
        case .both:       return "Both"
        }
    }

    var description: String {
        switch self {
        case .horizontal: return "Flipped left-to-right. Standard for prompter mirror rigs."
        case .vertical:   return "Flipped top-to-bottom."
        case .both:       return "Flipped on both axes (rotated 180°)."
        }
    }

    var scaleX: CGFloat {
        switch self {
        case .horizontal, .both: return -1
        case .vertical: return 1
        }
    }

    var scaleY: CGFloat {
        switch self {
        case .vertical, .both: return -1
        case .horizontal: return 1
        }
    }
}

// MARK: - Listening Mode

enum ListeningMode: String, CaseIterable, Identifiable {
    case wordTracking, classic, silencePaused

    var id: String { rawValue }

    var label: String {
        switch self {
        case .classic:        return "Classic Auto-Scroll"
        case .silencePaused:  return "Voice-Activated"
        case .wordTracking:   return "Smart Follow"
        }
    }

    var description: String {
        switch self {
        case .classic:        return "Fixed-pace scrolling without microphone."
        case .silencePaused:  return "Scrolls while you speak, pauses when you're silent."
        case .wordTracking:   return "Voice-synced scrolling that tracks each word you say in real time."
        }
    }

    var icon: String {
        switch self {
        case .classic:        return "arrow.down.circle"
        case .silencePaused:  return "waveform.circle"
        case .wordTracking:   return "text.word.spacing"
        }
    }
}

// MARK: - Speech Engine

enum SpeechEngine: String, CaseIterable, Identifiable {
    case apple, local

    var id: String { rawValue }

    var label: String {
        switch self {
        case .apple: return "Apple Speech"
        case .local: return "Local Model"
        }
    }

    var description: String {
        switch self {
        case .apple:
            return "Uses macOS speech recognition. Audio may be processed by Apple."
        case .local:
            return "Runs a custom speech model on this Mac. Audio never leaves the device."
        }
    }
}

// MARK: - Reading Position

enum ReadingPosition: String, CaseIterable, Identifiable {
    case centered, nearTop

    var id: String { rawValue }

    var label: String {
        switch self {
        case .centered: return "Centered"
        case .nearTop:  return "Near Top"
        }
    }
}

// MARK: - Settings

@Observable
class NotchSettings {
    static let shared = NotchSettings()

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let notifyServices: Bool
    @ObservationIgnored private var isSyncingFontSize = false

    var notchWidth: CGFloat {
        didSet { defaults.set(Double(notchWidth), forKey: "notchWidth") }
    }
    var textAreaHeight: CGFloat {
        didSet { defaults.set(Double(textAreaHeight), forKey: "textAreaHeight") }
    }

    var speechLocale: String {
        didSet { defaults.set(speechLocale, forKey: "speechLocale") }
    }

    var fontSizePreset: FontSizePreset {
        didSet {
            defaults.set(fontSizePreset.rawValue, forKey: "fontSizePreset")
            if !isSyncingFontSize {
                isSyncingFontSize = true
                teleprompterFontSize = fontSizePreset.pointSize
                isSyncingFontSize = false
            }
        }
    }

    /// Fine-grained teleprompter point size (`12...48` pt), synced with `fontSizePreset`.
    var teleprompterFontSize: CGFloat {
        didSet {
            let clamped = Self.clampedFontSize(teleprompterFontSize)
            if clamped != teleprompterFontSize {
                teleprompterFontSize = clamped
                return
            }
            defaults.set(Double(clamped), forKey: "teleprompterFontSize")
            if !isSyncingFontSize {
                isSyncingFontSize = true
                fontSizePreset = FontSizePreset.closest(to: clamped)
                isSyncingFontSize = false
            }
        }
    }

    /// Script editor writing text size (`12...28` pt).
    var editorFontSize: CGFloat {
        didSet {
            let clamped = Self.clampedEditorFontSize(editorFontSize)
            if clamped != editorFontSize {
                editorFontSize = clamped
                return
            }
            defaults.set(Double(clamped), forKey: "dante.mac.editorFontSize")
        }
    }

    var fontFamilyPreset: FontFamilyPreset {
        didSet { defaults.set(fontFamilyPreset.rawValue, forKey: "fontFamilyPreset") }
    }

    var fontColorPreset: FontColorPreset {
        didSet { defaults.set(fontColorPreset.rawValue, forKey: "fontColorPreset") }
    }

    var cueColorPreset: FontColorPreset {
        didSet { defaults.set(cueColorPreset.rawValue, forKey: "cueColorPreset") }
    }

    var cueBrightness: CueBrightness {
        didSet { defaults.set(cueBrightness.rawValue, forKey: "cueBrightness") }
    }

    var overlayMode: OverlayMode {
        didSet { defaults.set(overlayMode.rawValue, forKey: "overlayMode") }
    }

    var notchDisplayMode: NotchDisplayMode {
        didSet { defaults.set(notchDisplayMode.rawValue, forKey: "notchDisplayMode") }
    }

    var pinnedScreenID: UInt32 {
        didSet { defaults.set(Int(pinnedScreenID), forKey: "pinnedScreenID") }
    }

    /// Minimum floating-glass dark scrim opacity (0.55 guarantees >= 4.5:1 WCAG AA contrast over pure white desktops).
    static let minGlassScrimOpacity: Double = 0.55
    /// Maximum pinned-overlay transparency (0.55 guarantees >= 45% dark scrim over blur for WCAG AA contrast).
    static let maxOverlayTransparencyOpacity: Double = 0.55

    var floatingGlassEffect: Bool {
        didSet { defaults.set(floatingGlassEffect, forKey: "floatingGlassEffect") }
    }

    var glassOpacity: Double {
        didSet {
            let clamped = min(0.85, max(Self.minGlassScrimOpacity, glassOpacity))
            if glassOpacity != clamped {
                glassOpacity = clamped
                return
            }
            defaults.set(glassOpacity, forKey: "glassOpacity")
        }
    }

    var overlayTransparency: Bool {
        didSet { defaults.set(overlayTransparency, forKey: "overlayTransparency") }
    }

    var overlayTransparencyOpacity: Double {
        didSet {
            let clamped = min(Self.maxOverlayTransparencyOpacity, max(0.05, overlayTransparencyOpacity))
            if overlayTransparencyOpacity != clamped {
                overlayTransparencyOpacity = clamped
                return
            }
            defaults.set(overlayTransparencyOpacity, forKey: "overlayTransparencyOpacity")
        }
    }

    var followCursorWhenUndocked: Bool {
        didSet { defaults.set(followCursorWhenUndocked, forKey: "followCursorWhenUndocked") }
    }

    var externalDisplayMode: ExternalDisplayMode {
        didSet { defaults.set(externalDisplayMode.rawValue, forKey: "externalDisplayMode") }
    }

    var externalScreenID: UInt32 {
        didSet { defaults.set(Int(externalScreenID), forKey: "externalScreenID") }
    }

    var mirrorAxis: MirrorAxis {
        didSet { defaults.set(mirrorAxis.rawValue, forKey: "mirrorAxis") }
    }

    /// Warm low-blue luminance filter that reduces 450 nm LED lens flare on Elgato and beamsplitter glass rigs.
    var elgatoAntiBlueFlareEnabled: Bool {
        didSet { defaults.set(elgatoAntiBlueFlareEnabled, forKey: "dante.mac.elgatoAntiBlueFlareEnabled") }
    }

    /// Automatically re-attaches the external prompter panel after DisplayLink USB reconnects or macOS sleep/wake.
    var elgatoAutoRecoverDisplayLink: Bool {
        didSet { defaults.set(elgatoAutoRecoverDisplayLink, forKey: "dante.mac.elgatoAutoRecoverDisplayLink") }
    }

    /// Applies Dante's one-click Elgato Prompter Software Brain configuration:
    /// horizontal mirror output, warm anti-blue-flare tint, DisplayLink auto-recovery,
    /// tight eye-line margins, and Smart Follow voice tracking (offline ASR when installed).
    func applyElgatoPrompterSoftwareBrain(
        displayID: UInt32,
        model: ElgatoPrompterHardwareModel = .prompter9Inch,
        preferOfflineASR: Bool = true
    ) {
        let profile = ElgatoPrompterOpticalProfile.recommended(for: model)
        externalDisplayMode = .mirror
        mirrorAxis = .horizontal
        if displayID != 0 {
            externalScreenID = displayID
        }
        elgatoAntiBlueFlareEnabled = profile.antiBlueFlareEnabled
        elgatoAutoRecoverDisplayLink = profile.autoRecoverDisplayLink
        readingMarginPercent = ReadingErgonomicsBounds.clampMargin(profile.eyeLineMarginPercent)
        listeningMode = .wordTracking
        keepScreenAwake = true
        if preferOfflineASR && !localModelFilename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            speechEngine = .local
        }
    }

    var listeningMode: ListeningMode {
        didSet { defaults.set(listeningMode.rawValue, forKey: "listeningMode") }
    }

    /// Which speech recognition engine drives Word Tracking.
    var speechEngine: SpeechEngine {
        didSet { defaults.set(speechEngine.rawValue, forKey: "speechEngine") }
    }

    /// Filename of the selected custom model inside the local models directory.
    var localModelFilename: String {
        didSet { defaults.set(localModelFilename, forKey: "localModelFilename") }
    }

    /// Words per second for classic and silence-paused modes
    var scrollSpeed: Double {
        didSet { defaults.set(scrollSpeed, forKey: "scrollSpeed") }
    }

    var hideFromScreenShare: Bool {
        didSet {
            defaults.set(hideFromScreenShare, forKey: "hideFromScreenShare")
            if notifyServices {
                Task { @MainActor in
                    TextreamService.shared.overlayController.syncActivePanelSharingType()
                }
            }
        }
    }

    var showElapsedTime: Bool {
        didSet { defaults.set(showElapsedTime, forKey: "showElapsedTime") }
    }

    var keepScreenAwake: Bool {
        didSet {
            defaults.set(keepScreenAwake, forKey: "keepScreenAwake")
            if notifyServices {
                let enabled = keepScreenAwake
                Task { @MainActor in
                    TextreamService.shared.updateKeepAwakeActivity(enabled: enabled)
                }
            }
        }
    }

    var readingPosition: ReadingPosition {
        didSet { defaults.set(readingPosition.rawValue, forKey: "readingPosition") }
    }

    var showParagraphDividers: Bool {
        didSet { defaults.set(showParagraphDividers, forKey: "showParagraphDividers") }
    }

    var showLastSpokenWords: Bool {
        didSet { defaults.set(showLastSpokenWords, forKey: "showLastSpokenWords") }
    }

    /// Displays subtle phonetic pronunciation guides above matched dictionary terms in teleprompter overlays (`#39`).
    var showPhoneticHints: Bool {
        didSet { defaults.set(showPhoneticHints, forKey: "dante.mac.showPhoneticHints") }
    }

    var selectedMicUID: String {
        didSet { defaults.set(selectedMicUID, forKey: "selectedMicUID") }
    }

    var autoNextPage: Bool {
        didSet { defaults.set(autoNextPage, forKey: "autoNextPage") }
    }

    var autoNextPageDelay: Int {
        didSet { defaults.set(autoNextPageDelay, forKey: "autoNextPageDelay") }
    }

    var fullscreenScreenID: UInt32 {
        didSet { defaults.set(Int(fullscreenScreenID), forKey: "fullscreenScreenID") }
    }

    var browserServerEnabled: Bool {
        didSet {
            defaults.set(browserServerEnabled, forKey: "browserServerEnabled")
            if notifyServices {
                Task { @MainActor in
                    TextreamService.shared.updateBrowserServer()
                }
            }
        }
    }

    var browserServerPort: UInt16 {
        didSet { defaults.set(Int(browserServerPort), forKey: "browserServerPort") }
    }

    var directorModeEnabled: Bool {
        didSet {
            defaults.set(directorModeEnabled, forKey: "directorModeEnabled")
            if notifyServices {
                Task { @MainActor in
                    TextreamService.shared.updateDirectorServer()
                }
            }
        }
    }

    var directorServerPort: UInt16 {
        didSet { defaults.set(Int(directorServerPort), forKey: "directorServerPort") }
    }

    var appAppearance: AppAppearance {
        didSet {
            defaults.set(appAppearance.rawValue, forKey: "dante.mac.appAppearance")
            if notifyServices {
                let targetAppearance = appAppearance
                Task { @MainActor in
                    targetAppearance.applyToApplication()
                }
            }
        }
    }

    var hasDismissedSetupChecklist: Bool {
        didSet { defaults.set(hasDismissedSetupChecklist, forKey: "dante.mac.dismissedSetupChecklist") }
    }

    var hasCompletedFirstSession: Bool {
        didSet { defaults.set(hasCompletedFirstSession, forKey: "dante.mac.completedFirstSession") }
    }

    var smartRetakeEnabled: Bool {
        didSet { defaults.set(smartRetakeEnabled, forKey: "dante.mac.smartRetakeEnabled") }
    }

    var showPacingCoach: Bool {
        didSet { defaults.set(showPacingCoach, forKey: "dante.mac.showPacingCoach") }
    }

    /// Personal calibrated natural speaking pace (WPM), nil until calibrated.
    var calibratedBaselineWPM: Int? {
        didSet {
            if let value = calibratedBaselineWPM {
                let clamped = ScriptMetrics.clampedWPM(value)
                if clamped != value {
                    calibratedBaselineWPM = clamped
                    return
                }
            }
            if isApplyingSyncedCalibration {
                return
            }
            if calibratedBaselineWPM == nil && oldValue == nil {
                return
            }
            let nextTimestamp = SyncedPaceCalibration.nextMonotonicTimestamp(after: calibratedBaselineUpdatedAt)
            calibratedBaselineUpdatedAt = nextTimestamp
            PaceCalibrationPolicy.storePreference(
                SyncedPaceCalibration(baselineWPM: calibratedBaselineWPM, updatedAt: nextTimestamp),
                in: defaults,
                valueKey: Self.calibratedBaselineWPMKey,
                updatedAtKey: Self.calibratedBaselineUpdatedAtKey
            )
        }
    }

    private(set) var calibratedBaselineUpdatedAt: Date?
    @ObservationIgnored private var isApplyingSyncedCalibration = false

    var paceCalibrationPreference: SyncedPaceCalibration? {
        guard let updatedAt = calibratedBaselineUpdatedAt else { return nil }
        return SyncedPaceCalibration(baselineWPM: calibratedBaselineWPM, updatedAt: updatedAt)
    }

    var effectiveBaselineWPM: Int {
        PaceCalibrationPolicy.effectiveBaselineWPM(calibrated: calibratedBaselineWPM)
    }

    var hasCalibratedPace: Bool {
        calibratedBaselineWPM != nil
    }

    func effectiveTargetWPM(for preset: CreatorPreset?) -> Int {
        CreatorPreset.effectiveTargetWPM(for: preset?.id, baseline: calibratedBaselineWPM)
    }

    func effectiveTargetWPM(for presetID: CreatorPresetID?) -> Int {
        CreatorPreset.effectiveTargetWPM(for: presetID, baseline: calibratedBaselineWPM)
    }

    /// Saves or resets the creator's personal baseline WPM and updates Classic auto-scroll speed
    /// when `scrollSpeed` has not been manually customized away from the previous default.
    @discardableResult
    func applyCalibratedBaselineWPM(
        _ newBaselineWPM: Int?,
        activePresetID: CreatorPresetID?
    ) -> Int? {
        let previous = calibratedBaselineWPM
        calibratedBaselineWPM = newBaselineWPM
        scrollSpeed = PaceCalibrationPolicy.updatedScrollSpeed(
            current: scrollSpeed,
            activePresetID: activePresetID,
            previousBaselineWPM: previous,
            newBaselineWPM: calibratedBaselineWPM
        )
        return previous
    }

    /// Applies a CloudKit-synced personal pace preference if it wins LWW over local state.
    @discardableResult
    func applySyncedPaceCalibration(
        _ synced: SyncedPaceCalibration,
        activePresetID: CreatorPresetID?
    ) -> (changed: Bool, previousBaselineWPM: Int?) {
        let merged = SyncedPaceCalibration.merge(local: paceCalibrationPreference, remote: synced)
        guard let merged, !SyncedPaceCalibration.isSyncEquivalent(merged, paceCalibrationPreference) else {
            return (false, calibratedBaselineWPM)
        }
        let previous = calibratedBaselineWPM
        isApplyingSyncedCalibration = true
        calibratedBaselineWPM = merged.baselineWPM
        calibratedBaselineUpdatedAt = merged.updatedAt
        isApplyingSyncedCalibration = false
        PaceCalibrationPolicy.storePreference(
            merged,
            in: defaults,
            valueKey: Self.calibratedBaselineWPMKey,
            updatedAtKey: Self.calibratedBaselineUpdatedAtKey
        )
        if previous != calibratedBaselineWPM {
            scrollSpeed = PaceCalibrationPolicy.updatedScrollSpeed(
                current: scrollSpeed,
                activePresetID: activePresetID,
                previousBaselineWPM: previous,
                newBaselineWPM: calibratedBaselineWPM
            )
            return (true, previous)
        }
        return (false, previous)
    }

    static let calibratedBaselineWPMKey = "dante.mac.calibratedBaselineWPM"
    static let calibratedBaselineUpdatedAtKey = "dante.mac.calibratedBaselineUpdatedAt"

    var iCloudSyncEnabled: Bool {
        didSet {
            if iCloudSyncEnabled && enterpriseNDALocalOnly {
                iCloudSyncEnabled = false
                return
            }
            defaults.set(iCloudSyncEnabled, forKey: "dante.mac.iCloudSyncEnabled")
            if iCloudSyncEnabled && cloudSyncEnabled {
                cloudSyncEnabled = false
            }
        }
    }

    var lanScriptSyncEnabled: Bool {
        didSet {
            defaults.set(lanScriptSyncEnabled, forKey: "dante.mac.lanScriptSyncEnabled")
            if notifyServices {
                Task { @MainActor in
                    TextreamService.shared.updateDirectorServer()
                }
            }
        }
    }

    var obsWebSocketEnabled: Bool {
        didSet {
            defaults.set(obsWebSocketEnabled, forKey: "dante.mac.obsWebSocketEnabled")
            if notifyServices {
                Task { @MainActor in
                    TextreamService.shared.updateOBSConnection()
                }
            }
        }
    }

    var obsHost: String {
        didSet { defaults.set(obsHost, forKey: "dante.mac.obsHost") }
    }

    var obsPort: UInt16 {
        didSet { defaults.set(Int(obsPort), forKey: "dante.mac.obsPort") }
    }

    var obsPassword: String {
        didSet { defaults.set(obsPassword, forKey: "dante.mac.obsPassword") }
    }

    var obsAutoStartTeleprompter: Bool {
        didSet { defaults.set(obsAutoStartTeleprompter, forKey: "dante.mac.obsAutoStartTeleprompter") }
    }

    var obsAutoStopTeleprompter: Bool {
        didSet { defaults.set(obsAutoStopTeleprompter, forKey: "dante.mac.obsAutoStopTeleprompter") }
    }

    var synthesisVoiceID: String {
        didSet { defaults.set(synthesisVoiceID, forKey: "dante.mac.synthesisVoiceID") }
    }

    var appleSynthesisVoiceID: String {
        didSet { defaults.set(appleSynthesisVoiceID, forKey: "dante.mac.appleSynthesisVoiceID") }
    }

    var preferredSynthesisProvider: String {
        didSet { defaults.set(preferredSynthesisProvider, forKey: "dante.mac.preferredSynthesisProvider") }
    }

    var synthesisSpeakingRate: Double {
        didSet { defaults.set(synthesisSpeakingRate, forKey: "dante.mac.synthesisSpeakingRate") }
    }

    var allowDirectorSpokenCues: Bool {
        didSet {
            defaults.set(allowDirectorSpokenCues, forKey: "dante.mac.allowDirectorSpokenCues")
            if notifyServices {
                AudioRoutingCoordinator.shared.livePrivateCuesOptIn = allowDirectorSpokenCues
            }
        }
    }

    var screenCaptureCueDisclosureAccepted: Bool {
        didSet {
            defaults.set(screenCaptureCueDisclosureAccepted, forKey: "dante.mac.screenCaptureCueDisclosureAccepted")
            if notifyServices {
                AudioRoutingCoordinator.shared.screenCaptureDisclosureAccepted = screenCaptureCueDisclosureAccepted
            }
        }
    }

    var selectedSecondaryCueDeviceUID: String {
        didSet {
            defaults.set(selectedSecondaryCueDeviceUID, forKey: "dante.mac.selectedSecondaryCueDeviceUID")
            if notifyServices {
                AudioRoutingCoordinator.shared.selectedSecondaryCueDeviceUID = selectedSecondaryCueDeviceUID.isEmpty
                    ? nil
                    : selectedSecondaryCueDeviceUID
            }
        }
    }

    var usbLoopbackVerified: Bool {
        didSet {
            defaults.set(usbLoopbackVerified, forKey: "dante.mac.usbLoopbackVerified")
            if notifyServices {
                AudioRoutingCoordinator.shared.usbLoopbackVerified = usbLoopbackVerified
            }
        }
    }

    var obsTriggerRecordingOnStart: Bool {
        didSet { defaults.set(obsTriggerRecordingOnStart, forKey: "dante.mac.obsTriggerRecordingOnStart") }
    }

    var obsStopRecordingOnStop: Bool {
        didSet { defaults.set(obsStopRecordingOnStop, forKey: "dante.mac.obsStopRecordingOnStop") }
    }

    var takeExportFrameRate: Int {
        didSet {
            let normalized = TakeExportFormat.normalizedFrameRate(takeExportFrameRate)
            if normalized != takeExportFrameRate {
                takeExportFrameRate = normalized
            }
            defaults.set(normalized, forKey: "dante.mac.takeExportFrameRate")
        }
    }

    // MARK: - Auto-Rough-Cut Export Settings

    /// Minimum silence duration (in seconds) removed during Auto-Rough-Cut export (`0.1...30.0`, default `1.2`).
    var roughCutMinSilenceSeconds: Double {
        didSet {
            let clamped = RoughCutOptions.clampedMinSilence(roughCutMinSilenceSeconds)
            if clamped != roughCutMinSilenceSeconds {
                roughCutMinSilenceSeconds = clamped
            }
            defaults.set(clamped, forKey: "dante.mac.roughCutMinSilenceSeconds")
        }
    }

    /// Pre-word breath padding (in seconds) preserved before each kept rough-cut segment (`0.0...2.0`, default `0.12`).
    var roughCutPrePadSeconds: Double {
        didSet {
            let clamped = RoughCutOptions.clampedPad(roughCutPrePadSeconds, fallback: RoughCutOptions.defaultPrePadSeconds)
            if clamped != roughCutPrePadSeconds {
                roughCutPrePadSeconds = clamped
            }
            defaults.set(clamped, forKey: "dante.mac.roughCutPrePadSeconds")
        }
    }

    /// Post-word breath padding (in seconds) preserved after each kept rough-cut segment (`0.0...2.0`, default `0.18`).
    var roughCutPostPadSeconds: Double {
        didSet {
            let clamped = RoughCutOptions.clampedPad(roughCutPostPadSeconds, fallback: RoughCutOptions.defaultPostPadSeconds)
            if clamped != roughCutPostPadSeconds {
                roughCutPostPadSeconds = clamped
            }
            defaults.set(clamped, forKey: "dante.mac.roughCutPostPadSeconds")
        }
    }

    var roughCutOptions: RoughCutOptions {
        RoughCutOptions(
            minSilenceToCutSeconds: roughCutMinSilenceSeconds,
            prePadSeconds: roughCutPrePadSeconds,
            postPadSeconds: roughCutPostPadSeconds
        )
    }

    func resetRoughCutDefaults() {
        roughCutMinSilenceSeconds = RoughCutOptions.defaultMinSilenceSeconds
        roughCutPrePadSeconds = RoughCutOptions.defaultPrePadSeconds
        roughCutPostPadSeconds = RoughCutOptions.defaultPostPadSeconds
    }

    // MARK: - Reading Ergonomics & Import Settings

    /// Extra horizontal text margin per side as a fraction of viewport width (`0.0...0.35`).
    var readingMarginPercent: Double {
        didSet {
            let clamped = ReadingErgonomicsBounds.clampMargin(readingMarginPercent)
            if clamped != readingMarginPercent {
                readingMarginPercent = clamped
                return
            }
            defaults.set(clamped, forKey: "dante.mac.readingMarginPercent")
        }
    }

    /// Inter-line spacing multiplier (`1.0...2.2`, default `1.2`).
    var lineSpacingMultiplier: Double {
        didSet {
            let clamped = ReadingErgonomicsBounds.clampLineSpacing(lineSpacingMultiplier)
            if clamped != lineSpacingMultiplier {
                lineSpacingMultiplier = clamped
                return
            }
            defaults.set(clamped, forKey: "dante.mac.lineSpacingMultiplier")
        }
    }

    var eyeLineIndicatorStyle: EyeLineIndicatorStyle {
        didSet { defaults.set(eyeLineIndicatorStyle.rawValue, forKey: "dante.mac.eyeLineIndicatorStyle") }
    }

    var emphasisColorPreset: EmphasisColorPreset {
        didSet { defaults.set(emphasisColorPreset.rawValue, forKey: "dante.mac.emphasisColorPreset") }
    }

    var splitMarkdownOnHeadings: Bool {
        didSet { defaults.set(splitMarkdownOnHeadings, forKey: "dante.mac.splitMarkdownOnHeadings") }
    }

    var markdownHeadingSplitLevel: MarkdownHeadingSplitLevel {
        didSet { defaults.set(markdownHeadingSplitLevel.rawValue, forKey: "dante.mac.markdownHeadingSplitLevel") }
    }

    // MARK: - Global Hotkeys & Pre-Roll Countdown
    static var defaultGlobalHotkeysEnabled: Bool {
        #if APP_STORE
        return false
        #else
        return true
        #endif
    }

    var globalHotkeysEnabled: Bool {
        didSet {
            defaults.set(globalHotkeysEnabled, forKey: "dante.mac.globalHotkeysEnabled")
            if notifyServices {
                Task { @MainActor in
                    TextreamService.shared.overlayController.refreshKeyMonitor()
                }
            }
        }
    }

    var preRollCountdown: PreRollCountdownDuration {
        didSet { defaults.set(preRollCountdown.rawValue, forKey: "dante.mac.preRollCountdown") }
    }

    var preRollAudioCueEnabled: Bool {
        didSet { defaults.set(preRollAudioCueEnabled, forKey: "dante.mac.preRollAudioCueEnabled") }
    }

    var displayMode: PrompterDisplayMode {
        didSet {
            defaults.set(displayMode.rawValue, forKey: "dante.mac.displayMode")
            if notifyServices, oldValue != displayMode {
                let targetMode = displayMode
                Task { @MainActor in
                    TextreamService.shared.handleDisplayModeDidChange(targetMode)
                }
            }
        }
    }

    var talkingPointsDefaultCardSeconds: Int {
        didSet {
            let clamped = max(5, min(300, talkingPointsDefaultCardSeconds))
            if talkingPointsDefaultCardSeconds != clamped {
                talkingPointsDefaultCardSeconds = clamped
                return
            }
            defaults.set(clamped, forKey: "dante.mac.talkingPointsDefaultCardSeconds")
            if notifyServices, oldValue != clamped, displayMode == .talkingPoints {
                Task { @MainActor in
                    TextreamService.shared.handleDisplayModeDidChange(.talkingPoints)
                }
            }
        }
    }

    var talkingPointsShowNextPreview: Bool {
        didSet { defaults.set(talkingPointsShowNextPreview, forKey: "dante.mac.talkingPointsShowNextPreview") }
    }

    var talkingPointsAutoAdvanceOnVoice: Bool {
        didSet { defaults.set(talkingPointsAutoAdvanceOnVoice, forKey: "dante.mac.talkingPointsAutoAdvanceOnVoice") }
    }

    // MARK: - Smart Text Fit Settings

    var smartTextFitEnabled: Bool {
        didSet { defaults.set(smartTextFitEnabled, forKey: "dante.mac.smartTextFitEnabled") }
    }

    var smartTextFitAutoFit: Bool {
        didSet { defaults.set(smartTextFitAutoFit, forKey: "dante.mac.smartTextFitAutoFit") }
    }

    var smartTextFitAdjustment: Double {
        didSet {
            let clamped = SmartTextFitConfiguration.clampedAdjustment(smartTextFitAdjustment)
            if !smartTextFitAdjustment.isFinite || abs(clamped - smartTextFitAdjustment) > 0.0001 {
                smartTextFitAdjustment = clamped
                return
            }
            defaults.set(clamped, forKey: "dante.mac.smartTextFitAdjustment")
        }
    }

    var smartTextFitLensPreset: CameraLensPreset {
        didSet { defaults.set(smartTextFitLensPreset.rawValue, forKey: "dante.mac.smartTextFitLensPreset") }
    }

    var smartTextFitSafeZoneWidth: Double {
        didSet {
            let clamped = CameraSafeZone(widthRatio: smartTextFitSafeZoneWidth).widthRatio
            if !smartTextFitSafeZoneWidth.isFinite || abs(clamped - smartTextFitSafeZoneWidth) > 0.0001 {
                smartTextFitSafeZoneWidth = clamped
                return
            }
            defaults.set(clamped, forKey: "dante.mac.smartTextFitSafeZoneWidth")
        }
    }

    var smartTextFitSafeZoneHeight: Double {
        didSet {
            let clamped = CameraSafeZone(heightRatio: smartTextFitSafeZoneHeight).heightRatio
            if !smartTextFitSafeZoneHeight.isFinite || abs(clamped - smartTextFitSafeZoneHeight) > 0.0001 {
                smartTextFitSafeZoneHeight = clamped
                return
            }
            defaults.set(clamped, forKey: "dante.mac.smartTextFitSafeZoneHeight")
        }
    }

    var smartTextFitSafeZoneVerticalOffset: Double {
        didSet {
            let clamped = CameraSafeZone(verticalOffsetRatio: smartTextFitSafeZoneVerticalOffset).verticalOffsetRatio
            if !smartTextFitSafeZoneVerticalOffset.isFinite || abs(clamped - smartTextFitSafeZoneVerticalOffset) > 0.0001 {
                smartTextFitSafeZoneVerticalOffset = clamped
                return
            }
            defaults.set(clamped, forKey: "dante.mac.smartTextFitSafeZoneVerticalOffset")
        }
    }

    var smartTextFitShowGuide: Bool {
        didSet { defaults.set(smartTextFitShowGuide, forKey: "dante.mac.smartTextFitShowGuide") }
    }

    var smartTextFitCenterText: Bool {
        didSet { defaults.set(smartTextFitCenterText, forKey: "dante.mac.smartTextFitCenterText") }
    }

    var smartTextFitConfig: SmartTextFitConfiguration {
        get {
            SmartTextFitConfiguration(
                isEnabled: smartTextFitEnabled,
                autoFit: smartTextFitAutoFit,
                adjustment: smartTextFitAdjustment,
                lensPreset: smartTextFitLensPreset,
                safeZone: CameraSafeZone(
                    widthRatio: smartTextFitSafeZoneWidth,
                    heightRatio: smartTextFitSafeZoneHeight,
                    verticalOffsetRatio: smartTextFitSafeZoneVerticalOffset
                ),
                showViewingGuide: smartTextFitShowGuide,
                centerTextInSafeZone: smartTextFitCenterText
            )
        }
        set {
            smartTextFitEnabled = newValue.isEnabled
            smartTextFitAutoFit = newValue.autoFit
            smartTextFitAdjustment = newValue.adjustment
            smartTextFitLensPreset = newValue.lensPreset
            smartTextFitSafeZoneWidth = newValue.safeZone.widthRatio
            smartTextFitSafeZoneHeight = newValue.safeZone.heightRatio
            smartTextFitSafeZoneVerticalOffset = newValue.safeZone.verticalOffsetRatio
            smartTextFitShowGuide = newValue.showViewingGuide
            smartTextFitCenterText = newValue.centerTextInSafeZone
        }
    }

    func applySmartTextFitPreset(_ preset: CameraLensPreset) {
        smartTextFitLensPreset = preset
        if preset != .custom {
            let zone = preset.defaultSafeZone
            smartTextFitSafeZoneWidth = zone.widthRatio
            smartTextFitSafeZoneHeight = zone.heightRatio
            smartTextFitSafeZoneVerticalOffset = zone.verticalOffsetRatio
        }
    }

    func stepCompressSmartTextFit() {
        smartTextFitEnabled = true
        smartTextFitAutoFit = false
        smartTextFitAdjustment = SmartTextFitConfiguration.clampedAdjustment(
            smartTextFitAdjustment - SmartTextFitConfiguration.oneTapStep
        )
    }

    func stepExpandSmartTextFit() {
        smartTextFitEnabled = true
        smartTextFitAutoFit = false
        smartTextFitAdjustment = SmartTextFitConfiguration.clampedAdjustment(
            smartTextFitAdjustment + SmartTextFitConfiguration.oneTapStep
        )
    }

    func applySmartFitForViewport(
        words: [String],
        paragraphBreakIndices: Set<Int>,
        baseFontSize: CGFloat,
        viewport: CGSize,
        bounds: SmartTextFitReadabilityBounds
    ) {
        let optimal = SmartTextFitEngine.computeOptimalFitAdjustment(
            words: words,
            paragraphBreakIndices: paragraphBreakIndices,
            baseFontSize: baseFontSize,
            viewport: viewport,
            safeZone: smartTextFitConfig.safeZone,
            bounds: bounds
        )
        smartTextFitEnabled = true
        smartTextFitAutoFit = false
        smartTextFitAdjustment = optimal
    }

    func resetSmartTextFit() {
        let defaultsConfig = SmartTextFitConfiguration.defaultForMac()
        smartTextFitConfig = defaultsConfig
    }

    // MARK: - Speakability Linter & Formatter Settings

    /// Live Speakability linter underlines and score pill in the script editor.
    var speakabilityLinterEnabled: Bool {
        didSet { defaults.set(speakabilityLinterEnabled, forKey: "dante.mac.speakabilityLinterEnabled") }
    }

    /// Breath-trap word threshold (`12...40` spoken words per breath run, default `22`).
    var speakabilityMaxWordsPerSentence: Int {
        didSet {
            let clamped = Self.clampedSpeakabilityMaxWords(speakabilityMaxWordsPerSentence)
            if clamped != speakabilityMaxWordsPerSentence {
                speakabilityMaxWordsPerSentence = clamped
                return
            }
            defaults.set(clamped, forKey: "dante.mac.speakabilityMaxWordsPerSentence")
        }
    }

    /// Optional Smart-Follow-safe spoken pronunciation hints when formatting for teleprompter.
    var speakabilityIncludePronunciationHints: Bool {
        didSet { defaults.set(speakabilityIncludePronunciationHints, forKey: "dante.mac.speakabilityIncludePronunciationHints") }
    }

    var speakabilityConfiguration: SpeakabilityConfiguration {
        SpeakabilityConfiguration(
            maxWordsPerSentence: speakabilityMaxWordsPerSentence,
            includePronunciationHints: speakabilityIncludePronunciationHints
        )
    }

    var rambleLocalLLMEnabled: Bool {
        didSet { defaults.set(rambleLocalLLMEnabled, forKey: "dante.mac.rambleLocalLLMEnabled") }
    }

    var rambleLocalLLMAllowLAN: Bool {
        didSet { defaults.set(rambleLocalLLMAllowLAN, forKey: "dante.mac.rambleLocalLLMAllowLAN") }
    }

    var rambleLocalLLMEndpoint: String {
        didSet { defaults.set(rambleLocalLLMEndpoint, forKey: "dante.mac.rambleLocalLLMEndpoint") }
    }

    var rambleLocalLLMModel: String {
        didSet { defaults.set(rambleLocalLLMModel, forKey: "dante.mac.rambleLocalLLMModel") }
    }

    // MARK: - Optional Gemini AI Integration (Zero-Cloud-by-Default; Secrets in Keychain Only)

    var geminiEnabled: Bool {
        didSet { defaults.set(geminiEnabled, forKey: "dante.mac.geminiEnabled") }
    }

    var geminiProviderMode: GeminiProviderMode {
        didSet { defaults.set(geminiProviderMode.rawValue, forKey: "dante.mac.geminiProviderMode") }
    }

    var geminiModelTier: GeminiModelTier {
        didSet { defaults.set(geminiModelTier.rawValue, forKey: "dante.mac.geminiModelTier") }
    }

    var geminiHostedProxyBaseURL: String {
        didSet { defaults.set(geminiHostedProxyBaseURL, forKey: "dante.mac.geminiHostedProxyBaseURL") }
    }

    var geminiAllowSearchGrounding: Bool {
        didSet { defaults.set(geminiAllowSearchGrounding, forKey: "dante.mac.geminiAllowSearchGrounding") }
    }

    var geminiAllowMediaUpload: Bool {
        didSet { defaults.set(geminiAllowMediaUpload, forKey: "dante.mac.geminiAllowMediaUpload") }
    }

    var geminiDisclosureAccepted: Bool {
        didSet { defaults.set(geminiDisclosureAccepted, forKey: "dante.mac.geminiDisclosureAccepted") }
    }

    var geminiSettingsSnapshot: GeminiSettingsSnapshot {
        let policy = effectiveEnterpriseNDAPolicy
        let effectiveEnabled = geminiEnabled && !(geminiProviderMode == .hostedProxy && !policy.isHostedAIProxyPermitted)
        let effectiveAllowMediaUpload = geminiAllowMediaUpload && policy.isCloudAssetUploadPermitted
        return GeminiSettingsSnapshot(
            isEnabled: effectiveEnabled,
            providerMode: geminiProviderMode,
            modelTier: geminiModelTier,
            hostedProxyBaseURL: geminiHostedProxyBaseURL,
            allowSearchGrounding: geminiAllowSearchGrounding,
            allowMediaUpload: effectiveAllowMediaUpload,
            disclosureAccepted: geminiDisclosureAccepted
        )
    }

    // MARK: - Optional Dante Cloud Sync & Enterprise NDA Shield (Zero-Cloud-by-Default; Session in Keychain Only)

    var cloudSyncEnabled: Bool {
        didSet {
            defaults.set(cloudSyncEnabled, forKey: "dante.mac.cloudSyncEnabled")
            if cloudSyncEnabled && iCloudSyncEnabled {
                iCloudSyncEnabled = false
            }
        }
    }

    var enterpriseNDALocalOnly: Bool {
        didSet {
            defaults.set(enterpriseNDALocalOnly, forKey: "dante.mac.enterpriseNDALocalOnly")
            if enterpriseNDALocalOnly && iCloudSyncEnabled {
                iCloudSyncEnabled = false
            }
        }
    }

    var effectiveEnterpriseNDAPolicy: EnterpriseNDAPolicy {
        if enterpriseNDALocalOnly {
            return EnterpriseNDAPolicy.strictNDA(
                orgName: "Local Studio NDA Shield",
                policyHash: "local-settings-nda"
            )
        }
        return EnterpriseNDAPolicy.standardDefault
    }

    // MARK: - Inline Camera / Continuity Camera Framing Preview (`#56`)

    /// Selected camera `AVCaptureDevice.uniqueID`; empty string means Automatic (System Preferred / Continuity Camera).
    var selectedCameraUID: String {
        didSet {
            defaults.set(selectedCameraUID, forKey: "dante.mac.selectedCameraUID")
            if notifyServices && oldValue != selectedCameraUID {
                let targetUID = selectedCameraUID
                Task { @MainActor in
                    let coordinator = MacCameraSessionCoordinator.shared
                    if coordinator.activeOwner != nil {
                        coordinator.switchCamera(to: targetUID)
                    }
                }
            }
        }
    }

    /// Shows a center eye-line crosshair overlay on the live framing preview (preview-only).
    var framingPreviewShowCrosshair: Bool {
        didSet { defaults.set(framingPreviewShowCrosshair, forKey: "dante.mac.framingPreviewShowCrosshair") }
    }

    /// Shows a 3x3 rule-of-thirds composition grid on the live framing preview (preview-only).
    var framingPreviewShowRuleOfThirds: Bool {
        didSet { defaults.set(framingPreviewShowRuleOfThirds, forKey: "dante.mac.framingPreviewShowRuleOfThirds") }
    }

    /// Mirrors the live framing preview horizontally (preview-only; never flips OBS or recordings).
    var framingPreviewMirrored: Bool {
        didSet { defaults.set(framingPreviewMirrored, forKey: "dante.mac.framingPreviewMirrored") }
    }

    /// Preferred side (`.trailing` / `.leading`) to dock the camera preview beside the teleprompter overlay.
    var framingPreviewDockSide: CameraPreviewDockSide {
        didSet {
            defaults.set(framingPreviewDockSide.rawValue, forKey: "dante.mac.framingPreviewDockSide")
            if notifyServices {
                Task { @MainActor in
                    TextreamService.shared.overlayController.repositionCameraPreviewPanel(resetHysteresis: true)
                }
            }
        }
    }

    /// Compact vs. Expanded 16:9 size preset for the docked framing preview strip.
    var framingPreviewSizePreset: CameraPreviewSizePreset {
        didSet {
            defaults.set(framingPreviewSizePreset.rawValue, forKey: "dante.mac.framingPreviewSizePreset")
            if notifyServices {
                Task { @MainActor in
                    TextreamService.shared.overlayController.repositionCameraPreviewPanel()
                }
            }
        }
    }

    /// Opt-in: automatically open the docked framing preview during the pre-roll countdown.
    var framingPreviewAutoCheckOnPreRoll: Bool {
        didSet { defaults.set(framingPreviewAutoCheckOnPreRoll, forKey: "dante.mac.framingPreviewAutoCheckOnPreRoll") }
    }

    /// Automatically hide and release the camera session as soon as pre-roll finishes (avoids OBS/Zoom contention).
    var framingPreviewAutoHideAfterPreRoll: Bool {
        didSet { defaults.set(framingPreviewAutoHideAfterPreRoll, forKey: "dante.mac.framingPreviewAutoHideAfterPreRoll") }
    }

    var font: NSFont {
        fontFamilyPreset.font(size: teleprompterFontSize)
    }

    var emphasizedFont: NSFont {
        fontFamilyPreset.emphasizedFont(size: teleprompterFontSize)
    }

    func emphasizedFont(for baseFont: NSFont) -> NSFont {
        fontFamilyPreset.emphasizedFont(size: baseFont.pointSize)
    }

    func resolvedEmphasisColor(isDarkSurface: Bool, isTranslucentSurface: Bool = false) -> Color {
        emphasisColorPreset.resolvedColor(
            isDarkSurface: isDarkSurface,
            primaryColorRawValue: fontColorPreset.rawValue,
            isTranslucentSurface: isTranslucentSurface
        )
    }

    var defaultImportOptions: ScriptImportOptions {
        ScriptImportOptions(
            splitMarkdownHeadings: splitMarkdownOnHeadings,
            headingSplitLevel: markdownHeadingSplitLevel,
            preserveBoldEmphasis: true
        )
    }

    var editorFont: NSFont {
        .systemFont(ofSize: editorFontSize, weight: .regular)
    }

    /// Computes fullscreen / external display font scaled proportionally from the user's teleprompter text size.
    /// Preserves the existing `max(48, min(96, width / 14))` sizing at the default 20pt text size.
    func externalDisplayFont(forWidth width: CGFloat) -> NSFont {
        let safeWidth = width.isFinite ? max(0, width) : 1440
        let baseSize = max(48, min(96, safeWidth / 14))
        let scale = teleprompterFontSize / Self.defaultFontSize
        let scaledSize = min(max((baseSize * scale).rounded(), 28), 140)
        return fontFamilyPreset.font(size: scaledSize, weight: .semibold)
    }

    static let defaultWidth: CGFloat = 340
    static let defaultHeight: CGFloat = 150
    static let defaultLocale: String = SpeechLocaleSupport.closestSupportedLocale(to: Locale.current.identifier)?.identifier
        ?? Locale.current.identifier

    static let minWidth: CGFloat = 310
    static let maxWidth: CGFloat = 500
    static let minHeight: CGFloat = 100
    static let maxHeight: CGFloat = 400

    static let minFontSize: CGFloat = 12
    static let maxFontSize: CGFloat = 48
    static let defaultFontSize: CGFloat = FontSizePreset.lg.pointSize
    static let fontSizeStep: CGFloat = 1

    static let minEditorFontSize: CGFloat = 12
    static let maxEditorFontSize: CGFloat = 28
    static let defaultEditorFontSize: CGFloat = 16

    static func clampedFontSize(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return defaultFontSize }
        return min(max(value.rounded(), minFontSize), maxFontSize)
    }

    static func clampedEditorFontSize(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return defaultEditorFontSize }
        return min(max(value.rounded(), minEditorFontSize), maxEditorFontSize)
    }

    static func clampedSpeakabilityMaxWords(_ value: Int) -> Int {
        min(max(value, SpeakabilityConfiguration.minWordsPerSentence), SpeakabilityConfiguration.maxWordsPerSentenceLimit)
    }

    init(defaults: UserDefaults = .standard, notifyServices: Bool = true) {
        self.defaults = defaults
        self.notifyServices = notifyServices
        let savedWidth = defaults.double(forKey: "notchWidth")
        let savedHeight = defaults.double(forKey: "textAreaHeight")
        self.notchWidth = savedWidth > 0 ? CGFloat(savedWidth) : Self.defaultWidth
        self.textAreaHeight = savedHeight > 0 ? CGFloat(savedHeight) : Self.defaultHeight
        let preferredSpeechLocale = defaults.string(forKey: "speechLocale") ?? Self.defaultLocale
        self.speechLocale = SpeechLocaleSupport.closestSupportedLocale(to: preferredSpeechLocale)?.identifier
            ?? Self.defaultLocale
        let savedPreset = FontSizePreset(rawValue: defaults.string(forKey: "fontSizePreset") ?? "") ?? .lg
        if defaults.object(forKey: "teleprompterFontSize") != nil {
            let clampedSize = Self.clampedFontSize(CGFloat(defaults.double(forKey: "teleprompterFontSize")))
            self.teleprompterFontSize = clampedSize
            self.fontSizePreset = FontSizePreset.closest(to: clampedSize)
        } else {
            self.fontSizePreset = savedPreset
            self.teleprompterFontSize = savedPreset.pointSize
        }
        if defaults.object(forKey: "dante.mac.editorFontSize") != nil {
            self.editorFontSize = Self.clampedEditorFontSize(CGFloat(defaults.double(forKey: "dante.mac.editorFontSize")))
        } else {
            self.editorFontSize = Self.defaultEditorFontSize
        }
        self.fontFamilyPreset = FontFamilyPreset(rawValue: defaults.string(forKey: "fontFamilyPreset") ?? "") ?? .sans
        self.fontColorPreset = FontColorPreset(rawValue: defaults.string(forKey: "fontColorPreset") ?? "") ?? .white
        self.cueColorPreset = FontColorPreset(rawValue: defaults.string(forKey: "cueColorPreset") ?? "") ?? .white
        self.cueBrightness = CueBrightness(rawValue: defaults.string(forKey: "cueBrightness") ?? "") ?? .medium
        self.overlayMode = OverlayMode(rawValue: defaults.string(forKey: "overlayMode") ?? "") ?? .pinned
        self.notchDisplayMode = NotchDisplayMode(rawValue: defaults.string(forKey: "notchDisplayMode") ?? "") ?? .followMouse
        let savedPinnedScreenID = defaults.integer(forKey: "pinnedScreenID")
        self.pinnedScreenID = UInt32(max(0, savedPinnedScreenID))
        self.floatingGlassEffect = defaults.object(forKey: "floatingGlassEffect") as? Bool ?? false
        let savedOpacity = defaults.double(forKey: "glassOpacity")
        self.glassOpacity = savedOpacity > 0 ? min(0.85, max(Self.minGlassScrimOpacity, savedOpacity)) : Self.minGlassScrimOpacity
        self.overlayTransparency = defaults.object(forKey: "overlayTransparency") as? Bool ?? false
        let savedTransparencyOpacity = defaults.double(forKey: "overlayTransparencyOpacity")
        self.overlayTransparencyOpacity = savedTransparencyOpacity > 0 ? min(Self.maxOverlayTransparencyOpacity, max(0.05, savedTransparencyOpacity)) : Self.maxOverlayTransparencyOpacity
        self.followCursorWhenUndocked = defaults.object(forKey: "followCursorWhenUndocked") as? Bool ?? false
        self.externalDisplayMode = ExternalDisplayMode(rawValue: defaults.string(forKey: "externalDisplayMode") ?? "") ?? .off
        let savedScreenID = defaults.integer(forKey: "externalScreenID")
        self.externalScreenID = UInt32(max(0, savedScreenID))
        self.mirrorAxis = MirrorAxis(rawValue: defaults.string(forKey: "mirrorAxis") ?? "") ?? .horizontal
        self.elgatoAntiBlueFlareEnabled = defaults.object(forKey: "dante.mac.elgatoAntiBlueFlareEnabled") as? Bool ?? false
        self.elgatoAutoRecoverDisplayLink = defaults.object(forKey: "dante.mac.elgatoAutoRecoverDisplayLink") as? Bool ?? true
        self.listeningMode = ListeningMode(rawValue: defaults.string(forKey: "listeningMode") ?? "") ?? .wordTracking
        self.speechEngine = SpeechEngine(rawValue: defaults.string(forKey: "speechEngine") ?? "") ?? .apple
        self.localModelFilename = defaults.string(forKey: "localModelFilename") ?? ""
        let savedSpeed = defaults.double(forKey: "scrollSpeed")
        self.scrollSpeed = savedSpeed > 0 ? savedSpeed : 3
        self.hideFromScreenShare = defaults.object(forKey: "hideFromScreenShare") as? Bool ?? true
        self.showElapsedTime = defaults.object(forKey: "showElapsedTime") as? Bool ?? true
        self.keepScreenAwake = defaults.object(forKey: "keepScreenAwake") as? Bool ?? false
        self.readingPosition = ReadingPosition(rawValue: defaults.string(forKey: "readingPosition") ?? "") ?? .centered
        self.showParagraphDividers = defaults.object(forKey: "showParagraphDividers") as? Bool ?? false
        self.showLastSpokenWords = defaults.object(forKey: "showLastSpokenWords") as? Bool ?? true
        self.showPhoneticHints = defaults.object(forKey: "dante.mac.showPhoneticHints") as? Bool ?? true
        self.selectedMicUID = defaults.string(forKey: "selectedMicUID") ?? ""
        self.autoNextPage = defaults.object(forKey: "autoNextPage") as? Bool ?? false
        let savedDelay = defaults.integer(forKey: "autoNextPageDelay")
        self.autoNextPageDelay = [0, 1, 3, 5].contains(savedDelay)
            && defaults.object(forKey: "autoNextPageDelay") != nil
            ? savedDelay
            : 3
        let savedFullscreenScreenID = defaults.integer(forKey: "fullscreenScreenID")
        self.fullscreenScreenID = UInt32(max(0, savedFullscreenScreenID))
        self.browserServerEnabled = defaults.object(forKey: "browserServerEnabled") as? Bool ?? false
        let savedPort = defaults.integer(forKey: "browserServerPort")
        self.browserServerPort = (1024..<Int(UInt16.max)).contains(savedPort) ? UInt16(savedPort) : 7373
        self.directorModeEnabled = defaults.object(forKey: "directorModeEnabled") as? Bool ?? false
        let savedDirectorPort = defaults.integer(forKey: "directorServerPort")
        self.directorServerPort = (1024..<Int(UInt16.max)).contains(savedDirectorPort) ? UInt16(savedDirectorPort) : 7575
        self.appAppearance = AppAppearance(rawValue: defaults.string(forKey: "dante.mac.appAppearance") ?? "") ?? .system
        self.hasDismissedSetupChecklist = defaults.bool(forKey: "dante.mac.dismissedSetupChecklist")
        self.hasCompletedFirstSession = defaults.bool(forKey: "dante.mac.completedFirstSession")
        self.smartRetakeEnabled = defaults.object(forKey: "dante.mac.smartRetakeEnabled") as? Bool ?? true
        self.showPacingCoach = defaults.object(forKey: "dante.mac.showPacingCoach") as? Bool ?? true
        let loadedPacePreference = PaceCalibrationPolicy.loadPreference(
            from: defaults,
            valueKey: Self.calibratedBaselineWPMKey,
            updatedAtKey: Self.calibratedBaselineUpdatedAtKey
        )
        self.calibratedBaselineWPM = loadedPacePreference?.baselineWPM
        self.calibratedBaselineUpdatedAt = loadedPacePreference?.updatedAt
        let loadedCloudSync = defaults.object(forKey: "dante.mac.cloudSyncEnabled") as? Bool ?? false
        let loadedEnterpriseNDA = defaults.object(forKey: "dante.mac.enterpriseNDALocalOnly") as? Bool ?? false
        let rawICloudSync = defaults.object(forKey: "dante.mac.iCloudSyncEnabled") as? Bool ?? true
        self.iCloudSyncEnabled = (loadedCloudSync || loadedEnterpriseNDA) ? false : rawICloudSync
        self.lanScriptSyncEnabled = defaults.bool(forKey: "dante.mac.lanScriptSyncEnabled")
        self.obsWebSocketEnabled = defaults.bool(forKey: "dante.mac.obsWebSocketEnabled")
        self.obsHost = defaults.string(forKey: "dante.mac.obsHost") ?? "127.0.0.1"
        let savedOBSPort = defaults.integer(forKey: "dante.mac.obsPort")
        self.obsPort = (1...Int(UInt16.max)).contains(savedOBSPort) ? UInt16(savedOBSPort) : 4455
        self.obsPassword = defaults.string(forKey: "dante.mac.obsPassword") ?? ""
        self.obsAutoStartTeleprompter = defaults.object(forKey: "dante.mac.obsAutoStartTeleprompter") as? Bool ?? true
        self.obsAutoStopTeleprompter = defaults.object(forKey: "dante.mac.obsAutoStopTeleprompter") as? Bool ?? true
        self.synthesisVoiceID = defaults.string(forKey: "dante.mac.synthesisVoiceID") ?? "af_heart"
        self.appleSynthesisVoiceID = defaults.string(forKey: "dante.mac.appleSynthesisVoiceID") ?? ""
        self.preferredSynthesisProvider = defaults.string(forKey: "dante.mac.preferredSynthesisProvider") ?? "automatic"
        let savedSynthRate = defaults.double(forKey: "dante.mac.synthesisSpeakingRate")
        self.synthesisSpeakingRate = savedSynthRate > 0 ? min(1.5, max(0.75, savedSynthRate)) : 1.0
        self.allowDirectorSpokenCues = defaults.bool(forKey: "dante.mac.allowDirectorSpokenCues")
        self.screenCaptureCueDisclosureAccepted = defaults.bool(forKey: "dante.mac.screenCaptureCueDisclosureAccepted")
        self.selectedSecondaryCueDeviceUID = defaults.string(forKey: "dante.mac.selectedSecondaryCueDeviceUID") ?? ""
        self.usbLoopbackVerified = defaults.bool(forKey: "dante.mac.usbLoopbackVerified")
        self.obsTriggerRecordingOnStart = defaults.object(forKey: "dante.mac.obsTriggerRecordingOnStart") as? Bool ?? false
        self.obsStopRecordingOnStop = defaults.object(forKey: "dante.mac.obsStopRecordingOnStop") as? Bool ?? true
        if defaults.object(forKey: "dante.mac.takeExportFrameRate") != nil {
            self.takeExportFrameRate = TakeExportFormat.normalizedFrameRate(defaults.integer(forKey: "dante.mac.takeExportFrameRate"))
        } else {
            self.takeExportFrameRate = 30
        }
        if defaults.object(forKey: "dante.mac.roughCutMinSilenceSeconds") != nil {
            self.roughCutMinSilenceSeconds = RoughCutOptions.clampedMinSilence(
                defaults.double(forKey: "dante.mac.roughCutMinSilenceSeconds")
            )
        } else {
            self.roughCutMinSilenceSeconds = RoughCutOptions.defaultMinSilenceSeconds
        }
        if defaults.object(forKey: "dante.mac.roughCutPrePadSeconds") != nil {
            self.roughCutPrePadSeconds = RoughCutOptions.clampedPad(
                defaults.double(forKey: "dante.mac.roughCutPrePadSeconds"),
                fallback: RoughCutOptions.defaultPrePadSeconds
            )
        } else {
            self.roughCutPrePadSeconds = RoughCutOptions.defaultPrePadSeconds
        }
        if defaults.object(forKey: "dante.mac.roughCutPostPadSeconds") != nil {
            self.roughCutPostPadSeconds = RoughCutOptions.clampedPad(
                defaults.double(forKey: "dante.mac.roughCutPostPadSeconds"),
                fallback: RoughCutOptions.defaultPostPadSeconds
            )
        } else {
            self.roughCutPostPadSeconds = RoughCutOptions.defaultPostPadSeconds
        }
        if defaults.object(forKey: "dante.mac.readingMarginPercent") != nil {
            self.readingMarginPercent = ReadingErgonomicsBounds.clampMargin(
                defaults.double(forKey: "dante.mac.readingMarginPercent")
            )
        } else {
            self.readingMarginPercent = ReadingErgonomicsBounds.defaultMargin
        }
        if defaults.object(forKey: "dante.mac.lineSpacingMultiplier") != nil {
            self.lineSpacingMultiplier = ReadingErgonomicsBounds.clampLineSpacing(
                defaults.double(forKey: "dante.mac.lineSpacingMultiplier")
            )
        } else {
            self.lineSpacingMultiplier = ReadingErgonomicsBounds.defaultLineSpacing
        }
        self.eyeLineIndicatorStyle = EyeLineIndicatorStyle(
            rawValue: defaults.string(forKey: "dante.mac.eyeLineIndicatorStyle") ?? ""
        ) ?? .off
        self.emphasisColorPreset = EmphasisColorPreset(
            rawValue: defaults.string(forKey: "dante.mac.emphasisColorPreset") ?? ""
        ) ?? .auto
        self.splitMarkdownOnHeadings = defaults.object(forKey: "dante.mac.splitMarkdownOnHeadings") as? Bool ?? true
        self.markdownHeadingSplitLevel = MarkdownHeadingSplitLevel(
            rawValue: defaults.string(forKey: "dante.mac.markdownHeadingSplitLevel") ?? ""
        ) ?? .h1Only
        self.globalHotkeysEnabled = defaults.object(forKey: "dante.mac.globalHotkeysEnabled") as? Bool ?? Self.defaultGlobalHotkeysEnabled
        if defaults.object(forKey: "dante.mac.preRollCountdown") != nil {
            self.preRollCountdown = PreRollCountdownDuration(seconds: defaults.integer(forKey: "dante.mac.preRollCountdown"))
        } else {
            self.preRollCountdown = .off
        }
        self.preRollAudioCueEnabled = defaults.object(forKey: "dante.mac.preRollAudioCueEnabled") as? Bool ?? false
        self.displayMode = PrompterDisplayMode(rawValue: defaults.string(forKey: "dante.mac.displayMode") ?? "") ?? .teleprompter
        let savedCardSeconds = defaults.integer(forKey: "dante.mac.talkingPointsDefaultCardSeconds")
        self.talkingPointsDefaultCardSeconds = savedCardSeconds > 0 ? max(5, min(300, savedCardSeconds)) : 20
        self.talkingPointsShowNextPreview = defaults.object(forKey: "dante.mac.talkingPointsShowNextPreview") as? Bool ?? true
        self.talkingPointsAutoAdvanceOnVoice = defaults.object(forKey: "dante.mac.talkingPointsAutoAdvanceOnVoice") as? Bool ?? true

        let defaultFit = SmartTextFitConfiguration.defaultForMac()
        self.smartTextFitEnabled = defaults.object(forKey: "dante.mac.smartTextFitEnabled") as? Bool ?? defaultFit.isEnabled
        self.smartTextFitAutoFit = defaults.object(forKey: "dante.mac.smartTextFitAutoFit") as? Bool ?? defaultFit.autoFit
        if defaults.object(forKey: "dante.mac.smartTextFitAdjustment") != nil {
            self.smartTextFitAdjustment = SmartTextFitConfiguration.clampedAdjustment(
                defaults.double(forKey: "dante.mac.smartTextFitAdjustment")
            )
        } else {
            self.smartTextFitAdjustment = defaultFit.adjustment
        }
        let savedLensPreset = CameraLensPreset(
            rawValue: defaults.string(forKey: "dante.mac.smartTextFitLensPreset") ?? ""
        ) ?? defaultFit.lensPreset
        self.smartTextFitLensPreset = savedLensPreset
        let presetZone = savedLensPreset.defaultSafeZone
        self.smartTextFitSafeZoneWidth = defaults.object(forKey: "dante.mac.smartTextFitSafeZoneWidth") != nil
            ? CameraSafeZone(widthRatio: defaults.double(forKey: "dante.mac.smartTextFitSafeZoneWidth")).widthRatio
            : presetZone.widthRatio
        self.smartTextFitSafeZoneHeight = defaults.object(forKey: "dante.mac.smartTextFitSafeZoneHeight") != nil
            ? CameraSafeZone(heightRatio: defaults.double(forKey: "dante.mac.smartTextFitSafeZoneHeight")).heightRatio
            : presetZone.heightRatio
        self.smartTextFitSafeZoneVerticalOffset = defaults.object(forKey: "dante.mac.smartTextFitSafeZoneVerticalOffset") != nil
            ? CameraSafeZone(verticalOffsetRatio: defaults.double(forKey: "dante.mac.smartTextFitSafeZoneVerticalOffset")).verticalOffsetRatio
            : presetZone.verticalOffsetRatio
        self.smartTextFitShowGuide = defaults.object(forKey: "dante.mac.smartTextFitShowGuide") as? Bool ?? defaultFit.showViewingGuide
        self.smartTextFitCenterText = defaults.object(forKey: "dante.mac.smartTextFitCenterText") as? Bool ?? defaultFit.centerTextInSafeZone
        self.speakabilityLinterEnabled = defaults.object(forKey: "dante.mac.speakabilityLinterEnabled") as? Bool ?? true
        if defaults.object(forKey: "dante.mac.speakabilityMaxWordsPerSentence") != nil {
            self.speakabilityMaxWordsPerSentence = Self.clampedSpeakabilityMaxWords(
                defaults.integer(forKey: "dante.mac.speakabilityMaxWordsPerSentence")
            )
        } else {
            self.speakabilityMaxWordsPerSentence = SpeakabilityConfiguration.defaultMaxWordsPerSentence
        }
        self.speakabilityIncludePronunciationHints = defaults.object(forKey: "dante.mac.speakabilityIncludePronunciationHints") as? Bool ?? false
        self.rambleLocalLLMEnabled = defaults.object(forKey: "dante.mac.rambleLocalLLMEnabled") as? Bool ?? false
        self.rambleLocalLLMAllowLAN = defaults.object(forKey: "dante.mac.rambleLocalLLMAllowLAN") as? Bool ?? false
        self.rambleLocalLLMEndpoint = defaults.string(forKey: "dante.mac.rambleLocalLLMEndpoint") ?? Self.defaultRambleLocalLLMEndpoint
        self.rambleLocalLLMModel = defaults.string(forKey: "dante.mac.rambleLocalLLMModel") ?? Self.defaultRambleLocalLLMModel
        self.geminiEnabled = defaults.object(forKey: "dante.mac.geminiEnabled") as? Bool ?? false
        self.geminiProviderMode = GeminiProviderMode(
            rawValue: defaults.string(forKey: "dante.mac.geminiProviderMode") ?? ""
        ) ?? .byok
        self.geminiModelTier = GeminiModelTier(
            rawValue: defaults.string(forKey: "dante.mac.geminiModelTier") ?? ""
        ) ?? .balanced
        self.geminiHostedProxyBaseURL = defaults.string(forKey: "dante.mac.geminiHostedProxyBaseURL")
            ?? GeminiProxyEndpointValidator.defaultHostedProxyBaseURL
        self.geminiAllowSearchGrounding = defaults.object(forKey: "dante.mac.geminiAllowSearchGrounding") as? Bool ?? false
        self.geminiAllowMediaUpload = defaults.object(forKey: "dante.mac.geminiAllowMediaUpload") as? Bool ?? false
        self.geminiDisclosureAccepted = defaults.object(forKey: "dante.mac.geminiDisclosureAccepted") as? Bool ?? false
        self.cloudSyncEnabled = defaults.object(forKey: "dante.mac.cloudSyncEnabled") as? Bool ?? false
        self.enterpriseNDALocalOnly = defaults.object(forKey: "dante.mac.enterpriseNDALocalOnly") as? Bool ?? false
        self.selectedCameraUID = defaults.string(forKey: "dante.mac.selectedCameraUID") ?? ""
        self.framingPreviewShowCrosshair = defaults.object(forKey: "dante.mac.framingPreviewShowCrosshair") as? Bool ?? true
        self.framingPreviewShowRuleOfThirds = defaults.object(forKey: "dante.mac.framingPreviewShowRuleOfThirds") as? Bool ?? true
        self.framingPreviewMirrored = defaults.object(forKey: "dante.mac.framingPreviewMirrored") as? Bool ?? true
        self.framingPreviewDockSide = CameraPreviewDockSide(
            rawValue: defaults.string(forKey: "dante.mac.framingPreviewDockSide") ?? ""
        ) ?? .trailing
        self.framingPreviewSizePreset = CameraPreviewSizePreset(
            rawValue: defaults.string(forKey: "dante.mac.framingPreviewSizePreset") ?? ""
        ) ?? .compact
        self.framingPreviewAutoCheckOnPreRoll = defaults.object(forKey: "dante.mac.framingPreviewAutoCheckOnPreRoll") as? Bool ?? false
        self.framingPreviewAutoHideAfterPreRoll = defaults.object(forKey: "dante.mac.framingPreviewAutoHideAfterPreRoll") as? Bool ?? true
    }

    static let defaultRambleLocalLLMEndpoint = "http://127.0.0.1:11434"
    static let defaultRambleLocalLLMModel = ""

    /// Restores every user-configurable preference to its factory default.
    /// Intentionally preserves lifetime onboarding milestone `hasCompletedFirstSession`.
    func resetToDefaults() {
        notchWidth = Self.defaultWidth
        textAreaHeight = Self.defaultHeight
        speechLocale = Self.defaultLocale
        fontSizePreset = .lg
        teleprompterFontSize = Self.defaultFontSize
        editorFontSize = Self.defaultEditorFontSize
        fontFamilyPreset = .sans
        fontColorPreset = .white
        cueColorPreset = .white
        cueBrightness = .medium
        overlayMode = .pinned
        notchDisplayMode = .followMouse
        pinnedScreenID = 0
        floatingGlassEffect = false
        glassOpacity = Self.minGlassScrimOpacity
        overlayTransparency = false
        overlayTransparencyOpacity = Self.maxOverlayTransparencyOpacity
        followCursorWhenUndocked = false
        fullscreenScreenID = 0
        externalDisplayMode = .off
        externalScreenID = 0
        mirrorAxis = .horizontal
        elgatoAntiBlueFlareEnabled = false
        elgatoAutoRecoverDisplayLink = true
        listeningMode = .wordTracking
        speechEngine = .apple
        localModelFilename = ""
        scrollSpeed = 3
        showElapsedTime = true
        hideFromScreenShare = true
        keepScreenAwake = false
        readingPosition = .centered
        showParagraphDividers = false
        showLastSpokenWords = true
        showPhoneticHints = true
        selectedMicUID = ""
        autoNextPage = false
        autoNextPageDelay = 3
        browserServerEnabled = false
        browserServerPort = 7373
        directorModeEnabled = false
        directorServerPort = 7575
        appAppearance = .system
        hasDismissedSetupChecklist = false
        smartRetakeEnabled = true
        showPacingCoach = true
        if calibratedBaselineWPM != nil {
            calibratedBaselineWPM = nil
        }
        cloudSyncEnabled = false
        enterpriseNDALocalOnly = false
        iCloudSyncEnabled = true
        lanScriptSyncEnabled = false
        obsWebSocketEnabled = false
        obsHost = "127.0.0.1"
        obsPort = 4455
        obsPassword = ""
        obsAutoStartTeleprompter = true
        obsAutoStopTeleprompter = true
        synthesisVoiceID = "af_heart"
        appleSynthesisVoiceID = ""
        preferredSynthesisProvider = "automatic"
        synthesisSpeakingRate = 1.0
        allowDirectorSpokenCues = false
        screenCaptureCueDisclosureAccepted = false
        selectedSecondaryCueDeviceUID = ""
        usbLoopbackVerified = false
        obsTriggerRecordingOnStart = false
        obsStopRecordingOnStop = true
        takeExportFrameRate = 30
        resetRoughCutDefaults()
        readingMarginPercent = ReadingErgonomicsBounds.defaultMargin
        lineSpacingMultiplier = ReadingErgonomicsBounds.defaultLineSpacing
        eyeLineIndicatorStyle = .off
        emphasisColorPreset = .auto
        splitMarkdownOnHeadings = true
        markdownHeadingSplitLevel = .h1Only
        globalHotkeysEnabled = Self.defaultGlobalHotkeysEnabled
        preRollCountdown = .off
        preRollAudioCueEnabled = false
        displayMode = .teleprompter
        talkingPointsDefaultCardSeconds = 20
        talkingPointsShowNextPreview = true
        talkingPointsAutoAdvanceOnVoice = true
        resetSmartTextFit()
        speakabilityLinterEnabled = true
        speakabilityMaxWordsPerSentence = SpeakabilityConfiguration.defaultMaxWordsPerSentence
        speakabilityIncludePronunciationHints = false
        rambleLocalLLMEnabled = false
        rambleLocalLLMAllowLAN = false
        rambleLocalLLMEndpoint = Self.defaultRambleLocalLLMEndpoint
        rambleLocalLLMModel = Self.defaultRambleLocalLLMModel
        geminiEnabled = false
        geminiProviderMode = .byok
        geminiModelTier = .balanced
        geminiHostedProxyBaseURL = GeminiProxyEndpointValidator.defaultHostedProxyBaseURL
        geminiAllowSearchGrounding = false
        geminiAllowMediaUpload = false
        geminiDisclosureAccepted = false
        cloudSyncEnabled = false
        enterpriseNDALocalOnly = false
        selectedCameraUID = ""
        framingPreviewShowCrosshair = true
        framingPreviewShowRuleOfThirds = true
        framingPreviewMirrored = true
        framingPreviewDockSide = .trailing
        framingPreviewSizePreset = .compact
        framingPreviewAutoCheckOnPreRoll = false
        framingPreviewAutoHideAfterPreRoll = true
    }
}
