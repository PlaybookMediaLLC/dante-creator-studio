import CloudKit
import DanteSynthesisKit
import Foundation
import SwiftUI
import UIKit

@MainActor
private final class BackgroundFetchGate {
    private var didComplete = false
    private let completionHandler: (UIBackgroundFetchResult) -> Void
    var timeoutTask: Task<Void, Never>?

    init(completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        self.completionHandler = completionHandler
    }

    func finish(_ result: UIBackgroundFetchResult) {
        guard !didComplete else { return }
        didComplete = true
        timeoutTask?.cancel()
        timeoutTask = nil
        completionHandler(result)
    }
}

@MainActor
final class IOSAppDelegate: NSObject, UIApplicationDelegate {
    private static weak var boundAppModel: AppModel?

    static func bind(model: AppModel) {
        boundAppModel = model
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        guard !CloudKitScriptSyncTransport.isPreviewOrTestEnvironment() else {
            return true
        }
        if CloudKitScriptSyncTransport.hasCloudKitEntitlement()
            && CloudKitScriptSyncTransport.hasAPNSEntitlement() {
            application.registerForRemoteNotifications()
        }
        return true
    }

    /// Uses the completion-handler delegate with a strict 25-second deadline so
    /// iOS's 30-second background watchdog is never exceeded even if CloudKit stalls.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard CloudKitScriptSyncTransport.isScriptSyncNotification(userInfo),
              let model = Self.boundAppModel else {
            completionHandler(.noData)
            return
        }

        let gate = BackgroundFetchGate(completionHandler: completionHandler)
        gate.timeoutTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled else { return }
            gate.finish(.failed)
        }

        Task { @MainActor in
            let pullResult = await model.handleRemoteCloudKitNotification()
            switch pullResult {
            case .newData:
                gate.finish(.newData)
            case .noData:
                gate.finish(.noData)
            case .failed:
                gate.finish(.failed)
            }
        }
    }
}

