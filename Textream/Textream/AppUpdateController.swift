//
//  AppUpdateController.swift
//  Dante for Creators
//
//  Creator-safe automatic background update coordinator powered by Sparkle 2
//  for direct Developer ID macOS builds. Compiled out completely in Mac App
//  Store builds (`APP_STORE`).
//

import AppKit
import DanteSynthesisKit
import Foundation
import Observation
import OSLog

#if !APP_STORE
import Sparkle
#endif

// MARK: - Activity Snapshot & Pure Policy (100% Unit-Testable)

/// Captures live studio state so automatic update checks, prompts, and
/// relaunches never disrupt an active teleprompter take, local speech model
/// download, or unsaved script session.
struct AppUpdateActivitySnapshot: Equatable, Sendable {
    var isTeleprompterShowing: Bool
    var isDirectorReading: Bool
    var isSpeechRecognizerActive: Bool
    var hasActiveModelDownload: Bool
    var hasUnsavedChanges: Bool
    var launchedExternally: Bool

    /// True whenever the teleprompter or speech tracking is actively running.
    var isPrompterBusy: Bool {
        isTeleprompterShowing
            || isDirectorReading
            || isSpeechRecognizerActive
    }

    /// True whenever live teleprompter audio/UI or heavy model downloads are active.
    var isStudioBusy: Bool {
        isPrompterBusy || hasActiveModelDownload
    }
}

enum AppUpdateCheckDecision: Equatable, Sendable {
    case allow
    case deferWithReason(String)
}

enum AppUpdatePolicy {
    static let expectedEd25519PublicKeyByteCount = 32

    /// Returns true only when `raw` is a non-empty, non-zero Base64-encoded
    /// 32-byte Ed25519 public key.
    static func isValidEd25519PublicKey(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let decoded = Data(base64Encoded: trimmed),
              decoded.count == expectedEd25519PublicKeyByteCount,
              decoded.contains(where: { $0 != 0 }) else {
            return false
        }
        return true
    }

    /// Requires HTTPS feed URLs with an explicit host so updates never fetch over plaintext HTTP.
    static func isAllowedFeedURL(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    static func canStartAutomaticUpdater(
        isAppStoreBuild: Bool,
        isRunningTests: Bool,
        isBenchmark: Bool,
        launchedExternally: Bool,
        hasValidPublicKey: Bool,
        hasValidFeedURL: Bool
    ) -> Bool {
        guard !isAppStoreBuild,
              !isRunningTests,
              !isBenchmark,
              !launchedExternally,
              hasValidPublicKey,
              hasValidFeedURL else {
            return false
        }
        return true
    }

    /// Background checks are deferred whenever the studio is busy or launched externally via `dante://`.
    /// Manual user-initiated checks are deferred only while the teleprompter is live.
    static func shouldAllowUpdateCheck(
        isUserInitiated: Bool,
        activity: AppUpdateActivitySnapshot
    ) -> AppUpdateCheckDecision {
        if isUserInitiated {
            if activity.isPrompterBusy {
                return .deferWithReason("Stop the active teleprompter session before checking for updates.")
            }
            return .allow
        }

        if activity.launchedExternally {
            return .deferWithReason("Background update checks are paused during external dante:// sessions.")
        }
        if activity.isStudioBusy {
            return .deferWithReason("Background update checks are paused while a studio session or model download is active.")
        }
        return .allow
    }

    /// Never force-relaunch while filming, downloading a model, or holding unsaved script edits.
    static func shouldPostponeRelaunch(activity: AppUpdateActivitySnapshot) -> Bool {
        activity.isStudioBusy || activity.hasUnsavedChanges
    }

    /// Never steal focus with a scheduled update modal during a live session or external deep-link run.
    static func shouldPresentScheduledPrompt(activity: AppUpdateActivitySnapshot) -> Bool {
        !activity.isStudioBusy && !activity.launchedExternally
    }

    /// Returns a clear user-facing explanation when an immediate restart cannot proceed yet.
    static func busyInstallMessage(for activity: AppUpdateActivitySnapshot) -> String? {
        if activity.isPrompterBusy {
            return "Stop the active teleprompter session before restarting to install the update."
        }
        if activity.hasActiveModelDownload {
            return "Wait for the active speech model download to finish before restarting to install the update."
        }
        return nil
    }
}

// MARK: - Observable Update Status

enum AppUpdateStatus: Equatable, Sendable {
    case idle
    case unconfigured
    case checking
    case updateAvailable(version: String)
    case downloading(version: String)
    case readyToInstall(version: String)
    case upToDate(checkedAt: Date)
    case error(String)

