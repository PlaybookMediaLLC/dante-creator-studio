//
//  DanteScreenshotCaptureTests.swift
//  TextreamTests
//
//  Opt-in macOS UI screenshot renderer for visual QA (runs only when
//  DANTE_CAPTURE_SCREENSHOTS=1 is set in the environment).
//

import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import Textream

@MainActor
final class DanteScreenshotCaptureTests: XCTestCase {

    func testCaptureMacOSStudioScreenshots() throws {
        let env = ProcessInfo.processInfo.environment
        let shouldCapture = env["DANTE_CAPTURE_SCREENSHOTS"] ?? env["TEST_RUNNER_DANTE_CAPTURE_SCREENSHOTS"]
        guard shouldCapture == "1" else { return }

        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-screenshots", isDirectory: true)
        try? FileManager.default.removeItem(at: outputDir)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        print("DANTE_SCREENSHOT_DIR_OUT=\(outputDir.path)")

        seedDemoWorkspace()

        let captures: [(filename: String, appearance: AppAppearance, scheme: ColorScheme, view: StudioWorkspaceView, composer: Bool)] = [
            ("macos-dark-library.png", .dark, .dark, .library, false),
            ("macos-dark-composer.png", .dark, .dark, .library, true),
            ("macos-dark-editor.png", .dark, .dark, .editor, false),
            ("macos-light-library.png", .light, .light, .library, false),
            ("macos-light-composer.png", .light, .light, .library, true),
            ("macos-light-editor.png", .light, .light, .editor, false)
        ]

        for item in captures {
            NotchSettings.shared.appAppearance = item.appearance
            item.appearance.applyToApplication()

            for size in [NSSize(width: 1180, height: 740), NSSize(width: 840, height: 540)] {
                let rootView = ContentView(
                    initialWorkspaceView: item.view,
                    initialShowQuickComposer: item.composer
                )
                .preferredColorScheme(item.scheme)
                .frame(width: size.width, height: size.height)

                let pngData = try renderPNG(
                    view: rootView,
                    size: size,
                    appearanceName: item.scheme == .dark ? .darkAqua : .aqua
                )
                let filename = size.width == 840
                    ? item.filename.replacingOccurrences(of: ".png", with: "-compact.png")
                    : item.filename
                let dest = outputDir.appendingPathComponent(filename)
                try pngData.write(to: dest)
                XCTAssertGreaterThan(pngData.count, 10_000, "Screenshot \(filename) unexpectedly small")
            }
        }

        try captureOverlayScreenshots(outputDir: outputDir)
    }

    private func captureOverlayScreenshots(outputDir: URL) throws {
        let settings = NotchSettings.shared
        settings.listeningMode = .wordTracking
        settings.showElapsedTime = true
        settings.showLastSpokenWords = true
        settings.showParagraphDividers = true
        settings.overlayTransparency = false
        settings.floatingGlassEffect = false
        settings.fontFamilyPreset = .sans
        settings.fontSizePreset = .lg
        settings.fontColorPreset = .white
        settings.cueColorPreset = .white
        settings.notchWidth = 420
        settings.textAreaHeight = 190

        let scriptText = """
        [hook — eye contact]
        Here is the exact desk setup I use every week to film crisp 4K studio videos in a single take.

        [slow down]
        When your script sits right underneath the camera lens, you never have to look away or lose your rhythm. Every sentence lands naturally.
        """

        let content = OverlayContent()
        let words = splitTextIntoWords(scriptText)
        content.words = words
        content.paragraphBreakBeforeWordIndices = paragraphBreakWordIndices(in: scriptText)
        content.totalCharCount = words.joined(separator: " ").count
        content.pageCount = 3
        content.currentPageIndex = 0
        content.hasNextPage = true
        content.pagePreviews = [
            "Hook — eye contact & desk setup",
            "Lighting chain & camera angle",
            "Outro call-to-action"
        ]

        let recognizer = SpeechRecognizer()
        recognizer.isListening = true
        recognizer.recognizedCharCount = words.prefix(15).reduce(0) { $0 + $1.count + 1 }
        recognizer.lastSpokenText = "studio videos in a single take"
        recognizer.audioLevels = [
            0.18, 0.34, 0.52, 0.78, 0.61, 0.44, 0.85, 0.92, 0.56, 0.38,
            0.70, 0.88, 0.64, 0.49, 0.74, 0.58, 0.42, 0.30, 0.62, 0.48,
            0.35, 0.25, 0.44, 0.55, 0.32, 0.24, 0.38, 0.28, 0.20, 0.16
        ]

        let tracker = NotchFrameTracker()
        tracker.menuBarHeight = 37
        tracker.visibleWidth = settings.notchWidth
        tracker.visibleHeight = 37 + settings.textAreaHeight

        let overlayCaptures: [(filename: String, appearance: AppAppearance, scheme: ColorScheme, mode: OverlayMode)] = [
            ("macos-notch-snapped-dark.png", .dark, .dark, .pinned),
            ("macos-notch-snapped-light.png", .light, .light, .pinned),
            ("macos-floating-dark.png", .dark, .dark, .floating),
            ("macos-floating-light.png", .light, .light, .floating)
        ]

        for item in overlayCaptures {
            settings.appAppearance = item.appearance
            settings.overlayMode = item.mode
            item.appearance.applyToApplication()

            let stageView = makeOverlayStageView(
                mode: item.mode,
                scheme: item.scheme,
                content: content,
                recognizer: recognizer,
                tracker: tracker
            )
            .preferredColorScheme(item.scheme)
            .frame(width: 1180, height: 740)

            let pngData = try renderPNG(
                view: stageView,
                size: NSSize(width: 1180, height: 740),
                appearanceName: item.scheme == .dark ? .darkAqua : .aqua
            )
            let dest = outputDir.appendingPathComponent(item.filename)
            try pngData.write(to: dest)
            XCTAssertGreaterThan(pngData.count, 10_000, "Screenshot \(item.filename) unexpectedly small")
        }

        try captureProStudioFeatureScreenshots(outputDir: outputDir)
    }

