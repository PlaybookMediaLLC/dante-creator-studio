//
//  StudioWorkspaceCoordinator.swift
//  Dante for Creators
//
//  Thin root coordinator for the macOS Studio shell (`#146` Phase 3 / `MNT-2`, `COR-9`, `FAIL-6`, `SEC-5`):
//  - Owns `StudioStage` (`Write | Rehearse | Film | Review`) with persisted `lastActiveStage`
//  - Owns explicit `ActiveDocumentSource` (`.library(UUID)` vs `.externalFile(URL)`)
//  - Collapses 18 modal/popover booleans into mutually-exclusive `StudioModal?` & `StudioPopover?`
//  - Serializes stage transitions (blocking exit from Film while prompter is live)
//  - Gates shared-singleton bindings behind `attachesToSharedServices: Bool` so screenshot/preview tests never clobber live singletons
//

import Foundation
import Observation

enum StudioStage: String, CaseIterable, Identifiable, Codable, Sendable {
    case write
    case rehearse
    case film
    case review

    var id: String { rawValue }

    var title: String {
        switch self {
        case .write: return "Write"
        case .rehearse: return "Rehearse"
        case .film: return "Film"
        case .review: return "Review"
        }
    }

    /// Stage 3 uses the play glyph in the stage bar (`UX-2`) so returning users immediately spot filming.
    var barLabel: String {
        switch self {
        case .write: return "Write"
        case .rehearse: return "Rehearse"
        case .film: return "▶ Film"
        case .review: return "Review"
        }
    }

    var systemImage: String {
        switch self {
        case .write: return "pencil.line"
        case .rehearse: return "waveform.badge.mic"
        case .film: return "play.rectangle.fill"
        case .review: return "clock.arrow.circlepath"
        }
    }

    var shortcutDigit: String {
        switch self {
        case .write: return "1"
        case .rehearse: return "2"
        case .film: return "3"
        case .review: return "4"
        }
    }

    var accessibilityID: String {
        "macStudioStage_\(rawValue)"
    }
}

enum ActiveDocumentSource: Equatable, Sendable {
    case library(UUID)
    case externalFile(URL)

    var isExternalFile: Bool {
        if case .externalFile = self { return true }
        return false
    }

    var libraryScriptID: UUID? {
        if case .library(let id) = self { return id }
        return nil
    }

    var externalURL: URL? {
        if case .externalFile(let url) = self { return url }
        return nil
    }
}

enum StudioModal: Identifiable, Equatable {
    case settings(SettingsTab)
    case about
    case onboarding
    case ramble
    case paceCalibration
    case rehearsalStudio
    case pronunciationEditor
    case voiceoverStudio
    case keyboardShortcuts
    case whatMoved
    case featureGuide
    case createFolder
    case editFolder(DanteFolder)
    case importFromURL

    var id: String {
        switch self {
        case .settings(let tab): return "settings.\(tab.rawValue)"
        case .about: return "about"
        case .onboarding: return "onboarding"
        case .ramble: return "ramble"
        case .paceCalibration: return "paceCalibration"
        case .rehearsalStudio: return "rehearsalStudio"
        case .pronunciationEditor: return "pronunciationEditor"
        case .voiceoverStudio: return "voiceoverStudio"
        case .keyboardShortcuts: return "keyboardShortcuts"
        case .whatMoved: return "whatMoved"
        case .featureGuide: return "featureGuide"
        case .createFolder: return "createFolder"
        case .editFolder(let folder): return "editFolder.\(folder.id.uuidString)"
        case .importFromURL: return "importFromURL"
        }
    }
}

enum StudioPopover: Equatable, Sendable {
    case quickComposer
    case takesHistory
    case wpm
    case speakability
    case scriptProperties
}

enum StudioCommand: Equatable, Sendable {
    case selectStage(StudioStage)
    case toggleSidebar
    case toggleInspector
    case openSettings(SettingsTab)
    case openQuickComposer
    case openRamble
    case openTakesHistory
    case openOnboarding
    case openKeyboardShortcuts
    case openFeatureGuide
    case triggerTableRead
    case openPronunciationEditor
    case openVoiceoverStudio
    case formatForTeleprompter
    case startPrompter
    case newScript
    case importFromURL
}

/// `#if DEBUG`-only launch and layout flags (`SEC-5`): Release binaries always use the
/// unified stage layout and never inspect test launch arguments.
enum StudioFeatureFlags {
    static let lastActiveStageDefaultsKey = "dante.mac.lastActiveStage"
    static let whatMovedSeenDefaultsKey = "dante.mac.hasSeenStageWhatMovedV1"