    var badgeLabel: String {
        switch self {
        case .idle:
            return "Ready"
        case .unconfigured:
            return "Not configured"
        case .checking:
            return "Checking…"
        case .updateAvailable(let version):
            return "v\(version) available"
        case .downloading(let version):
            return "Downloading v\(version)…"
        case .readyToInstall(let version):
            return "v\(version) ready"
        case .upToDate:
            return "Up to date"
        case .error:
            return "Check failed"
        }
    }
}

// MARK: - Update Controller

@Observable
@MainActor
final class AppUpdateController: NSObject {
    static let shared = AppUpdateController()

    #if APP_STORE
    static let isSupportedByBuild = false
    #else
    static let isSupportedByBuild = true
    #endif

    private static let deferralErrorDomain = "com.playbookinteractivemediallc.app.update-deferral"
    private static let deferralErrorCode = 1001

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? DanteAppLinks.bundleIdentifier,
        category: "AppUpdates"
    )

    private(set) var status: AppUpdateStatus = .idle
    private(set) var canCheckForUpdates: Bool = false
    private(set) var lastUpdateCheckDate: Date?
    private(set) var isReadyToInstallBannerDismissed: Bool = false

    /// Retained independently of `status` so transient busy notices never erase a
    /// downloaded, EdDSA-verified update or strand Sparkle's install handler.
    private(set) var stagedUpdateVersion: String?
    /// Tracks a gentle reminder surfaced when a scheduled prompt was deferred.
    private(set) var availableUpdateVersion: String?
    /// Transient, non-destructive notice shown if a restart/check was deferred while busy.
    private(set) var deferralNotice: String?

    var automaticallyChecksForUpdates: Bool = true {
        didSet {
            #if !APP_STORE
            guard !isSyncingFromUpdater else { return }
            pendingAutoCheckOverride = automaticallyChecksForUpdates
            if let updater = standardController?.updater {
                if updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates {
                    updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
                }
                pendingAutoCheckOverride = nil
            }
            if !automaticallyChecksForUpdates && automaticallyDownloadsUpdates {
                automaticallyDownloadsUpdates = false
            }
            #endif
        }
    }

    var automaticallyDownloadsUpdates: Bool = true {
        didSet {
            #if !APP_STORE
            guard !isSyncingFromUpdater else { return }
            pendingAutoDownloadOverride = automaticallyDownloadsUpdates
            if let updater = standardController?.updater {
                if updater.automaticallyDownloadsUpdates != automaticallyDownloadsUpdates {
                    updater.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
                }
                pendingAutoDownloadOverride = nil
            }
            #endif
        }
    }

    var readyToInstallVersion: String? {
        stagedUpdateVersion
    }

    /// True whenever the user can manually trigger an update check (including
    /// lazily starting Sparkle before the 2s deferred startup or after reopening
    /// from an external `dante://` launch).
    var canTriggerManualCheck: Bool {
        #if APP_STORE
        return false
        #else
        guard isConfiguredForSignedUpdates else { return false }
        return hasStartedUpdater ? canCheckForUpdates : true
        #endif
    }

    var isConfiguredForSignedUpdates: Bool {
        #if APP_STORE
        return false
        #else
        let info = Bundle.main.infoDictionary
        let key = info?["SUPublicEDKey"] as? String
        let feed = info?["SUFeedURL"] as? String
        return AppUpdatePolicy.isValidEd25519PublicKey(key)
            && AppUpdatePolicy.isAllowedFeedURL(feed)
        #endif
    }

    #if !APP_STORE
    @ObservationIgnored private var standardController: SPUStandardUpdaterController?
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?
    @ObservationIgnored private var deferredInstallHandler: (() -> Void)?
    @ObservationIgnored private var hasScheduledStartup = false
    @ObservationIgnored private var hasStartedUpdater = false
    @ObservationIgnored private var isSyncingFromUpdater = false
    @ObservationIgnored private var pendingAutoCheckOverride: Bool?
    @ObservationIgnored private var pendingAutoDownloadOverride: Bool?
    #endif

    private override init() {
        super.init()
        #if APP_STORE
        status = .unconfigured
        canCheckForUpdates = false
        #else
        if !isConfiguredForSignedUpdates {
            status = .unconfigured
        }
        #endif
    }

    // MARK: - Lifecycle