@main
struct TextreamiOSApp: App {
    @UIApplicationDelegateAdaptor(IOSAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: AppModel

    init() {
        let initialModel = AppModel()
        #if DEBUG
        Self.applyDebugLaunchArguments(to: initialModel)
        #endif
        _model = State(initialValue: initialModel)
        IOSAppDelegate.bind(model: initialModel)
        SpeechResourceArbiter.shared.installSystemWatchdogs()
        AudioRoutingCoordinator.shared.installSystemObservers()
        _ = RecordingCueScheduler.shared
    }

    #if DEBUG
    private static func applyDebugLaunchArguments(to model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-DanteThemeDark") {
            model.appAppearance = .dark
            model.markOnboardingCompleted()
        } else if args.contains("-DanteThemeLight") {
            model.appAppearance = .light
            model.markOnboardingCompleted()
        }
        if args.contains("-DanteSeedDemoScripts") && model.scripts.count < 3 {
            let yt = model.createScriptFromTemplate(CreatorPreset.preset(for: .youtubeStudio))
            model.togglePin(scriptID: yt.id)
            let shorts = model.createScriptFromTemplate(CreatorPreset.preset(for: .shortsReels))
            model.togglePin(scriptID: shorts.id)
            _ = model.createScriptFromTemplate(CreatorPreset.preset(for: .podcastInterview))
            _ = model.createScriptFromTemplate(CreatorPreset.preset(for: .keynoteLive))
            model.selectScript(shorts)
        }
        if args.contains("-DanteSpeakabilityEditorPreview") || args.contains("-DanteSpeakabilitySheetPreview") {
            model.markOnboardingCompleted()
            model.speakabilityLinterEnabled = true
            model.speakabilityMaxWordsPerSentence = 22
            model.script = Self.speakabilityPreviewScript
        }
    }
    #endif

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                debugRootView
                #else
                RootView(model: model)
                    .preferredColorScheme(model.appAppearance.colorScheme)
                #endif
            }
            .onOpenURL { url in
                guard url.isFileURL, ScriptImportFormat.isSupported(url: url) else { return }
                Task {
                    _ = try? await model.importDocument(from: url, options: model.defaultImportOptions)
                }
            }
            .task {
                guard !CloudKitScriptSyncTransport.isPreviewOrTestEnvironment() else { return }
                await model.startCloudSyncOnLaunch()
            }
            .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
                guard !CloudKitScriptSyncTransport.isPreviewOrTestEnvironment() else { return }
                Task { @MainActor in
                    await model.handleCloudAccountChanged()
                }
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard !CloudKitScriptSyncTransport.isPreviewOrTestEnvironment() else { return }
            switch newPhase {
            case .active:
                Task { await model.handleSceneDidBecomeActive() }
            case .background:
                model.handleSceneDidEnterBackground()
            default:
                break
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .inactive || newPhase == .background {
                AudioRoutingCoordinator.shared.handleAppSceneInactiveOrBackgrounded()
            }
        }
    }

    #if DEBUG
    @ViewBuilder
    private var debugRootView: some View {
        let args = ProcessInfo.processInfo.arguments
        let schemeOverride: ColorScheme? = {
            if args.contains("-DanteThemeDark") { return .dark }
            if args.contains("-DanteThemeLight") { return .light }
            return model.appAppearance.colorScheme
        }()

        Group {
            if args.contains("-TextreamGalleryPreview") {
                SavedRecordingsGallery(store: Self.galleryPreviewStore())
            } else if args.contains("-TextreamSettingsPreview") {
                SettingsView(model: model)
            } else if args.contains("-TextreamPromptPreview") {
                PromptSessionView(configuration: Self.promptPreviewConfiguration())
                    .preferredColorScheme(.dark)
            } else if args.contains("-TextreamOuterDisplayPreview") {
                OuterDisplayPromptPreview(configuration: Self.promptPreviewConfiguration())
            } else if args.contains("-DanteLibraryPreview") {
                ScriptLibrarySheet(model: model)
            } else if args.contains("-DanteQuickComposerPreview") {
                QuickComposerSheet(model: model)
            } else if args.contains("-DanteStudioRemoteScriptsPreview") {
                StudioRemoteView(
                    model: model,
                    previewHostName: "Studio MacBook Pro",
                    previewState: Self.previewStudioRemoteState(),
                    previewScripts: Self.previewStudioRemoteScripts(),
                    previewInitialTab: .scripts,
                    previewLANSyncEnabled: true
                )
            } else if args.contains("-DanteStudioRemotePreview") {
                StudioRemoteView(
                    model: model,
                    previewHostName: "Studio MacBook Pro",
                    previewState: Self.previewStudioRemoteState(),
                    previewScripts: Self.previewStudioRemoteScripts(),
                    previewInitialTab: .controls,
                    previewLANSyncEnabled: true
                )
            } else if args.contains("-DanteCameraRigPreview") {
                PromptSessionView(
                    configuration: Self.cameraRigPreviewConfiguration(),
                    usesCameraRigPreviewFixture: true
                )
                .preferredColorScheme(.dark)
            } else if args.contains("-DanteSpeakabilitySheetPreview") {
                RootView(model: model, initialShowSpeakabilitySheet: true)
            } else if args.contains("-DanteSpeakabilityEditorPreview") {
                RootView(model: model)
            } else if args.contains("-DanteRamblePreview") {
                IOSRambleSheet(
                    model: model,
                    initialPresetID: .shortsReels,
                    previewInitialTranscript: Self.previewRambleTranscript,
                    previewInitialPane: .diff
                )
            } else {
                RootView(model: model)
            }
        }
        .preferredColorScheme(schemeOverride)
    }

    private static let speakabilityPreviewScript = """
    [smile at lens] Welcome back creators, today we are walking through the complete studio setup that lets you record crisp 4K episodes for under $1,200 while keeping natural eye contact and pacing every single beat without running out of breath on camera.

    [pause] She sells seashells by the seashore while we regularly review rural revenue results.

    When you write a dense wall of text without any line breaks or natural pause cues it looks fine in a document editor, yet the moment it starts scrolling across a teleprompter mirror every line blurs together. Adding short spoken beats keeps your delivery relaxed. Your audience hears confidence instead of rushed breathing. Give your eyes an easy anchor every few lines so you can stay connected to the lens.
    """

    private static func previewStudioRemoteState() -> StudioRemoteState {
        StudioRemoteState(
            highlightedCharCount: 186,
            totalCharCount: 310,
            isActive: true,
            isDone: false,
            isListening: true,
            fontColor: "#ffffff",
            cueColor: "#38bdf8",
            lastSpokenText: "studio videos in a single take",
            audioLevels: [0.3, 0.7, 0.5, 0.8],
            pageIndex: 0,
            pageCount: 3,
            currentWPM: 152,
            paceDeltaSeconds: 0,
            elapsedSeconds: 74,
            retakeCount: 1,
            scriptTitle: "How I Shoot 4K Studio Videos",
            scrollSpeed: 3.0,
            activeScriptID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")
        )
    }

    private static func previewStudioRemoteScripts() -> [StudioRemoteScriptSummary] {
        [
            StudioRemoteScriptSummary(
                id: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
                title: "How I Shoot 4K Studio Videos",
                previewSnippet: "Stay locked on the lens while Dante tracks your natural voice across three camera angles.",
                pageCount: 3,
                spokenWordCount: 412,
                estimatedSeconds: 165,
                targetWPM: 150,
                presetID: .youtubeStudio,
                isPinned: true,
                updatedAt: Date()
            ),
            StudioRemoteScriptSummary(
                id: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
                title: "60-Second Lighting Breakdown",
                previewSnippet: "One key light, one hair rim, and a subtle studio backdrop — here is the exact layout.",
                pageCount: 1,
                spokenWordCount: 148,
                estimatedSeconds: 54,
                targetWPM: 165,
                presetID: .shortsReels,
                isPinned: true,
                updatedAt: Date().addingTimeInterval(-3600)
            ),
            StudioRemoteScriptSummary(
                id: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!,
                title: "Q3 Product Launch Keynote",
                previewSnippet: "Good morning everyone. Today we are unveiling the fastest creator studio workflow we have ever built.",
                pageCount: 5,
                spokenWordCount: 890,
                estimatedSeconds: 396,
                targetWPM: 135,
                presetID: .keynoteLive,
                isPinned: false,
                updatedAt: Date().addingTimeInterval(-14_400)
            )
        ]
    }
    #endif

    #if DEBUG
    @MainActor
    private static func galleryPreviewStore() -> SavedRecordingsStore {
        SavedRecordingsStore(
            previewRecordings: [
                previewRecording(id: "landscape", size: CGSize(width: 640, height: 360), color: .systemIndigo, subjectOffset: -0.16),
                previewRecording(id: "portrait", size: CGSize(width: 360, height: 640), color: .systemOrange, subjectOffset: 0.08),
                previewRecording(id: "square", size: CGSize(width: 480, height: 480), color: .systemTeal, subjectOffset: -0.08),
                previewRecording(id: "landscape-2", size: CGSize(width: 640, height: 360), color: .systemPink, subjectOffset: 0.18),
                previewRecording(id: "portrait-2", size: CGSize(width: 360, height: 640), color: .systemBlue, subjectOffset: -0.12),
                previewRecording(id: "square-2", size: CGSize(width: 480, height: 480), color: .systemPurple, subjectOffset: 0.14),
                previewRecording(id: "landscape-3", size: CGSize(width: 640, height: 360), color: .systemMint, subjectOffset: -0.20),
                previewRecording(id: "portrait-3", size: CGSize(width: 360, height: 640), color: .systemRed, subjectOffset: 0.04)
            ]
        )
    }

    @MainActor
    private static func previewRecording(
        id: String,
        size: CGSize,
        color: UIColor,
        subjectOffset: CGFloat
    ) -> SavedRecording {
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { context in
            let cg = context.cgContext
            let bounds = CGRect(origin: .zero, size: size)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let colors = [
                color.withAlphaComponent(0.86).cgColor,
                color.withAlphaComponent(0.30).cgColor,
                UIColor.black.cgColor
            ] as CFArray
            let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 0.55, 1])!
            cg.drawLinearGradient(
                gradient,
                start: CGPoint(x: size.width * 0.15, y: 0),
                end: CGPoint(x: size.width * 0.85, y: size.height),
                options: []
            )

            // A softly lit studio backdrop gives the gallery a real-world feel
            // without tying App Store captures to a private camera recording.
            UIColor.white.withAlphaComponent(0.12).setFill()
            let window = CGRect(
                x: size.width * 0.08,
                y: size.height * 0.10,
                width: size.width * 0.34,
                height: size.height * 0.45
            )
            UIBezierPath(roundedRect: window, cornerRadius: min(size.width, size.height) * 0.025).fill()

            UIColor.white.withAlphaComponent(0.05).setFill()
            UIBezierPath(
                roundedRect: CGRect(
                    x: size.width * 0.64,
                    y: size.height * 0.14,
                    width: size.width * 0.25,
                    height: size.height * 0.25
                ),
                cornerRadius: min(size.width, size.height) * 0.04
            ).fill()

            let subjectX = size.width * (0.53 + subjectOffset)
            UIColor.black.withAlphaComponent(0.72).setFill()
            let headDiameter = min(size.width, size.height) * 0.24
            UIBezierPath(
                ovalIn: CGRect(
                    x: subjectX - headDiameter / 2,
                    y: size.height * 0.31,
                    width: headDiameter,
                    height: headDiameter
                )
            ).fill()
            UIBezierPath(
                ovalIn: CGRect(
                    x: subjectX - size.width * 0.27,
                    y: size.height * 0.52,
                    width: size.width * 0.54,
                    height: size.height * 0.62
                )
            ).fill()

            UIColor.white.withAlphaComponent(0.10).setStroke()
            cg.setLineWidth(min(size.width, size.height) * 0.012)
            cg.strokeEllipse(in: CGRect(
                x: subjectX - headDiameter / 2,
                y: size.height * 0.31,
                width: headDiameter,
                height: headDiameter
            ))

            UIColor.black.withAlphaComponent(0.18).setFill()
            cg.fill(CGRect(x: 0, y: size.height * 0.72, width: size.width, height: size.height * 0.28))
            cg.stroke(bounds.insetBy(dx: 0.5, dy: 0.5))
        }
        return SavedRecording(
            assetIdentifier: id,
            thumbnail: image,
            createdAt: .now.addingTimeInterval(TimeInterval(-3_600 * id.count)),
            duration: TimeInterval(5 + id.count * 9)
        )
    }

    private static func promptPreviewConfiguration() -> PromptSessionConfiguration {
        PromptSessionConfiguration(
            script: """
            Stay on script. Keep eye contact. [smile]

            Dante follows every word you say and keeps the last spoken line close to the camera.

            Read naturally, speak confidently, and never lose your place.
            """,
            sessionMode: .read,
            cameraEnabled: false,
            followMode: .classic,
            mirrorEnabled: true,
            mirrorAxis: .horizontal,
            readingPosition: .nearCamera,
            scrollSpeed: 0.5,
            fontFamily: .sans,
            fontSize: .lg,
            textColor: .white,
            cueColor: .blue,
            cueBrightness: .medium,
            overlayOpacity: 0.52,
            speechLocaleIdentifier: "en-US"
        )
    }

    private static func cameraRigPreviewConfiguration() -> PromptSessionConfiguration {
        PromptSessionConfiguration(
            script: """
            Lock focus on your eyes before you hit record. [pause]

            Dante keeps 4K 60fps capture, live wireless mic peak metering, and 9:16 social safe zones right in your eyeline.
            """,
            sessionMode: .record,
            cameraEnabled: true,
            followMode: .wordTracking,
            mirrorEnabled: false,
            mirrorAxis: .horizontal,
            readingPosition: .nearCamera,
            scrollSpeed: 3.0,
            fontFamily: .sans,
            fontSize: .lg,
            textColor: .white,
            cueColor: .yellow,
            cueBrightness: .bright,
            overlayOpacity: 0.35,
            speechLocaleIdentifier: "en-US",
            targetWPM: 165,
            scriptTitle: "9:16 Pro Camera Rig",
            captureRigSettings: CaptureRigSettings(
                resolution: .uhd4K,
                frameRate: .fps60,
                preferredAudioInputUID: nil,
                showSocialSafeZones: true,
                showRuleOfThirdsGrid: true
            )
        )
    }
    private static let previewRambleTranscript = """
    Um, hey everyone, so today I want to build — wait no, today I want to show you how I shoot 60 second videos in one single take. You know, most creators spend, like, two hours writing a rigid script, and honestly it sounds robotic on camera. Instead, just hit Ramble, talk naturally about your idea, and Dante strips the filler words, cleans up your restarts, and breaks every sentence into comfortable teleprompter lines that fit your exact target runtime.
    """
    #endif
}