    static var stageLayoutEnabled: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-DanteLegacyLayout") {
            return false
        }
        return true
        #else
        return true
        #endif
    }

    static var shouldResetOnboardingOnLaunch: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-DanteResetOnboarding")
        #else
        return false
        #endif
    }

    static var shouldSkipOnboardingOnLaunch: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-DanteSkipOnboarding")
        #else
        return false
        #endif
    }

    static var forcedInitialStage: StudioStage? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-DanteInitialStage"), idx + 1 < args.count {
            return StudioStage(rawValue: args[idx + 1].lowercased())
        }
        return nil
        #else
        return nil
        #endif
    }

    static var shouldForceClassicModeOnLaunch: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-DanteClassicMode")
        #else
        return false
        #endif
    }

    static var shouldSuppressWhatMovedSheet: Bool {
        #if BENCHMARK
        return true
        #else
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return true
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-DanteSkipOnboarding")
            || ProcessInfo.processInfo.arguments.contains("-DanteSeedDemoScripts") {
            return true
        }
        #endif
        return false
        #endif
    }
}

enum StageTransitionResult: Equatable, Sendable {
    case transitioned(StudioStage)
    case blocked(reason: String)
}

@Observable
@MainActor
final class StudioWorkspaceCoordinator {
    var activeStage: StudioStage
    var activeDocumentSource: ActiveDocumentSource?
    var isSidebarVisible: Bool
    var isInspectorVisible: Bool
    var activeModal: StudioModal? {
        didSet {
            if activeModal != nil {
                activePopover = nil
            }
        }
    }
    var activePopover: StudioPopover?
    var stageBlockedNotice: String?

    let attachesToSharedServices: Bool
    private let defaults: UserDefaults
    private var bindingToken: UUID?

    init(
        initialStage: StudioStage? = nil,
        hasPlayableContent: Bool = true,
        isSidebarVisible: Bool = true,
        isInspectorVisible: Bool = false,
        attachesToSharedServices: Bool = true,
        defaults: UserDefaults = .standard
    ) {
        self.attachesToSharedServices = attachesToSharedServices
        self.defaults = defaults
        self.isSidebarVisible = isSidebarVisible
        self.isInspectorVisible = isInspectorVisible

        if let forced = StudioFeatureFlags.forcedInitialStage {
            self.activeStage = forced
        } else if let initialStage {
            self.activeStage = initialStage
        } else if hasPlayableContent,
                  let savedRaw = defaults.string(forKey: StudioFeatureFlags.lastActiveStageDefaultsKey),
                  let savedStage = StudioStage(rawValue: savedRaw) {
            self.activeStage = savedStage
        } else {
            self.activeStage = .write
        }
    }

    /// Serializes transitions across stages (`FAIL-6`):
    /// - Blocks leaving `.film` while the teleprompter is active
    /// - Persists `lastActiveStage` so returning users reach Film in `<= 2` clicks (`J8`)
    @discardableResult
    func transition(
        to target: StudioStage,
        isPrompterActive: Bool,
        isDictationFinalizing: Bool = false,
        forceDiscardDictationTail: Bool = false,
        onBeforeTransition: (() -> Void)? = nil
    ) -> StageTransitionResult {
        if activeStage == target {
            stageBlockedNotice = nil
            return .transitioned(target)
        }
        if isPrompterActive && activeStage == .film && target != .film {
            let reason = "Stop Prompter to edit or rehearse."
            stageBlockedNotice = reason
            return .blocked(reason: reason)
        }
        if isDictationFinalizing && !forceDiscardDictationTail {
            let reason = "Finishing dictation…"
            stageBlockedNotice = reason
            return .blocked(reason: reason)
        }
        stageBlockedNotice = nil
        activePopover = nil
        onBeforeTransition?()
        activeStage = target
        if attachesToSharedServices {
            defaults.set(target.rawValue, forKey: StudioFeatureFlags.lastActiveStageDefaultsKey)
        }
        return .transitioned(target)
    }

    func presentModal(_ modal: StudioModal) {
        activePopover = nil
        activeModal = modal
    }

    func dismissModal() {
        activeModal = nil
    }

    func togglePopover(_ popover: StudioPopover) {
        guard activeModal == nil else { return }
        if activePopover == popover {
            activePopover = nil
        } else {
            activePopover = popover
        }
    }

    /// Responsive 3-pane breakpoint rule (`UX-1`):
    /// Below `1040pt`, opening Inspector auto-collapses Sidebar so Stage Canvas stays `>= 520pt`.
    func toggleInspector(windowWidth: CGFloat) {
        let nextVisible = !isInspectorVisible
        if nextVisible && windowWidth < 1040 {
            isSidebarVisible = false
        }
        isInspectorVisible = nextVisible
    }

    func toggleSidebar(windowWidth: CGFloat) {
        let nextVisible = !isSidebarVisible
        if nextVisible && windowWidth < 1040 {
            isInspectorVisible = false
        }
        isSidebarVisible = nextVisible
    }

    func attachBindingsIfAllowed(_ attach: (UUID) -> Void) {
        guard attachesToSharedServices, bindingToken == nil else { return }
        let token = UUID()
        bindingToken = token
        attach(token)
    }

    func detachBindingsIfMatched(_ detach: (UUID) -> Void) {
        guard let token = bindingToken else { return }
        bindingToken = nil
        detach(token)
    }
}