    /// Schedules asynchronous Sparkle initialization well after first frame so
    /// desktop launch latency benchmarks remain unaffected. Safe to call again
    /// when reopening from an external `dante://` accessory launch.
    func scheduleStartupIfEligible() {
        #if !APP_STORE
        guard !hasScheduledStartup && !hasStartedUpdater else { return }

        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #if BENCHMARK
        let isBenchmark = true
        #else
        let isBenchmark = false
        #endif

        // Local Debug builds run under App Sandbox without Sparkle XPC exceptions.
        #if DEBUG
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil {
            return
        }
        #endif

        let info = Bundle.main.infoDictionary
        let eligible = AppUpdatePolicy.canStartAutomaticUpdater(
            isAppStoreBuild: false,
            isRunningTests: isRunningTests,
            isBenchmark: isBenchmark,
            launchedExternally: TextreamService.shared.launchedExternally,
            hasValidPublicKey: AppUpdatePolicy.isValidEd25519PublicKey(info?["SUPublicEDKey"] as? String),
            hasValidFeedURL: AppUpdatePolicy.isAllowedFeedURL(info?["SUFeedURL"] as? String)
        )

        guard eligible else {
            if !isRunningTests && !isBenchmark && !TextreamService.shared.launchedExternally && !isConfiguredForSignedUpdates {
                status = .unconfigured
                Self.logger.info("Sparkle auto-updater inactive: SUPublicEDKey or SUFeedURL is not configured in this build.")
            }
            return
        }

        hasScheduledStartup = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.startUpdaterIfNeeded()
        }
        #endif
    }

    func checkForUpdates() {
        #if !APP_STORE
        guard isConfiguredForSignedUpdates else {
            status = .unconfigured
            return
        }

        if stagedUpdateVersion != nil || deferredInstallHandler != nil {
            installStagedUpdateNow()
            return
        }

        let decision = AppUpdatePolicy.shouldAllowUpdateCheck(
            isUserInitiated: true,
            activity: currentActivitySnapshot()
        )
        if case .deferWithReason(let reason) = decision {
            deferralNotice = reason
            return
        }

        deferralNotice = nil
        startUpdaterIfNeeded()

        guard let controller = standardController, controller.updater.canCheckForUpdates else {
            return
        }

        status = .checking
        isReadyToInstallBannerDismissed = false
        controller.checkForUpdates(nil)
        #endif
    }

    /// Triggers installation and relaunch for an already-downloaded, EdDSA-verified update.
    func installStagedUpdateNow() {
        #if !APP_STORE
        let snapshot = currentActivitySnapshot()
        if let busyMessage = AppUpdatePolicy.busyInstallMessage(for: snapshot) {
            // Preserve stagedUpdateVersion and deferredInstallHandler so the user
            // can still trigger the restart as soon as the session/download finishes.
            deferralNotice = busyMessage
            return
        }

        deferralNotice = nil

        if snapshot.hasUnsavedChanges {
            guard TextreamService.shared.confirmSaveOrDiscardBeforeRestart() else {
                return
            }
        }

        if let handler = deferredInstallHandler {
            handler()
        } else if let controller = standardController, controller.updater.canCheckForUpdates {
            controller.checkForUpdates(nil)
        }
        #endif
    }

    func dismissReadyBanner() {
        isReadyToInstallBannerDismissed = true
    }

    /// Restores automatic update toggles back to their recommended defaults.
    func resetPreferencesToDefaults() {
        #if !APP_STORE
        automaticallyChecksForUpdates = true
        automaticallyDownloadsUpdates = true
        #endif
    }

    // MARK: - Live Activity Helper

    func currentActivitySnapshot() -> AppUpdateActivitySnapshot {
        let service = TextreamService.shared
        let recognizer = service.overlayController.speechRecognizer
        return AppUpdateActivitySnapshot(
            isTeleprompterShowing: service.overlayController.isShowing,
            isDirectorReading: service.directorIsReading,
            isSpeechRecognizerActive: recognizer.isListening || recognizer.isStarting,
            hasActiveModelDownload: ModelDownloadManager.shared.hasActiveDownload
                || SynthesisModelManager.shared.hasActiveDownload,
            hasUnsavedChanges: service.hasUnsavedChanges,
            launchedExternally: service.launchedExternally
        )
    }

    // MARK: - Sparkle Wiring

    #if !APP_STORE
    private func startUpdaterIfNeeded() {
        guard !hasStartedUpdater else { return }
        hasStartedUpdater = true

        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        standardController = controller

        let updater = controller.updater
        // Enforce zero-telemetry invariant regardless of stored defaults.
        updater.sendsSystemProfile = false

        // Apply any user toggle edits made before the deferred startup timer fired.
        if let pendingAutoCheck = pendingAutoCheckOverride {
            updater.automaticallyChecksForUpdates = pendingAutoCheck
            pendingAutoCheckOverride = nil
        }
        if let pendingAutoDownload = pendingAutoDownloadOverride {
            updater.automaticallyDownloadsUpdates = pendingAutoDownload
            pendingAutoDownloadOverride = nil
        }

        isSyncingFromUpdater = true
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        lastUpdateCheckDate = updater.lastUpdateCheckDate
        isSyncingFromUpdater = false

        canCheckObservation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
            guard let canCheck = change.newValue else { return }
            Task { @MainActor [weak self] in
                self?.canCheckForUpdates = canCheck
            }
        }

        controller.startUpdater()
        canCheckForUpdates = updater.canCheckForUpdates
        Self.logger.info("Sparkle auto-updater started (autoCheck=\(updater.automaticallyChecksForUpdates, privacy: .public), autoDownload=\(updater.automaticallyDownloadsUpdates, privacy: .public)).")
    }
    #endif
}