    private func captureProStudioFeatureScreenshots(outputDir: URL) throws {
        let settings = NotchSettings.shared
        settings.directorModeEnabled = true
        settings.obsWebSocketEnabled = true
        settings.obsHost = "127.0.0.1"
        settings.obsPort = 4455
        settings.obsAutoStartTeleprompter = true
        settings.obsAutoStopTeleprompter = true
        settings.smartRetakeEnabled = true
        settings.showPacingCoach = true
        settings.iCloudSyncEnabled = true
        if !TextreamService.shared.directorServer.isRunning {
            TextreamService.shared.directorServer.start()
        }

        defer {
            TextreamService.shared.directorServer.stop()
            settings.resetToDefaults()
        }

        let sampleRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "How I Shoot 4K Studio Videos in One Take",
            createdAt: Date(),
            durationSeconds: 84,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Here", startSeconds: 0.4, endSeconds: 0.8, passIndex: 1),
                WordTimingSample(wordIndex: 1, text: "is", startSeconds: 0.8, endSeconds: 1.0, passIndex: 1),
                WordTimingSample(wordIndex: 2, text: "the", startSeconds: 1.0, endSeconds: 1.2, passIndex: 1),
                WordTimingSample(wordIndex: 3, text: "setup", startSeconds: 1.2, endSeconds: 1.8, passIndex: 1)
            ],
            markers: [
                TakeMarker(kind: .retake, timestampSeconds: 22.5, label: "Smart Retake", wordIndex: 42),
                TakeMarker(kind: .manual, timestampSeconds: 51.0, label: "Studio Marker", wordIndex: 118)
            ]
        )
        let sampleSummary = TakeSummary(
            durationSeconds: 84,
            averageWPM: 152,
            targetWPM: 150,
            spokenWordsCompleted: 212,
            totalSpokenWords: 212,
            completionRatio: 1.0,
            retakeCount: 1,
            longestPauseSeconds: 1.8
        )

        let schemes: [(suffix: String, appearance: AppAppearance, scheme: ColorScheme)] = [
            ("dark", .dark, .dark),
            ("light", .light, .light)
        ]

        for item in schemes {
            settings.appAppearance = item.appearance
            item.appearance.applyToApplication()
            let palette = DantePalette(colorScheme: item.scheme)

            // 1. Modernized Settings Workspace Screenshots (Embedded General + Appearance, Teleprompter, Guidance, Director, OBS, About)
            let embeddedGeneralView = ContentView(
                initialWorkspaceView: .editor,
                initialShowQuickComposer: false,
                initialShowSettings: true,
                initialSettingsTab: .general
            )
            .preferredColorScheme(item.scheme)
            .frame(width: 1180, height: 740)

            let embeddedGeneralPNG = try renderPNG(
                view: embeddedGeneralView,
                size: NSSize(width: 1180, height: 740),
                appearanceName: item.scheme == .dark ? .darkAqua : .aqua
            )
            try embeddedGeneralPNG.write(to: outputDir.appendingPathComponent("macos-settings-general-\(item.suffix).png"))
            XCTAssertGreaterThan(embeddedGeneralPNG.count, 10_000, "Embedded General settings screenshot unexpectedly small")

            let settingsTabs: [(name: String, tab: SettingsTab)] = [
                ("macos-settings-appearance-\(item.suffix).png", .appearance),
                ("macos-settings-teleprompter-\(item.suffix).png", .teleprompter),
                ("macos-settings-guidance-\(item.suffix).png", .guidance),
                ("macos-settings-speech-synthesis-\(item.suffix).png", .speechSynthesis),
                ("macos-studio-integrations-\(item.suffix).png", .director),
                ("macos-settings-obs-\(item.suffix).png", .obs),
                ("macos-settings-about-\(item.suffix).png", .about)
            ]
            for tabShot in settingsTabs {
                let settingsView = SettingsView(
                    settings: settings,
                    initialTab: tabShot.tab,
                    isEmbeddedInWindow: true,
                    enableLivePreview: false
                )
                .preferredColorScheme(item.scheme)
                .frame(width: 1180, height: 740)

                let settingsPNG = try renderPNG(
                    view: settingsView,
                    size: NSSize(width: 1180, height: 740),
                    appearanceName: item.scheme == .dark ? .darkAqua : .aqua
                )
                try settingsPNG.write(to: outputDir.appendingPathComponent(tabShot.name))
                XCTAssertGreaterThan(settingsPNG.count, 10_000, "Screenshot \(tabShot.name) unexpectedly small")
            }

            // 2. Post-Take Analytics & Instant .SRT / FCPXML Export Card
            let summaryStage = ZStack {
                palette.canvasBackground.ignoresSafeArea()
                VStack(spacing: 14) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(palette.statusSuccess)
                        Text("Take Complete")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(palette.textPrimary)
                    }

                    Text("How I Shoot 4K Studio Videos in One Take")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.textSecondary)

                    StudioTakeSummaryView(
                        summary: sampleSummary,
                        takeRecord: sampleRecord,
                        palette: palette
                    )
                    .padding(.top, 2)
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(width: 440)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(palette.borderStrong, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(item.scheme == .dark ? 0.55 : 0.14), radius: 24, y: 12)
            }
            .preferredColorScheme(item.scheme)
            .frame(width: 560, height: 300)

            let summaryPNG = try renderPNG(
                view: summaryStage,
                size: NSSize(width: 560, height: 300),
                appearanceName: item.scheme == .dark ? .darkAqua : .aqua
            )
            try summaryPNG.write(to: outputDir.appendingPathComponent("macos-take-summary-\(item.suffix).png"))
        }

        try captureIssue22Screenshots(outputDir: outputDir)
        try captureIssue29Screenshots(outputDir: outputDir)
        try captureUpdateCardScreenshots(outputDir: outputDir)
        try captureIssue44Screenshots(outputDir: outputDir)
        try captureGeminiAIPhaseScreenshots(outputDir: outputDir)
    }

    private func makeStudioBackdropJPEGData() -> Data? {
        let width = 1280
        let height = 720
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }

        // Deep studio slate gradient backdrop
        let bgColors = [
            CGColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1),
            CGColor(red: 0.11, green: 0.13, blue: 0.20, alpha: 1),
            CGColor(red: 0.06, green: 0.07, blue: 0.11, alpha: 1)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0, 0.55, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: CGFloat(height)), end: CGPoint(x: CGFloat(width), y: 0), options: [])
        }
        // Signature cobalt studio key glow (left) + warm amber rim glow (right)
        let cobaltGlow = [
            CGColor(red: 0.27, green: 0.42, blue: 0.96, alpha: 0.52),
            CGColor(red: 0.27, green: 0.42, blue: 0.96, alpha: 0.0)
        ] as CFArray
        if let rad = CGGradient(colorsSpace: colorSpace, colors: cobaltGlow, locations: [0, 1]) {
            ctx.drawRadialGradient(rad, startCenter: CGPoint(x: 260, y: 420), startRadius: 10, endCenter: CGPoint(x: 260, y: 420), endRadius: 420, options: [])
        }
        let amberGlow = [
            CGColor(red: 0.96, green: 0.62, blue: 0.18, alpha: 0.42),
            CGColor(red: 0.96, green: 0.62, blue: 0.18, alpha: 0.0)
        ] as CFArray
        if let rad = CGGradient(colorsSpace: colorSpace, colors: amberGlow, locations: [0, 1]) {
            ctx.drawRadialGradient(rad, startCenter: CGPoint(x: 1020, y: 310), startRadius: 10, endCenter: CGPoint(x: 1020, y: 310), endRadius: 380, options: [])
        }
        // Subtle stylized camera lens rings on right third
        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
        ctx.setLineWidth(4)
        ctx.strokeEllipse(in: CGRect(x: 780, y: 170, width: 320, height: 320))
        ctx.setStrokeColor(CGColor(red: 0.38, green: 0.65, blue: 0.98, alpha: 0.35))
        ctx.setLineWidth(2)
        ctx.strokeEllipse(in: CGRect(x: 830, y: 220, width: 220, height: 220))
        ctx.setFillColor(CGColor(red: 0.08, green: 0.11, blue: 0.18, alpha: 0.85))
        ctx.fillEllipse(in: CGRect(x: 875, y: 265, width: 130, height: 130))

        guard let cgImage = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92])
    }

    private func captureGeminiAIPhaseScreenshots(outputDir: URL) throws {
        let suiteName = "DanteScreenshotCaptureTests.GeminiAI.\(UUID().uuidString)"
        let tempDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-gemini-capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let savedAppearance = NotchSettings.shared.appAppearance
        defer {
            tempDefaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
            NotchSettings.shared.appAppearance = savedAppearance
            savedAppearance.applyToApplication()
        }

        let thumbStore = ScriptThumbnailStore(directoryURL: tempDir.appendingPathComponent("Thumbnails", isDirectory: true))
        let isolatedSettings = NotchSettings(defaults: tempDefaults, notifyServices: false)
        isolatedSettings.geminiEnabled = true
        isolatedSettings.geminiProviderMode = .byok
        isolatedSettings.geminiModelTier = .balanced
        isolatedSettings.geminiDisclosureAccepted = true

        let snap = GeminiSettingsSnapshot(
            isEnabled: true,
            providerMode: .byok,
            modelTier: .balanced,
            hostedProxyBaseURL: GeminiProxyEndpointValidator.defaultHostedProxyBaseURL,
            allowSearchGrounding: true,
            allowMediaUpload: true,
            disclosureAccepted: true
        )

        let scriptID = UUID()
        let scriptTitle = "How I Shoot 4K Studio Videos in One Take"
        let workingTitle = "How I Shoot 4K Studio Videos in One Take (Under $1,200)"
        let viewerPromise = "Show the exact teleprompter lens geometry, lighting chain, and Smart Follow workflow that eliminates retakes."
        let sampleScript = """
        [hook — eye contact]
        Most creators waste three hours re-recording the same 10-minute video because they read off a side monitor.
        [LOCKED: Sponsored by Dante Studio — visit creators.usedante.app for the full desk checklist.]
        When your script sits directly behind a 35mm lens, your eyes stay locked on the viewer and every take flows at 150 WPM.
        """

        // Phase 1: Settings -> Connections -> Gemini AI (Dark & Light)
        for item in [("dark", AppAppearance.dark, ColorScheme.dark), ("light", AppAppearance.light, ColorScheme.light)] {
            isolatedSettings.appAppearance = item.1
            NotchSettings.shared.appAppearance = item.1
            item.1.applyToApplication()
            let settingsView = SettingsView(
                settings: isolatedSettings,
                initialTab: .geminiAI,
                isEmbeddedInWindow: true,
                enableLivePreview: false
            )
            .preferredColorScheme(item.2)
            .frame(width: 1180, height: 740)

            let png = try renderPNG(
                view: settingsView,
                size: NSSize(width: 1180, height: 740),
                appearanceName: item.2 == .dark ? .darkAqua : .aqua
            )
            try png.write(to: outputDir.appendingPathComponent("macos-gemini-phase1-settings-\(item.0).png"))
            XCTAssertGreaterThan(png.count, 10_000)
        }

        NotchSettings.shared.appAppearance = .dark
        AppAppearance.dark.applyToApplication()
        let darkPalette = DantePalette(colorScheme: .dark)
        let lightPalette = DantePalette(colorScheme: .light)

        // Phase 2A: AI Script Copilot Diff Preview (Dark)
        let rewriteResult = AIScriptRewriteResult(
            action: .tightenToBudget,
            originalText: sampleScript,
            proposedText: "[hook — eye contact]\nMost creators lose hours re-recording because they read off a side monitor.\n[LOCKED: Sponsored by Dante Studio — visit creators.usedante.app for the full desk checklist.]\nPut your script behind a 35mm lens so every take flows naturally at 150 WPM.",
            originalWordCount: 54,
            proposedWordCount: 41,
            lockedBlockCount: 1,
            stageCueCount: 1,
            summary: "Tightened 24% to hit your 150 WPM target while preserving 1 [LOCKED] sponsor block verbatim.",
            lineDiffs: [
                AIScriptDiffLine(id: 0, kind: .unchanged, text: "[hook — eye contact]"),
                AIScriptDiffLine(id: 1, kind: .removed, text: "Most creators waste three hours re-recording the same 10-minute video because they read off a side monitor."),
                AIScriptDiffLine(id: 2, kind: .added, text: "Most creators lose hours re-recording because they read off a side monitor."),
                AIScriptDiffLine(id: 3, kind: .unchanged, text: "[LOCKED: Sponsored by Dante Studio — visit creators.usedante.app for the full desk checklist.]"),
                AIScriptDiffLine(id: 4, kind: .removed, text: "When your script sits directly behind a 35mm lens, your eyes stay locked on the viewer and every take flows at 150 WPM."),
                AIScriptDiffLine(id: 5, kind: .added, text: "Put your script behind a 35mm lens so every take flows naturally at 150 WPM.")
            ]
        )
        let copilotPNG = try renderPNG(
            view: AIScriptCopilotSheet(
                action: .tightenToBudget,
                scriptTitle: scriptTitle,
                originalText: sampleScript,
                targetWPM: 150,
                presetName: "YouTube Studio",
                snapshot: snap,
                palette: darkPalette,
                initialPreviewResult: rewriteResult,
                onApply: { _ in }
            ).preferredColorScheme(.dark),
            size: NSSize(width: 740, height: 560),
            appearanceName: .darkAqua
        )
        try copilotPNG.write(to: outputDir.appendingPathComponent("macos-gemini-phase2-copilot-dark.png"))

        // Phase 2B: AI Hook Suggestions Sheet (Dark)
        let seededHooks: [AIHookSuggestion] = [
            AIHookSuggestion(
                angle: "Curiosity Gap",
                hookText: "I filmed 12 videos in one afternoon without a single retake — and the trick is a 12-inch change behind my camera lens.",
                rationale: "Opens with a concrete outcome directly verified by your teleprompter lens geometry section.",
                estimatedSeconds: 7
            ),
            AIHookSuggestion(
                angle: "Bold Claim",
                hookText: "Your side monitor is the exact reason your viewers click off in the first twenty seconds.",
                rationale: "Names the eye-line distraction directly so the viewer immediately feels the problem.",
                estimatedSeconds: 6
            ),
            AIHookSuggestion(
                angle: "Story Cold Open",
                hookText: "Three weeks ago I deleted four hours of unusable 4K footage because my eyes kept drifting two inches left of the lens.",
                rationale: "Grounds the technical desk breakdown in a relatable studio frustration.",
                estimatedSeconds: 8
            )
        ]
        let hooksPNG = try renderPNG(
            view: AIHookSuggestionsSheet(
                scriptTitle: scriptTitle,
                scriptText: sampleScript,
                existingHooks: [],
                targetWPM: 150,
                snapshot: snap,
                palette: darkPalette,
                initialPreviewHooks: seededHooks,
                onInsertHooks: { _ in }
            ).preferredColorScheme(.dark),
            size: NSSize(width: 640, height: 480),
            appearanceName: .darkAqua
        )
        try hooksPNG.write(to: outputDir.appendingPathComponent("macos-gemini-phase2-hooks-dark.png"))
        XCTAssertGreaterThan(hooksPNG.count, 30_000)

        // Phase 3A: Thumbnail Studio Pro with real CoreGraphics composite + 5-Pillar Evaluator (Dark)
        let thumbDoc = ThumbnailCanvasDocument(
            aspectPreset: .youtube16x9,
            layers: [
                .defaultHeadlineLayer(text: "ONE TAKE 4K"),
                .defaultBadgeLayer(text: "4K RIG")
            ]
        )
        let backdropJPEG = makeStudioBackdropJPEGData()
        let compositeJPEG = try ThumbnailCanvasRenderer.renderCompositeJPEG(
            document: thumbDoc,
            baseImageData: backdropJPEG,
            subjectCutoutPNGData: nil,
            maxDimension: 960
        )
        let compositeImage = NSImage(data: compositeJPEG)

        let evalA = ThumbnailEvaluationReport(
            legibilityScore: 96,
            visualHierarchyScore: 94,
            scrollStopEnergyScore: 91,
            brandConsistencyScore: 95,
            argumentAlignmentScore: 93,
            overallVerdict: "Crisp 168px mobile legibility with strong cobalt/amber studio contrast and clear eye-line focal anchor.",
            mobile168pxNotes: "3-word CoreText headline remains sharp at 168×94px mobile feed width.",
            safeZoneCollisionDetected: false,
            gazeHotspots: [
                ThumbnailGazeHotspot(order: 1, label: "Headline", normalizedX: 0.30, normalizedY: 0.38, weight: 0.95),
                ThumbnailGazeHotspot(order: 2, label: "35mm Lens", normalizedX: 0.74, normalizedY: 0.48, weight: 0.88)
            ],
            fixSuggestions: [
                ThumbnailFixSuggestion(
                    title: "Boost Rim Light & Micro-Clarity",
                    rationale: "Adds subtle dual-tone edge separation on dark mobile feeds.",
                    actionType: .boostRimLightAndClarity
                )
            ]
        )
        let evalB = ThumbnailEvaluationReport(
            legibilityScore: 88,
            visualHierarchyScore: 87,
            scrollStopEnergyScore: 86,
            brandConsistencyScore: 90,
            argumentAlignmentScore: 89,
            overallVerdict: "Clean studio desk wide angle with balanced visual weight.",
            mobile168pxNotes: "Secondary prop details soften slightly below 180px."
        )
        let evalC = ThumbnailEvaluationReport(
            legibilityScore: 81,
            visualHierarchyScore: 80,
            scrollStopEnergyScore: 84,
            brandConsistencyScore: 82,
            argumentAlignmentScore: 83,
            overallVerdict: "High-energy close-up reaction; tighten text stroke for light mode.",
            mobile168pxNotes: "Increase headline stroke width by 2pt for bright feeds."
        )
        let candA = ThumbnailCandidate(
            label: "Candidate A",
            conceptAngle: "35mm Lens + Bold Headline",
            promptUsed: "Studio 35mm cinema rig with cobalt & amber split rim light",
            modelID: "gemini-3.1-flash-image-preview",
            aspectRatio: "16:9",
            assetID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            evaluation: evalA
        )
        let candB = ThumbnailCandidate(
            label: "Candidate B",
            conceptAngle: "Desk Overhead Breakdown",
            promptUsed: "Minimalist creator studio overhead shot",
            modelID: "gemini-3.1-flash-image-preview",
            aspectRatio: "16:9",
            assetID: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            evaluation: evalB
        )
        let candC = ThumbnailCandidate(
            label: "Candidate C",
            conceptAngle: "Before / After Eye Contact",
            promptUsed: "Split comparison eye-line framing",
            modelID: "gemini-3.1-flash-image-preview",
            aspectRatio: "16:9",
            assetID: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
            evaluation: evalC
        )
        let seededRefs: [CreatorReferenceAsset] = [
            CreatorReferenceAsset(thumbnailAssetID: "1111111111111111111111111111111111111111111111111111111111111111", label: "Alex Studio Headshot", role: .faceHeadshot, expressionTag: .confident),
            CreatorReferenceAsset(thumbnailAssetID: "2222222222222222222222222222222222222222222222222222222222222222", label: "Sony FX3 + 35mm Rig", role: .propOrProduct),
            CreatorReferenceAsset(thumbnailAssetID: "3333333333333333333333333333333333333333333333333333333333333333", label: "Dante Cobalt Brand Style", role: .inspirationStyle)
        ]

        let thumbStudioPNG = try renderPNG(
            view: ThumbnailStudioSheet(
                scriptID: scriptID,
                scriptText: sampleScript,
                workingTitle: workingTitle,
                viewerPromise: viewerPromise,
                existingThumbnailAssetID: nil,
                thumbnailStore: thumbStore,
                snapshot: snap,
                palette: darkPalette,
                initialPreviewImage: compositeImage,
                initialPreviewCandidates: [candA, candB, candC],
                initialPreviewReferences: seededRefs,
                initialInspectorTab: .evaluate,
                initialDocument: thumbDoc,
                onAttachWinningThumbnailData: { _ in }
            ).preferredColorScheme(.dark),
            size: NSSize(width: 1080, height: 690),
            appearanceName: .darkAqua
        )
        try thumbStudioPNG.write(to: outputDir.appendingPathComponent("macos-gemini-phase3-thumbnail-studio-dark.png"))

        // Phase 3B: Anti-Clickbait Multi-Platform Title Generator (Dark)
        let seededTitles: [PlatformTitleVariant] = [
            PlatformTitleVariant(
                platform: .youtubeLongForm,
                title: "How I Shoot 4K Studio Videos in One Take (Under $1,200)",
                supportingClaimExcerpt: "When your script sits directly behind a 35mm lens, every take flows at 150 WPM.",
                clickbaitRisk: .low,
                promiseAlignmentNote: "Matches the core click promise and desk budget verbatim.",
                claimVerifiedInScript: true
            ),
            PlatformTitleVariant(
                platform: .youtubeShorts,
                title: "Stop Reading Scripts Off a Side Monitor (35mm Lens Trick)",
                supportingClaimExcerpt: "Most creators waste three hours re-recording because they read off a side monitor.",
                clickbaitRisk: .low,
                promiseAlignmentNote: "Punchy 56-char vertical hook anchored directly in the opening beat.",
                claimVerifiedInScript: true
            ),
            PlatformTitleVariant(
                platform: .linkedIn,
                title: "Why Executive Video Takes 3x Longer Without Lens-Aligned Prompters",
                supportingClaimExcerpt: "When your script sits directly behind a 35mm lens, your eyes stay locked on the viewer.",
                clickbaitRisk: .low,
                promiseAlignmentNote: "Professional B2B framing aligned with single-take workflow metrics.",
                claimVerifiedInScript: true
            )
        ]
        let titlesPNG = try renderPNG(
            view: AITitleGeneratorSheet(
                scriptText: sampleScript,
                viewerPromise: viewerPromise,
                snapshot: snap,
                palette: darkPalette,
                initialPreviewTitles: seededTitles,
                onAddWorkingTitles: { _ in }
            ).preferredColorScheme(.dark),
            size: NSSize(width: 680, height: 520),
            appearanceName: .darkAqua
        )
        try titlesPNG.write(to: outputDir.appendingPathComponent("macos-gemini-phase3-titles-dark.png"))

        // Build full seeded ScriptPublishingBundle for Phases 4, 5 & 6
        let chapterPack = YouTubeChapterPack(
            chapters: [
                YouTubeChapter(startSeconds: 0, title: "Why Side Monitors Cause Retakes", summary: "Opening eye-line breakdown and retake cost.", sourceWordIndex: 0, groundedInWordTimings: true),
                YouTubeChapter(startSeconds: 58, title: "35mm Lens & Prompter Glass Geometry", summary: "Exact camera-to-glass distance for natural eye contact.", sourceWordIndex: 145, groundedInWordTimings: true),
                YouTubeChapter(startSeconds: 184, title: "Smart Follow 150 WPM Pacing Chain", summary: "On-device voice-synced scrolling with zero cloud audio.", sourceWordIndex: 420, groundedInWordTimings: true),
                YouTubeChapter(startSeconds: 312, title: "One-Click SRT, Chapters & Bundle Export", summary: "Review-stage approval workflow and final upload checklist.", sourceWordIndex: 710, groundedInWordTimings: true)
            ],
            groundedInWordTimings: true,
            meetsYouTubeRules: true,
            validationNotes: ["Starts at 00:00 · 4 chapters · minimum spacing 58s (>= 10s YouTube requirement)."],
            formattedCopyBlock: "00:00 Why Side Monitors Cause Retakes\n00:58 35mm Lens & Prompter Glass Geometry\n03:04 Smart Follow 150 WPM Pacing Chain\n05:12 One-Click SRT, Chapters & Bundle Export"
        )
        let descPack = ScriptDescriptionPack(
            shortSummary: "A repeatable sub-$1,200 4K studio teleprompter setup that keeps eye contact locked on the 35mm lens so you ship in one clean take.",
            fullDescription: "Walkthrough of our single-take 4K studio rig, lens-aligned teleprompter placement, and post-shoot caption & chapter export pipeline.",
            keyTakeaways: [
                "Align script text behind a 35mm lens to eliminate eye-drift.",
                "Lock sponsor blocks with [LOCKED: ...] before AI tightening.",
                "Export timecode-locked SRT/VTT captions directly from Smart Follow timings."
            ],
            hashtags: ["#CreatorStudio", "#Teleprompter", "#4KVideoSetup"],
            pinnedComment: "Which part of your filming setup costs you the most retakes — lighting, audio, or script pacing?",
            sourceReferences: [
                SourceReferenceLink(label: "Dante Creator Desk Checklist", urlString: "https://creators.usedante.app/docs", verifiedLocal: true, rationale: "Matched verbatim in script [LOCKED] block.")
            ]
        )
        let captions = [
            LocalizedCaptionPack(localeIdentifier: "en-US", displayLanguage: "English (US)", cueCount: 42, srtContent: "1\n00:00:00,000 --> 00:00:03,400\nMost creators lose hours re-recording.\n", vttContent: "WEBVTT\n\n00:00:00.000 --> 00:00:03.400\nMost creators lose hours re-recording.\n", timecodeLocked: true),
            LocalizedCaptionPack(localeIdentifier: "es-ES", displayLanguage: "Spanish (Spain)", cueCount: 42, srtContent: "1\n00:00:00,000 --> 00:00:03,400\nLa mayoría de creadores pierden horas regrabando.\n", vttContent: "WEBVTT\n\n00:00:00.000 --> 00:00:03.400\nLa mayoría de creadores pierden horas regrabando.\n", timecodeLocked: true)
        ]
        let formats: [FormatConversionOutput] = [
            FormatConversionOutput(presetID: "youtube-shorts-9x16", platformName: "YouTube Shorts (9:16)", outputFilename: "one-take-4k-youtube-shorts-9x16.mp4", width: 1080, height: 1920, durationSeconds: 58.0, fileSizeBytes: 34_800_000, autoReframed: true),
            FormatConversionOutput(presetID: "linkedin-square-1x1", platformName: "LinkedIn Feed (1:1)", outputFilename: "one-take-4k-linkedin-1x1.mp4", width: 1080, height: 1080, durationSeconds: 92.4, fileSizeBytes: 41_200_000, autoReframed: true),
            FormatConversionOutput(presetID: "podcast-audio-m4a", platformName: "Podcast Audio (AAC M4A)", outputFilename: "one-take-4k-podcast.m4a", width: 0, height: 0, durationSeconds: 386.0, fileSizeBytes: 12_400_000, autoReframed: false)
        ]
        let licenseLedger: [MediaAssetLicenseEntry] = [
            MediaAssetLicenseEntry(assetName: "Studio Pulse Underscore.wav", kind: .music, licenseStatus: .licensedOwned, sourceProvider: "Epidemic Sound", licenseReference: "ES-2026-88412", attributionText: "Licensed via Epidemic Sound Commercial Plan"),
            MediaAssetLicenseEntry(assetName: "35mm Lens Cutaway B-Roll.mov", kind: .stockVideo, licenseStatus: .licensedOwned, sourceProvider: "In-House Studio", licenseReference: "Original Capture")
        ]
        let copyrightReport = CopyrightAuditReport(
            overallSeverity: .pass,
            findings: [
                CopyrightRiskFinding(
                    severity: .pass,
                    category: "License Ledger",
                    summary: "All 2 declared media assets carry documented commercial or original-creator clearance.",
                    recommendedAction: "Retain invoice ES-2026-88412 in your channel archive.",
                    isDeterministicLocal: true
                )
            ],
            unverifiedAssetCount: 0,
            usedMultimodalReview: true
        )
        let brandReport = BrandConsistencyReport(
            brandKitName: BrandKitProfile.danteDefault.name,
            scores: BrandConsistencyPillarScore(typographyScore: 95, colorHarmonyScore: 94, layoutHierarchyScore: 92, visualIdentityScore: 96),
            deterministicChecksPassed: true,
            findings: [
                BrandAuditFinding(
                    severity: .pass,
                    pillar: "Visual Identity",
                    summary: "Headline typography, cobalt #456AF6 accent, and dark studio surface align with channel brand kit.",
                    remediation: "No changes required before publishing.",
                    isDeterministicLocal: false
                )
            ],
            usedVisualMultimodalAudit: true
        )

        var fullBundle = ScriptPublishingBundle(scriptID: scriptID)
        fullBundle.thumbnailCandidates = [candA, candB, candC]
        fullBundle.selectedThumbnailCandidateID = candA.id
        fullBundle.platformTitles = seededTitles
        fullBundle.chapterPack = chapterPack
        fullBundle.descriptionPack = descPack
        fullBundle.captionPacks = captions
        fullBundle.formatOutputs = formats
        fullBundle.assetLicenseLedger = licenseLedger
        fullBundle.copyrightAudit = copyrightReport
        fullBundle.brandAudit = brandReport
        fullBundle.approvalState = PublishingApprovalState(
            thumbnailStatus: .approved,
            titleStatus: .approved,
            chaptersStatus: .approved,
            descriptionStatus: .approved,
            captionsStatus: .approved,
            formatsStatus: .approved,
            copyrightStatus: .approved,
            brandStatus: .approved,
            reviewerNotes: "All 8 publishing gates verified. Ready to upload to YouTube Studio and schedule LinkedIn companion cutdown."
        )
        _ = fullBundle.lockRevision(scriptText: sampleScript, winningTitle: workingTitle)

        let seededTake = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: scriptTitle,
            createdAt: Date(),
            durationSeconds: 386,
            targetWPM: 150,
            wordTimings: [],
            markers: [],
            scriptID: scriptID,
            localeIdentifier: "en-US"
        )

        // Phase 4: Post-Shoot Publish Pack (Chapters & Description)
        for (suffix, tab) in [("publish-pack", PublishPackTab.chapters), ("description", PublishPackTab.description)] {
            let publishPackPNG = try renderPNG(
                view: PublishPackSheet(
                    scriptID: scriptID,
                    scriptText: sampleScript,
                    workingTitle: workingTitle,
                    viewerPromise: viewerPromise,
                    resolveLatestTakeRecord: { seededTake },
                    targetWPM: 150,
                    sourceLocaleIdentifier: "en-US",
                    pronunciationTerms: ["Dante", "FCPXML"],
                    thumbnailStore: thumbStore,
                    snapshot: snap,
                    palette: darkPalette,
                    initialTab: tab,
                    initialPreviewBundle: fullBundle,
                    initialPreviewTakeRecord: seededTake
                ).preferredColorScheme(.dark),
                size: NSSize(width: 780, height: 610),
                appearanceName: .darkAqua
            )
            try publishPackPNG.write(to: outputDir.appendingPathComponent("macos-gemini-phase4-\(suffix)-dark.png"))
            XCTAssertGreaterThan(publishPackPNG.count, 30_000)
        }

        // Phase 5: Format Conversion, Copyright Check & Brand Audit
        for (suffix, tab) in [("formats", FormatAndAuditTab.formats), ("copyright", FormatAndAuditTab.copyright), ("brand", FormatAndAuditTab.brand)] {
            let phase5PNG = try renderPNG(
                view: FormatAndAuditSheet(
                    scriptID: scriptID,
                    scriptText: sampleScript,
                    workingTitle: workingTitle,
                    winningThumbnailAssetID: nil,
                    thumbnailStore: thumbStore,
                    snapshot: snap,
                    palette: darkPalette,
                    initialTab: tab,
                    initialPreviewBundle: fullBundle,
                    initialPreviewBrandKit: .danteDefault
                ).preferredColorScheme(.dark),
                size: NSSize(width: 820, height: 630),
                appearanceName: .darkAqua
            )
            try phase5PNG.write(to: outputDir.appendingPathComponent("macos-gemini-phase5-\(suffix)-dark.png"))
            XCTAssertGreaterThan(phase5PNG.count, 30_000)
        }

        // Phase 6: Unified Publish Approval Dashboard (Dark & Light)
        for (suffix, appAppearance, scheme, pal) in [
            ("dark", AppAppearance.dark, ColorScheme.dark, darkPalette),
            ("light", AppAppearance.light, ColorScheme.light, lightPalette)
        ] {
            NotchSettings.shared.appAppearance = appAppearance
            appAppearance.applyToApplication()
            let stage = VStack(spacing: 0) {
                ApprovalDashboardView(
                    scriptID: scriptID,
                    scriptTitle: scriptTitle,
                    scriptText: sampleScript,
                    workingTitle: workingTitle,
                    winningThumbnailAssetID: nil,
                    thumbnailStore: thumbStore,
                    palette: pal,
                    initialPreviewBundle: fullBundle,
                    initialPreviewThumbnailImage: compositeImage,
                    onOpenThumbnailStudio: {},
                    onOpenTitleGenerator: {},
                    onOpenPublishPack: {},
                    onOpenFormatsAndAudits: {}
                )
            }
            .frame(width: 1040, height: 860)
            .background(pal.canvasBackground)
            .preferredColorScheme(scheme)

            let approvalPNG = try renderPNG(
                view: stage,
                size: NSSize(width: 1040, height: 860),
                appearanceName: scheme == .dark ? .darkAqua : .aqua
            )
            try approvalPNG.write(to: outputDir.appendingPathComponent("macos-gemini-phase6-approval-\(suffix).png"))
            XCTAssertGreaterThan(approvalPNG.count, 40_000, "Phase 6 approval \(suffix) screenshot unexpectedly small or blank")
        }
    }

    private func captureIssue44Screenshots(outputDir: URL) throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-issue44-capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let thumbStore = ScriptThumbnailStore(directoryURL: tempDir.appendingPathComponent("Thumbnails", isDirectory: true))
        let samplePackaging = ScriptPackaging(
            workingTitles: [
                "Why 90% of YouTube Intros Lose Viewers in 10 Seconds",
                "The 15-Second Click Promise Framework for Creators",
                "This Title Is Deliberately Over Seventy Characters So YouTube Truncates It",
            ],
            selectedWorkingTitleIndex: 0,
            viewerPromise: "Immediately pay off the thumbnail curiosity gap before introducing the topic."
        )
        let snapshot = PackagingReferenceSnapshot(packaging: samplePackaging)

        let specs: [(name: String, scheme: ColorScheme, compact: Bool, width: CGFloat, height: CGFloat)] = [
            ("macos-issue44-packaging-dark.png", .dark, false, 860, 320),
            ("macos-issue44-packaging-light.png", .light, false, 860, 320),
            ("macos-issue44-packaging-compact-dark.png", .dark, true, 540, 290),
        ]

        for spec in specs {
            let palette = DantePalette(colorScheme: spec.scheme)
            let composite = VStack(alignment: .leading, spacing: 12) {
                PackagingHeaderView(
                    scriptID: UUID(),
                    packaging: samplePackaging,
                    thumbnailStore: thumbStore,
                    hydrationRevision: 0,
                    isDisabled: false,
                    isCompactHeight: spec.compact,
                    palette: palette,
                    reduceMotion: true,
                    isExpanded: .constant(true),
                    onCommitPackaging: { _, _, _ in },
                    onPromoteTitle: { _ in },
                    onAttachThumbnailURL: { _ in },
                    onAttachThumbnailData: { _ in },
                    onRemoveThumbnail: {},
                    onRequestHydrateThumbnail: { _ in }
                )
                PackagingReferenceBanner(
                    snapshot: snapshot,
                    style: .preShootCard,
                    thumbnailStore: thumbStore,
                    palette: palette,
                    compact: spec.compact,
                    onAction: {}
                )
                .padding(.horizontal, 28)
            }
            .padding(.vertical, 12)
            .frame(width: spec.width, height: spec.height, alignment: .top)
            .background(palette.canvasBackground)
            .preferredColorScheme(spec.scheme)

            let png = try renderPNG(
                view: composite,
                size: NSSize(width: spec.width, height: spec.height),
                appearanceName: spec.scheme == .dark ? .darkAqua : .aqua
            )
            try png.write(to: outputDir.appendingPathComponent(spec.name))
            XCTAssertGreaterThan(png.count, 5_000, "Screenshot \(spec.name) unexpectedly small")
        }
    }

    private func captureUpdateCardScreenshots(outputDir: URL) throws {
        #if !APP_STORE
        let savedDirectorMode = NotchSettings.shared.directorModeEnabled
        let savedAppearance = NotchSettings.shared.appAppearance
        defer {
            NotchSettings.shared.directorModeEnabled = savedDirectorMode
            NotchSettings.shared.appAppearance = savedAppearance
            savedAppearance.applyToApplication()
        }

        NotchSettings.shared.directorModeEnabled = false

        let sampleNotes = AppUpdateReleaseNotesParser.parse(
            rawDescription: """
            <h3>Dante for Creators 1.14.0</h3>
            <h4>Features</h4>
            <ul>
              <li>Floating bottom-right update card with Restart to Update CTA</li>
              <li>Interactive changelog dropdown with categorized release highlights</li>
              <li>Section Runtime Budget Bar above the script editor</li>
            </ul>
            <h4>Bug Fixes</h4>
            <ul>
              <li>Postpones relaunch automatically while a teleprompter take is active</li>
              <li>Restores scroll position cleanly after mid-take edits</li>
            </ul>
            """,
            version: "1.14.0",
            buildNumber: "140",
            publishedAt: Date(timeIntervalSince1970: 1_796_227_200),
            releaseNotesURL: URL(string: "https://creators.usedante.app/changelog#v1-14-0")
        )
        let previewModel = AppUpdateCardModel(
            phase: .readyToInstall(version: "1.14.0"),
            currentVersion: "1.13.0",
            releaseNotes: sampleNotes,
            deferralNotice: nil
        )
        let compactDeferralModel = AppUpdateCardModel(
            phase: .readyToInstall(version: "1.14.0"),
            currentVersion: "1.13.0",
            releaseNotes: sampleNotes,
            deferralNotice: "Wait for the active speech model download to finish before restarting to install the update."
        )

        let specs: [(filename: String, appearance: AppAppearance, scheme: ColorScheme, workspace: StudioWorkspaceView, size: NSSize, model: AppUpdateCardModel, expanded: Bool)] = [
            ("macos-update-card-dark.png", .dark, .dark, .editor, NSSize(width: 1180, height: 740), previewModel, false),
            ("macos-update-card-dropdown-dark.png", .dark, .dark, .editor, NSSize(width: 1180, height: 740), previewModel, true),
            ("macos-update-card-dropdown-compact-dark.png", .dark, .dark, .editor, NSSize(width: 840, height: 540), compactDeferralModel, true),
            ("macos-update-card-library-dark.png", .dark, .dark, .library, NSSize(width: 1180, height: 740), previewModel, false),
            ("macos-update-card-light.png", .light, .light, .editor, NSSize(width: 1180, height: 740), previewModel, false),
            ("macos-update-card-dropdown-light.png", .light, .light, .editor, NSSize(width: 1180, height: 740), previewModel, true),
        ]

        for spec in specs {
            NotchSettings.shared.appAppearance = spec.appearance
            spec.appearance.applyToApplication()

            let view = ContentView(
                initialWorkspaceView: spec.workspace,
                initialUpdateCardPreview: spec.model,
                initialShowUpdateDropdown: spec.expanded
            )
            .preferredColorScheme(spec.scheme)
            .frame(width: spec.size.width, height: spec.size.height)

            let png = try renderPNG(
                view: view,
                size: spec.size,
                appearanceName: spec.scheme == .dark ? .darkAqua : .aqua
            )
            try png.write(to: outputDir.appendingPathComponent(spec.filename))
            XCTAssertGreaterThan(png.count, 10_000, "Screenshot \(spec.filename) unexpectedly small")
        }
        #endif
    }

    private func captureIssue29Screenshots(outputDir: URL) throws {
        let suiteName = "DanteScreenshotCaptureTests.Issue29.\(UUID().uuidString)"
        let tempDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            tempDefaults.removePersistentDomain(forName: suiteName)
        }

        let isolatedSettings = NotchSettings(defaults: tempDefaults, notifyServices: false)
        isolatedSettings.speakabilityLinterEnabled = true
        isolatedSettings.speakabilityMaxWordsPerSentence = 22
        isolatedSettings.speakabilityIncludePronunciationHints = false

        let beforeScript = """
        [smile at lens] Welcome back creators, today we are walking through the complete studio setup that lets you record crisp 4K episodes for under $1,200 while keeping natural eye contact and pacing every single beat without running out of breath on camera.

        [pause] She sells seashells by the seashore while we regularly review rural revenue results.

        When you write a dense wall of text without any line breaks or natural pause cues it looks fine in a document editor, yet the moment it starts scrolling across a teleprompter mirror every line blurs together. Adding short spoken beats keeps your delivery relaxed. Your audience hears confidence instead of rushed breathing. Give your eyes an easy anchor every few lines so you can stay connected to the lens.
        """
        let afterScript = SpokenLineFormatter.format(
            beforeScript,
            configuration: SpeakabilityConfiguration(maxWordsPerSentence: 22, includePronunciationHints: true)
        ).replacementText

        let service = TextreamService.shared
        let savedPages = service.pages
        let savedIndex = service.currentPageIndex
        let savedTitle = service.activeScriptTitle
        let savedLinterEnabled = NotchSettings.shared.speakabilityLinterEnabled
        let savedThreshold = NotchSettings.shared.speakabilityMaxWordsPerSentence
        let savedHints = NotchSettings.shared.speakabilityIncludePronunciationHints
        let savedDirectorMode = NotchSettings.shared.directorModeEnabled
        let savedAppearance = NotchSettings.shared.appAppearance
        defer {
            service.pages = savedPages
            service.currentPageIndex = savedIndex
            service.activeScriptTitle = savedTitle
            NotchSettings.shared.speakabilityLinterEnabled = savedLinterEnabled
            NotchSettings.shared.speakabilityMaxWordsPerSentence = savedThreshold
            NotchSettings.shared.speakabilityIncludePronunciationHints = savedHints
            NotchSettings.shared.directorModeEnabled = savedDirectorMode
            NotchSettings.shared.appAppearance = savedAppearance
            savedAppearance.applyToApplication()
        }

        NotchSettings.shared.directorModeEnabled = false
        NotchSettings.shared.speakabilityLinterEnabled = true
        NotchSettings.shared.speakabilityMaxWordsPerSentence = 22
        NotchSettings.shared.speakabilityIncludePronunciationHints = false
        service.activeScriptTitle = "4K Studio Desk Breakdown"

        let schemes: [(suffix: String, appearance: AppAppearance, scheme: ColorScheme)] = [
            ("dark", .dark, .dark),
            ("light", .light, .light)
        ]

        let beforeReport = SpeakabilityAnalyzer.analyze(beforeScript)

        for item in schemes {
            NotchSettings.shared.appAppearance = item.appearance
            isolatedSettings.appAppearance = item.appearance
            item.appearance.applyToApplication()
            let palette = DantePalette(colorScheme: item.scheme)

            // 1. Before-format editor (1180x740 & compact 840x540)
            service.pages = [beforeScript]
            service.currentPageIndex = 0
            for (name, size) in [
                ("macos-speakability-before-\(item.suffix).png", NSSize(width: 1180, height: 740)),
                ("macos-speakability-compact-\(item.suffix).png", NSSize(width: 840, height: 540))
            ] {
                let view = ContentView(initialWorkspaceView: .editor)
                    .preferredColorScheme(item.scheme)
                    .frame(width: size.width, height: size.height)
                let png = try renderPNG(
                    view: view,
                    size: size,
                    appearanceName: item.scheme == .dark ? .darkAqua : .aqua
                )
                try png.write(to: outputDir.appendingPathComponent(name))
                XCTAssertGreaterThan(png.count, 10_000, "Screenshot \(name) unexpectedly small")
            }

            // 2. Speakability Popover staged cleanly
            let popoverStage = ZStack {
                palette.canvasBackground.ignoresSafeArea()
                SpeakabilityPopoverView(
                    report: beforeReport,
                    currentPageIndex: 0,
                    pages: [beforeScript],
                    configuration: .default,
                    hasSelection: false,
                    isFormatDisabled: false,
                    includePronunciationHints: .constant(true),
                    onSelectDiagnostic: { _ in },
                    onSwitchPage: { _ in },
                    onFormat: {},
                    onOpenSettings: {}
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.borderStrong, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(item.scheme == .dark ? 0.55 : 0.14), radius: 20, y: 10)
            }
            .preferredColorScheme(item.scheme)
            .frame(width: 460, height: 540)

            let popoverPNG = try renderPNG(
                view: popoverStage,
                size: NSSize(width: 460, height: 540),
                appearanceName: item.scheme == .dark ? .darkAqua : .aqua
            )
            try popoverPNG.write(to: outputDir.appendingPathComponent("macos-speakability-popover-\(item.suffix).png"))

            // 3. After-format editor (1180x740)
            service.pages = [afterScript]
            service.currentPageIndex = 0
            let afterView = ContentView(initialWorkspaceView: .editor)
                .preferredColorScheme(item.scheme)
                .frame(width: 1180, height: 740)
            let afterPNG = try renderPNG(
                view: afterView,
                size: NSSize(width: 1180, height: 740),
                appearanceName: item.scheme == .dark ? .darkAqua : .aqua
            )
            try afterPNG.write(to: outputDir.appendingPathComponent("macos-speakability-after-\(item.suffix).png"))

            // 4. Settings -> Reading tab (Pre-production linter section)
            let readingSettings = SettingsView(
                settings: isolatedSettings,
                initialTab: .reading,
                isEmbeddedInWindow: true,
                enableLivePreview: false
            )
            .preferredColorScheme(item.scheme)
            .frame(width: 1180, height: 740)
            let readingPNG = try renderPNG(
                view: readingSettings,
                size: NSSize(width: 1180, height: 740),
                appearanceName: item.scheme == .dark ? .darkAqua : .aqua
            )
            try readingPNG.write(to: outputDir.appendingPathComponent("macos-settings-reading-\(item.suffix).png"))
        }
    }

    private func captureIssue22Screenshots(outputDir: URL) throws {
        let suiteName = "DanteScreenshotCaptureTests.Issue22.\(UUID().uuidString)"
        let tempDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempHistoryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteScreenshotTakes-\(UUID().uuidString)", isDirectory: true)
        defer {
            tempDefaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempHistoryDir)
        }

        let isolatedSettings = NotchSettings(defaults: tempDefaults, notifyServices: false)
        isolatedSettings.obsWebSocketEnabled = true
        isolatedSettings.obsHost = "127.0.0.1"
        isolatedSettings.obsPort = 4455
        isolatedSettings.obsTriggerRecordingOnStart = true
        isolatedSettings.obsStopRecordingOnStop = true
        isolatedSettings.obsAutoStartTeleprompter = true
        isolatedSettings.obsAutoStopTeleprompter = true
        isolatedSettings.takeExportFrameRate = 30

        let isolatedStore = TakeHistoryStore(
            persistence: TakeHistoryPersistence(baseDirectoryURL: tempHistoryDir)
        )
        let demoScriptID = ScriptLibraryStore.shared.activeScript?.id ?? UUID()
        let demoScriptTitle = ScriptLibraryStore.shared.activeScript?.displayTitle
            ?? "How I Shoot 4K Studio Videos in One Take"

        let take1 = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: demoScriptTitle,
            createdAt: Date().addingTimeInterval(-3600),
            durationSeconds: 78,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Welcome", startSeconds: 0.2, endSeconds: 0.7, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "back", startSeconds: 0.7, endSeconds: 1.1, passIndex: 0)
            ],
            markers: [
                TakeMarker(kind: .goodTakeStart, timestampSeconds: 0.0, label: "OBS Record Start", wordIndex: 0),
                TakeMarker(kind: .manual, timestampSeconds: 34.0, label: "B-roll cut", wordIndex: 42)
            ],
            scriptID: demoScriptID,
            obsAnchored: true,
            obsOutputFilename: "2026-11-30_14-20-10.mkv"
        )
        let take1Summary = TakeSummary(
            durationSeconds: 78,
            averageWPM: 152,
            targetWPM: 150,
            spokenWordsCompleted: 198,
            totalSpokenWords: 198,
            completionRatio: 1.0,
            retakeCount: 1,
            longestPauseSeconds: 1.8
        )
        let take2 = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: demoScriptTitle,
            createdAt: Date().addingTimeInterval(-600),
            durationSeconds: 64,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Here", startSeconds: 0.4, endSeconds: 0.9, passIndex: 0)
            ],
            markers: [
                TakeMarker(kind: .goodTakeStart, timestampSeconds: 0.0, label: "Take Start", wordIndex: 0)
            ],
            scriptID: demoScriptID,
            obsAnchored: false
        )
        let take2Summary = TakeSummary(
            durationSeconds: 64,
            averageWPM: 146,
            targetWPM: 150,
            spokenWordsCompleted: 156,
            totalSpokenWords: 198,
            completionRatio: 0.79,
            retakeCount: 0,
            longestPauseSeconds: 1.2
        )
        _ = isolatedStore.saveTake(
            record: take1,
            summary: take1Summary,
            scriptID: demoScriptID,
            obsAnchored: true,
            obsOutputFilename: "2026-11-30_14-20-10.mkv"
        )
        _ = isolatedStore.saveTake(
            record: take2,
            summary: take2Summary,
            scriptID: demoScriptID,
            obsAnchored: false
        )

        // 1. Takes History Popover (Dark & Light) + Two-Way OBS Settings (isolated settings)
        let schemes: [(suffix: String, appearance: AppAppearance, scheme: ColorScheme)] = [
            ("dark", .dark, .dark),
            ("light", .light, .light)
        ]
        for item in schemes {
            isolatedSettings.appAppearance = item.appearance
            item.appearance.applyToApplication()
            let palette = DantePalette(colorScheme: item.scheme)

            let historyStage = ZStack {
                palette.sidebarBackground.ignoresSafeArea()
                TakesHistoryView(
                    store: isolatedStore,
                    settings: isolatedSettings,
                    scriptID: demoScriptID,
                    scriptTitle: demoScriptTitle,
                    onRequestExport: { _, _, _, _, _ in }
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.borderStrong, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(item.scheme == .dark ? 0.55 : 0.16), radius: 20, y: 10)
            }
            .preferredColorScheme(item.scheme)
            .frame(width: 460, height: 480)

            let historyPNG = try renderPNG(
                view: historyStage,
                size: NSSize(width: 460, height: 480),
                appearanceName: item.scheme == .dark ? .darkAqua : .aqua
            )
            try historyPNG.write(to: outputDir.appendingPathComponent("macos-takes-history-\(item.suffix).png"))
            XCTAssertGreaterThan(historyPNG.count, 5_000)

            let obsSettingsView = SettingsView(
                settings: isolatedSettings,
                initialTab: .obs,
                isEmbeddedInWindow: true,
                enableLivePreview: false
            )
            .preferredColorScheme(item.scheme)
            .frame(width: 1180, height: 740)

            let obsSettingsPNG = try renderPNG(
                view: obsSettingsView,
                size: NSSize(width: 1180, height: 740),
                appearanceName: item.scheme == .dark ? .darkAqua : .aqua
            )
            try obsSettingsPNG.write(to: outputDir.appendingPathComponent("macos-settings-obs-\(item.suffix).png"))
        }

        // 2. Minimum-width 310px Notch Overlay with 200px hardware notch (Arming + OBS REC states)
        NotchSettings.shared.appAppearance = .dark
        AppAppearance.dark.applyToApplication()
        NotchSettings.shared.notchWidth = NotchSettings.minWidth
        NotchSettings.shared.textAreaHeight = 160

        let notchText = "Here is the exact desk setup I use every week to film crisp 4K studio videos."
        let notchScript = PromptScript(notchText)
        let notchContent = OverlayContent()
        notchContent.words = splitTextIntoWords(notchText)
        notchContent.promptScript = notchScript
        notchContent.totalCharCount = notchContent.words.joined(separator: " ").count
        notchContent.pageCount = 2
        notchContent.hasNextPage = true

        let notchRecognizer = SpeechRecognizer()
        notchRecognizer.isListening = true
        let notchTracker = NotchFrameTracker()
        notchTracker.menuBarHeight = 37
        notchTracker.visibleWidth = NotchSettings.minWidth
        notchTracker.visibleHeight = 37 + 160

        let armingSession = TakeSessionController()
        armingSession.beginSession(
            script: notchScript,
            pageIndex: 0,
            scriptID: demoScriptID,
            scriptTitle: demoScriptTitle,
            targetWPM: 150,
            awaitingOBSStart: true
        )
        let recSession = TakeSessionController()
        recSession.beginSession(
            script: notchScript,
            pageIndex: 0,
            scriptID: demoScriptID,
            scriptTitle: demoScriptTitle,
            targetWPM: 150,
            anchorTimestamp: ProcessInfo.processInfo.systemUptime,
            obsAnchored: true,
            awaitingOBSStart: false
        )

        for (filename, session) in [
            ("macos-notch-obs-arming-310px-dark.png", armingSession),
            ("macos-notch-obs-rec-310px-dark.png", recSession)
        ] {
            let notchStage = ZStack(alignment: .top) {
                DantePalette(colorScheme: .dark).sidebarBackground.ignoresSafeArea()
                ZStack(alignment: .top) {
                    NotchOverlayView(
                        content: notchContent,
                        speechRecognizer: notchRecognizer,
                        menuBarHeight: 37,
                        frameTracker: notchTracker,
                        startExpanded: true,
                        takeSession: session,
                        takeHistoryStore: isolatedStore
                    )
                    .frame(width: NotchSettings.minWidth, height: 37 + 160)

                    // 200px hardware MacBook notch centered at top edge
                    UnevenRoundedRectangle(
                        topLeadingRadius: 0,
                        bottomLeadingRadius: 10,
                        bottomTrailingRadius: 10,
                        topTrailingRadius: 0,
                        style: .continuous
                    )
                    .fill(Color.black)
                    .frame(width: 200, height: 32)
                }
            }
            .preferredColorScheme(.dark)
            .frame(width: 420, height: 240)

            let png = try renderPNG(
                view: notchStage,
                size: NSSize(width: 420, height: 240),
                appearanceName: .darkAqua
            )
            try png.write(to: outputDir.appendingPathComponent(filename))
            XCTAssertGreaterThan(png.count, 5_000)
        }

        // 3. Compact 840x540 Editor with Shorts preset + 4 pages + populated Takes pill
        let previousDirectorMode = NotchSettings.shared.directorModeEnabled
        let previousPages = TextreamService.shared.pages
        let previousPageIndex = TextreamService.shared.currentPageIndex
        let previousActiveScriptID = TextreamService.shared.activeScriptID
        let previousActiveScriptTitle = TextreamService.shared.activeScriptTitle
        let previousSelectedScriptID = ScriptLibraryStore.shared.selectedScriptID
        let shortsScript = ScriptLibraryStore.shared.createScript(
            title: "60s Shorts Studio Tour",
            pages: [
                "Here is the exact desk setup I use every week to film crisp 4K studio videos in a single take.",
                "[PAUSE] Notice how the camera sits directly behind the notch so eye contact never drifts away.",
                "With two-way OBS sync enabled, pressing Start kicks off OBS recording and anchors captions to zero.",
                "Drop markers hands-free and export SRT, VTT, FCPXML, EDL, or Premiere CSV anytime from Takes History."
            ],
            presetID: .shortsReels
        )
        defer {
            ScriptLibraryStore.shared.deleteScript(id: shortsScript.id)
            ScriptLibraryStore.shared.permanentlyDeleteScript(id: shortsScript.id)
            ScriptLibraryStore.shared.selectedScriptID = previousSelectedScriptID
            TextreamService.shared.pages = previousPages
            TextreamService.shared.currentPageIndex = previousPageIndex
            TextreamService.shared.activeScriptID = previousActiveScriptID
            TextreamService.shared.activeScriptTitle = previousActiveScriptTitle
            NotchSettings.shared.directorModeEnabled = previousDirectorMode
        }

        NotchSettings.shared.directorModeEnabled = false
        ScriptLibraryStore.shared.selectedScriptID = shortsScript.id
        TextreamService.shared.pages = shortsScript.pages
        TextreamService.shared.currentPageIndex = 0
        TextreamService.shared.activeScriptID = shortsScript.id
        TextreamService.shared.activeScriptTitle = shortsScript.displayTitle
        _ = isolatedStore.saveTake(
            record: TakeTranscriptRecord(
                id: UUID(),
                scriptTitle: shortsScript.displayTitle,
                createdAt: Date(),
                durationSeconds: 48,
                targetWPM: 165,
                wordTimings: take1.wordTimings,
                markers: take1.markers,
                scriptID: shortsScript.id,
                obsAnchored: true
            ),
            summary: take1Summary,
            scriptID: shortsScript.id,
            obsAnchored: true
        )

        let compactEditor = ContentView(
            initialWorkspaceView: .editor,
            initialShowQuickComposer: false,
            takeHistoryStore: isolatedStore
        )
        .preferredColorScheme(.dark)
        .frame(width: 840, height: 540)

        let compactPNG = try renderPNG(
            view: compactEditor,
            size: NSSize(width: 840, height: 540),
            appearanceName: .darkAqua
        )
        try compactPNG.write(to: outputDir.appendingPathComponent("macos-editor-compact-takes-dark.png"))
        XCTAssertGreaterThan(compactPNG.count, 10_000)

        // 4. Prompter terminal error banner (D5 / TEST-4): Notch 310px minimum width & Floating Dark/Light
        let errorRecognizer = SpeechRecognizer()
        errorRecognizer.error = "Microphone access is denied. Open System Settings or switch to Classic Auto-Scroll."
        errorRecognizer.permissionSettingsURL = SpeechRecognizer.microphoneSettingsURL
        let errorContent = OverlayContent()
        errorContent.applyScriptText("Welcome back to the channel. Today we test Dante's readable prompter error banner.")
        let errorTracker = NotchFrameTracker()

        let notchErrorView = ZStack(alignment: .top) {
            Color(red: 15 / 255, green: 18 / 255, blue: 24 / 255)
            NotchOverlayView(
                content: errorContent,
                speechRecognizer: errorRecognizer,
                menuBarHeight: 37,
                frameTracker: errorTracker,
                startExpanded: true
            )
            .frame(width: NotchSettings.minWidth, height: 37 + 168)
        }
        .preferredColorScheme(.dark)
        .frame(width: 340, height: 225)

        let notchErrorPNG = try renderPNG(
            view: notchErrorView,
            size: NSSize(width: 340, height: 225),
            appearanceName: .darkAqua
        )
        try notchErrorPNG.write(to: outputDir.appendingPathComponent("macos-notch-error-310px-dark.png"))
        XCTAssertGreaterThan(notchErrorPNG.count, 4_000)

        for (scheme, appearance, filename) in [
            (ColorScheme.dark, NSAppearance.Name.darkAqua, "macos-floating-error-dark.png"),
            (ColorScheme.light, NSAppearance.Name.aqua, "macos-floating-error-light.png")
        ] {
            let floatingErrorView = ZStack {
                (scheme == .dark
                    ? Color(red: 15 / 255, green: 18 / 255, blue: 24 / 255)
                    : Color(red: 244 / 255, green: 246 / 255, blue: 250 / 255))
                FloatingOverlayView(
                    content: errorContent,
                    speechRecognizer: errorRecognizer,
                    baseHeight: 190,
                    followingCursor: false,
                    startExpanded: true
                )
                .frame(width: 420, height: 210)
            }
            .preferredColorScheme(scheme)
            .frame(width: 460, height: 250)

            let floatingPNG = try renderPNG(
                view: floatingErrorView,
                size: NSSize(width: 460, height: 250),
                appearanceName: appearance
            )
            try floatingPNG.write(to: outputDir.appendingPathComponent(filename))
            XCTAssertGreaterThan(floatingPNG.count, 4_000)
        }
    }

    @ViewBuilder
    private func makeOverlayStageView(
        mode: OverlayMode,
        scheme: ColorScheme,
        content: OverlayContent,
        recognizer: SpeechRecognizer,
        tracker: NotchFrameTracker
    ) -> some View {
        let palette = DantePalette(colorScheme: scheme)
        let menuBarHeight: CGFloat = 37

        ZStack(alignment: .top) {
            // Subtle studio desktop backdrop with the Dante workspace resting below the menu bar
            palette.sidebarBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Realistic macOS menu bar strip
                HStack(spacing: 14) {
                    Image(systemName: "apple.logo")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Dante for Creators")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("File")
                    Text("Edit")
                    Text("Teleprompter")
                    Text("View")
                    Spacer()
                    Image(systemName: "mic.fill")
                        .foregroundStyle(palette.accent)
                    Image(systemName: "wifi")
                    Text("Thu 9:41 AM")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 18)
                .frame(height: menuBarHeight)
                .background(palette.surface.opacity(scheme == .dark ? 0.92 : 0.96))
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(palette.borderSubtle)
                        .frame(height: 1)
                }

                // Underlying workspace window gently framed on the desktop
                ContentView(
                    initialWorkspaceView: .editor,
                    initialShowQuickComposer: false
                )
                .frame(width: 1080, height: 635)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.borderStrong, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(scheme == .dark ? 0.45 : 0.12), radius: 24, y: 12)
                .opacity(mode == .pinned ? 0.62 : 0.48)
                .padding(.top, 34)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }

            if mode == .pinned {
                // Snapped-to-notch teleprompter docked flush to the top edge of the screen
                ZStack(alignment: .top) {
                    NotchOverlayView(
                        content: content,
                        speechRecognizer: recognizer,
                        menuBarHeight: menuBarHeight,
                        frameTracker: tracker,
                        startExpanded: true
                    )
                    .frame(width: 420, height: menuBarHeight + 190)
                    .shadow(color: Color.black.opacity(scheme == .dark ? 0.65 : 0.28), radius: 22, y: 10)

                    // Hardware MacBook camera notch centered at top edge
                    UnevenRoundedRectangle(
                        topLeadingRadius: 0,
                        bottomLeadingRadius: 10,
                        bottomTrailingRadius: 10,
                        topTrailingRadius: 0,
                        style: .continuous
                    )
                    .fill(Color.black)
                    .frame(width: 176, height: 30)
                    .overlay {
                        Circle()
                            .fill(Color(red: 28 / 255, green: 34 / 255, blue: 46 / 255))
                            .frame(width: 8, height: 8)
                            .overlay(
                                Circle()
                                    .fill(Color(red: 69 / 255, green: 106 / 255, blue: 246 / 255).opacity(0.45))
                                    .frame(width: 3, height: 3)
                            )
                    }
                }
            } else {
                // Floating studio teleprompter overlay centered above the workspace
                FloatingOverlayView(
                    content: content,
                    speechRecognizer: recognizer,
                    baseHeight: 235,
                    followingCursor: false,
                    startExpanded: true
                )
                .frame(width: 460, height: 245)
                .shadow(
                    color: Color.black.opacity(scheme == .dark ? 0.60 : 0.18),
                    radius: 28,
                    y: 14
                )
                .padding(.top, 118)
            }
        }
    }

    private func seedDemoWorkspace() {
        let store = ScriptLibraryStore.shared
        let settings = NotchSettings.shared
        UserDefaults.standard.set(true, forKey: CreatorOnboardingView.completedDefaultsKey)
        UserDefaults.standard.set(true, forKey: StudioFeatureFlags.whatMovedSeenDefaultsKey)
        settings.hasDismissedSetupChecklist = false
        settings.hasCompletedFirstSession = false
        settings.listeningMode = .wordTracking
        settings.speechEngine = .apple
        settings.overlayMode = .pinned

        let demoSpecs: [(title: String, preset: CreatorPresetID, pinned: Bool, pages: [String])] = [
            (
                "How I Shoot 4K Studio Videos in One Take",
                .youtubeStudio,
                true,
                CreatorPreset.preset(for: .youtubeStudio).starterPages
            ),
            (
                "60s Vertical Studio Lighting Breakdown",
                .shortsReels,
                true,
                CreatorPreset.preset(for: .shortsReels).starterPages
            ),
            (
                "Creator Ops Podcast Ep. 14 — Audio Chain",
                .podcastInterview,
                false,
                CreatorPreset.preset(for: .podcastInterview).starterPages
            ),
            (
                "Q4 Product Launch Keynote",
                .keynoteLive,
                false,
                CreatorPreset.preset(for: .keynoteLive).starterPages
            ),
            (
                "Camera Rig & Teleprompter Glass Setup",
                .youtubeStudio,
                false,
                ["[intro — calm studio tone]\nHere is the exact desk setup I use every week so I can look straight into the 35mm lens while reading complex technical scripts naturally."]
            )
        ]

        var primary: DanteScript?
        for spec in demoSpecs {
            let created = store.createScript(title: spec.title, pages: spec.pages, presetID: spec.preset)
            if spec.pinned {
                store.togglePin(id: created.id)
            }
            if primary == nil {
                primary = created
            }
        }

        if let primary {
            store.selectScript(primary)
            TextreamService.shared.pages = primary.pages
            TextreamService.shared.savedPages = primary.pages
            TextreamService.shared.currentPageIndex = 0
            settings.apply(preset: CreatorPreset.preset(for: .youtubeStudio))
        }
    }

    private func renderPNG<V: View>(
        view: V,
        size: NSSize,
        appearanceName: NSAppearance.Name
    ) throws -> Data {
        let appearance = NSAppearance(named: appearanceName)
        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.appearance = appearance

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentView = hostingView
        window.layoutIfNeeded()
        hostingView.layoutSubtreeIfNeeded()

        // Allow SwiftUI state, onAppear, and NSTextView highlighting to settle
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        hostingView.layoutSubtreeIfNeeded()

        guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
            throw NSError(domain: "DanteScreenshotCapture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create bitmapImageRep"])
        }
        hostingView.cacheDisplay(in: hostingView.bounds, to: rep)

        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "DanteScreenshotCapture", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
        }
        window.orderOut(nil)
        return png
    }
}