// MARK: - Sparkle Delegates (Direct Builds Only)

#if !APP_STORE
extension AppUpdateController: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        let isUserInitiated = (updateCheck == .updates)
        let decision = AppUpdatePolicy.shouldAllowUpdateCheck(
            isUserInitiated: isUserInitiated,
            activity: currentActivitySnapshot()
        )
        if case .deferWithReason(let reason) = decision {
            throw NSError(
                domain: Self.deferralErrorDomain,
                code: Self.deferralErrorCode,
                userInfo: [NSLocalizedDescriptionKey: reason]
            )
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        deferralNotice = nil
        Self.logger.info("Found signed update v\(version, privacy: .public) (build \(item.versionString, privacy: .public)).")
        if updater.automaticallyDownloadsUpdates {
            status = .downloading(version: version)
        } else {
            availableUpdateVersion = version
            status = .updateAvailable(version: version)
        }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        let now = Date()
        lastUpdateCheckDate = updater.lastUpdateCheckDate ?? now
        availableUpdateVersion = nil
        if stagedUpdateVersion == nil {
            status = .upToDate(checkedAt: now)
        }
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        deferralNotice = nil
        status = .downloading(version: item.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        Self.logger.info("Downloaded and verified update v\(item.displayVersionString, privacy: .public).")
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: any Error) {
        Self.logger.error("Failed to download update v\(item.displayVersionString, privacy: .public): \(error.localizedDescription, privacy: .public)")
        if stagedUpdateVersion == nil {
            status = .error(error.localizedDescription)
        }
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        let version = item.displayVersionString
        deferredInstallHandler = immediateInstallHandler
        stagedUpdateVersion = version
        availableUpdateVersion = nil
        deferralNotice = nil
        status = .readyToInstall(version: version)
        isReadyToInstallBannerDismissed = false
        Self.logger.info("Verified update v\(version, privacy: .public) staged for silent install on quit or user relaunch.")
        return true
    }

    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        let snapshot = currentActivitySnapshot()
        guard AppUpdatePolicy.shouldPostponeRelaunch(activity: snapshot) else {
            return false
        }
        let version = item.displayVersionString
        deferredInstallHandler = installHandler
        stagedUpdateVersion = version
        availableUpdateVersion = nil
        status = .readyToInstall(version: version)
        isReadyToInstallBannerDismissed = false
        Self.logger.info("Postponed relaunch for v\(version, privacy: .public) until studio session finishes.")
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        let nsError = error as NSError
        // Ignore intentional creator-safe deferrals so background skips never look like failures.
        if nsError.domain == Self.deferralErrorDomain && nsError.code == Self.deferralErrorCode {
            return
        }
        if nsError.domain == SUSparkleErrorDomain {
            let ignoredCodes: Set<Int> = [
                Int(SUError.noUpdateError.rawValue),
                Int(SUError.installationCanceledError.rawValue),
                Int(SUError.installationAuthorizeLaterError.rawValue),
            ]
            if ignoredCodes.contains(nsError.code) {
                return
            }
        }
        Self.logger.warning("Update cycle aborted: \(error.localizedDescription, privacy: .public)")
        if stagedUpdateVersion == nil {
            status = .error(error.localizedDescription)
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        lastUpdateCheckDate = updater.lastUpdateCheckDate ?? Date()
        if let nsError = error as NSError?,
           nsError.domain == Self.deferralErrorDomain && nsError.code == Self.deferralErrorCode {
            return
        }
        if error == nil, stagedUpdateVersion == nil {
            if case .checking = status {
                status = .upToDate(checkedAt: Date())
            }
        }
    }
}

extension AppUpdateController: SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool {
        true
    }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated {
            AppUpdatePolicy.shouldPresentScheduledPrompt(activity: currentActivitySnapshot())
        }
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        let version = update.displayVersionString
        guard !handleShowingUpdate else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.stagedUpdateVersion == nil {
                self.availableUpdateVersion = version
                self.status = .updateAvailable(version: version)
            }
        }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.availableUpdateVersion = nil
            if case .updateAvailable = self.status {
                self.status = .idle
            }
        }
    }
}
#endif
