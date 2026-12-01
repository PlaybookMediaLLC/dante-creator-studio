//
//  Issue27Tests.swift
//  TextreamiOSTests
//
//  Comprehensive Swift Testing suite for Issue #27 on iOS:
//  - AppModel persistence & multi-page inline edit updates
//  - PromptSessionController inline edit, Talking Points timer/navigation, and multi-take orchestration
//  - RecordingSceneBuilder & MultiTakeSessionStore security / crash-safe hygiene
//  - Real AVAssetWriter -> MultiTakeVideoComposer end-to-end MP4 + CoreText kinetic caption
//    integration test verifying spatial luma contrast in the burned-in caption region.
//

@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import TextreamiOS

@MainActor
private final class Issue27MockCaptureController: PromptCaptureControlling {
    var recordingState: CaptureRecordingState = .idle
    var isCameraAvailable = true
    var isAudioAvailable = true
    var isPhotosAccessReady = false // Multi-take must NOT require Photos permission during recording!
    var isSwitchingCamera = false
    var canRetrySave = false
    var isInterrupted = false
    var elapsedRecordingTime: TimeInterval = 0
    var errorMessage: String?
    var onInterrupted: (() -> Void)?
    var stagedTakeHandler: (@MainActor (URL, TimeInterval) -> Void)?
    var stagedTakeFailureHandler: (@MainActor (URL, String?) -> Void)?
    private(set) var isPausedForReview = false
    private(set) var lastStagedDestinationURL: URL?

    var isRecording: Bool {
        recordingState == .starting || recordingState == .recording || recordingState == .stopping
    }

    var isActivelyRecording: Bool {
        recordingState == .recording || recordingState == .stopping
    }

    var isSaving: Bool { recordingState == .saving }

    func connectSpeechFollower(_ follower: SpeechFollower) {}

    func prepare(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        cameraRequired: Bool
    ) async -> Bool {
        true
    }

    func preparePhotosAccessForRecording() async -> Bool {
        isPhotosAccessReady
    }

    func startRecording() async -> Bool {
        recordingState = .recording
        return true
    }

    func startStagedTakeRecording(to destinationURL: URL) async -> Bool {
        lastStagedDestinationURL = destinationURL
        recordingState = .recording
        return true
    }

    func simulateStagedTakeCompletion(duration: TimeInterval = 2.0) {
        guard let url = lastStagedDestinationURL else { return }
        recordingState = .idle
        stagedTakeHandler?(url, duration)
    }

    func stopRecording() {
        recordingState = .idle
    }

    func retrySaving() async {}
    func discardPendingRecording() {}
    func switchCamera() {}

    func pauseSessionForReview() {
        isPausedForReview = true
    }

    func resumeSessionAfterReview() {
        isPausedForReview = false
    }

    func stopSession() {
        recordingState = .idle
        isPausedForReview = false
    }
}

@Suite("Issue 27 Solo Creator Workflow")
struct Issue27Tests {

    private func makeConfig(
        script: String,
        pages: [String] = [],
        sessionMode: SessionMode = .read,
        followMode: FollowMode = .classic,
        displayMode: PrompterDisplayMode = .teleprompter,
        multiTakeEnabled: Bool = false
    ) -> PromptSessionConfiguration {
        PromptSessionConfiguration(
            script: script,
            sessionMode: sessionMode,
            cameraEnabled: sessionMode == .record,
            followMode: followMode,
            mirrorEnabled: false,
            mirrorAxis: .horizontal,
            readingPosition: .nearCamera,
            scrollSpeed: 3.0,
            fontFamily: .sans,
            fontSize: .lg,
            textColor: .white,
            cueColor: .white,
            cueBrightness: .dim,
            overlayOpacity: 0.5,
            speechLocaleIdentifier: "en-US",
            pages: pages,
            displayMode: displayMode,
            talkingPointsDefaultCardSeconds: 20,
            multiTakeEnabled: multiTakeEnabled
        )
    }

    // MARK: - AppModel Persistence & Multi-Page Updates

    @MainActor
    @Test
    func appModelPersistsDisplayModeCardDurationAndMultiTake() throws {
        let suiteName = "Issue27Tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        #expect(model.displayMode == .teleprompter)
        #expect(model.talkingPointsDefaultCardSeconds == 20)
        #expect(model.multiTakeEnabled == false)

        model.displayMode = .talkingPoints
        model.talkingPointsDefaultCardSeconds = 45
        model.multiTakeEnabled = true
        model.sessionMode = .record

        let reloaded = AppModel(defaults: defaults)
        #expect(reloaded.displayMode == .talkingPoints)
        #expect(reloaded.talkingPointsDefaultCardSeconds == 45)
        #expect(reloaded.multiTakeEnabled == true)

        let config = reloaded.configuration()
        #expect(config.displayMode == .talkingPoints)
        #expect(config.talkingPointsDefaultCardSeconds == 45)
        #expect(config.multiTakeEnabled == true)

        // Updating pages preserves multi-page structure and updates script
        reloaded.updatePages(["Updated page one", "Page two preserved"], forScriptID: reloaded.selectedScriptID)
        #expect(reloaded.script == "Updated page one")
        #expect(reloaded.activeScript?.pages == ["Updated page one", "Page two preserved"])
    }

    @MainActor
    @Test
    func multiPageInlineEditTargetsCurrentPageAndPersists() async throws {
        let mock = Issue27MockCaptureController()
        let pages = [
            "Page one stays intact.",
            "Page two **bold** opening. Second line on page two."
        ]
        let controller = PromptSessionController(
            configuration: makeConfig(
                script: pages[0],
                pages: pages,
                sessionMode: .read,
                followMode: .classic
            ),
            captureBridge: mock
        )
        await controller.prepare()
        defer { controller.shutdown() }

        var persistedPages: [String] = []
        controller.onPagesDidUpdate = { updated, _ in
            persistedPages = updated
        }

        controller.goToPage(1)
        #expect(controller.currentPageIndex == 1)

        let ctx = try #require(controller.beginInlineEdit())
        #expect(ctx.segmentText == "Page two **bold** opening.")

        let committed = controller.commitInlineEdit(
            editedText: "Page two revised opening.",
            resumeAfterSave: false
        )
        #expect(committed == true)
        #expect(persistedPages.count == 2)
        #expect(persistedPages[0] == "Page one stays intact.")
        #expect(persistedPages[1] == "Page two revised opening. Second line on page two.")
        #expect(controller.pages == persistedPages)
    }

    // MARK: - Pillar 1: Inline Quick Edit on iOS

    @MainActor
    @Test
    func promptSessionControllerInlineEditPreservesOffsetAndPropagatesChanges() async throws {
        let mock = Issue27MockCaptureController()
        let script = "First sentence stays untouched. Second sentence has original phrasing here."
        let controller = PromptSessionController(
            configuration: makeConfig(script: script, sessionMode: .read, followMode: .classic),
            captureBridge: mock
        )
        defer { controller.shutdown() }

        var persistedPages: [String]?
        controller.onPagesDidUpdate = { pages, _ in
            persistedPages = pages
        }

        await controller.prepare()
        let secondStart = controller.prompt.sentenceStartOffsets[1]
        let cursorOffset = secondStart + 7 // "Second "
        controller.jump(to: cursorOffset)

        let ctx = try #require(controller.beginInlineEdit())
        #expect(controller.isInlineEditing)
        #expect(!controller.isPromptRunning)
        #expect(ctx.segmentText == "Second sentence has original phrasing here.")

        // Empty edit rejected without closing editor
        #expect(!controller.commitInlineEdit(editedText: "   ", resumeAfterSave: true))
        #expect(controller.isInlineEditing)
        #expect(controller.inlineEditError != nil)

        // Valid edit preserves exact offset, persists pages, and resumes
        let committed = controller.commitInlineEdit(
            editedText: "Second sentence has sharper wording here.",
            resumeAfterSave: true
        )
        #expect(committed)
        #expect(!controller.isInlineEditing)
        #expect(controller.isPromptRunning)
        #expect(controller.effectiveCharacterCount == cursorOffset)
        #expect(persistedPages?.first?.contains("sharper wording") == true)
    }

    // MARK: - Pillar 2: Talking Points Mode on iOS

    @MainActor
    @Test
    func promptSessionControllerTalkingPointsNavigationAndGuards() async {
        let mock = Issue27MockCaptureController()
        let outline = """
        ## Intro [0:25]
        - Hook the viewer in five seconds
        - Preview the main result
        """
        let controller = PromptSessionController(
            configuration: makeConfig(
                script: outline,
                pages: [outline],
                sessionMode: .read,
                followMode: .classic,
                displayMode: .talkingPoints
            ),
            captureBridge: mock
        )
        defer { controller.shutdown() }

        await controller.prepare()
        #expect(controller.isTalkingPoints)
        #expect(!controller.canAdjustScrollSpeed)
        #expect(controller.talkingPointsDeck.cards.count == 2)
        #expect(controller.activeCardIndex == 0)
        #expect(controller.progress == 0.5)

        controller.advanceCard()
        #expect(controller.activeCardIndex == 1)
        #expect(controller.progress == 1.0)
        // Final card never triggers isFinished in Talking Points mode
        #expect(!controller.isFinished)

        controller.rewindCard()
        #expect(controller.activeCardIndex == 0)
    }

    // MARK: - Pillar 3: Multi-Take Staging Security, Store & Controller

    @MainActor
    @Test
    func multiTakeStoreRejectsPathTraversalAndSymlinkEscapes() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Issue27StoreTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = MultiTakeSessionStore(
            baseDirectory: tempRoot.appendingPathComponent("staging", isDirectory: true),
            exportTemporaryDirectory: tempRoot.appendingPathComponent("exports", isDirectory: true)
        )
        let sessionID = UUID()

        // Filename validator rejects traversal, subdirs, non-.mov extensions
        #expect(!MultiTakeFilenameValidator.isValid("../escape.mov"))
        #expect(!MultiTakeFilenameValidator.isValid("sub/take.mov"))
        #expect(!MultiTakeFilenameValidator.isValid("take.mp4"))
        #expect(!MultiTakeFilenameValidator.isValid(".mov"))
        #expect(MultiTakeFilenameValidator.isValid("\(UUID().uuidString.lowercased()).mov"))

        #expect(throws: Error.self) {
            _ = try store.resolveTakeURL(sessionID: sessionID, relativeFilename: "../escape.mov")
        }

        // Symlink inside session directory pointing outside must be rejected
        let sessionDir = try store.sessionDirectory(for: sessionID)
        let outsideFile = tempRoot.appendingPathComponent("outside.mov")
        try Data("secret".utf8).write(to: outsideFile)
        let symlinkName = "\(UUID().uuidString.lowercased()).mov"
        let symlinkURL = sessionDir.appendingPathComponent(symlinkName)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideFile)

        #expect(throws: Error.self) {
            _ = try store.resolveTakeURL(sessionID: sessionID, relativeFilename: symlinkName)
        }
    }

    @MainActor
    @Test
    func multiTakeControllerRecordsWithoutPhotosPermissionAndSupportsKeeperReviewIsolation() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Issue27MultiTake-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = MultiTakeSessionStore(
            baseDirectory: tempRoot.appendingPathComponent("staging", isDirectory: true),
            exportTemporaryDirectory: tempRoot.appendingPathComponent("exports", isDirectory: true)
        )
        let mock = Issue27MockCaptureController()
        let script = "## Hook\nOpening scene line.\n\n## Body\nSecond scene line."
        let controller = PromptSessionController(
            configuration: makeConfig(
                script: script,
                pages: [script],
                sessionMode: .record,
                followMode: .classic,
                displayMode: .teleprompter,
                multiTakeEnabled: true
            ),
            captureBridge: mock,
            multiTakeStore: store
        )
        defer { controller.shutdown() }

        await controller.prepare()
        #expect(controller.isMultiTakeActive)
        // Photos access is false in mock, yet canRecord is true for staged multi-take!
        #expect(!mock.isPhotosAccessReady)
        #expect(controller.canRecord)
        #expect(controller.multiTakeSession?.scenes.count == 2)

        // Record Take 1 for Scene 1
        await controller.toggleRecording()
        #expect(mock.recordingState == .recording)
        #expect(!controller.canSwitchScene)
        mock.simulateStagedTakeCompletion(duration: 2.4)

        let sessionAfterTake1 = try #require(controller.multiTakeSession)
        let scene0 = sessionAfterTake1.scenes[0]
        #expect(sessionAfterTake1.takes(for: scene0.id).count == 1)
        #expect(sessionAfterTake1.keeperTake(for: scene0.id)?.takeNumber == 1)

        // Review pauses camera session & resumes on exit
        controller.beginMultiTakeReview()
        #expect(controller.isReviewingMultiTake)
        #expect(mock.isPausedForReview)
        #expect(!controller.canRecord)

        controller.endMultiTakeReview()
        #expect(!controller.isReviewingMultiTake)
        #expect(!mock.isPausedForReview)
    }

    // MARK: - Pillar 3: Real AVAssetWriter -> MultiTakeVideoComposer + Spatial Luma Contrast

    @Test
    func composerGeometryAndFrameRateHelpersHandleRotationsAndMirroredTransforms() throws {
        // 90-degree rotated 640x480 -> 480x640 even render size
        let rot90 = CGAffineTransform(rotationAngle: .pi / 2)
        let size = try #require(
            MultiTakeVideoComposer.canonicalRenderSize(
                naturalSize: CGSize(width: 640, height: 480),
                preferredTransform: rot90
            )
        )
        #expect(size == CGSize(width: 480, height: 640))

        // Front-camera mirrored transform (det < 0) produces finite valid aspect-fit transform
        let mirrored = CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -640, y: 0)
        let fit = MultiTakeVideoComposer.aspectFitTransform(
            naturalSize: CGSize(width: 640, height: 480),
            preferredTransform: mirrored,
            renderSize: CGSize(width: 480, height: 640)
        )
        #expect(fit != nil)

        #expect(MultiTakeVideoComposer.snappedFrameRate(from: [29.97, 59.94]) == 60)
        #expect(MultiTakeVideoComposer.snappedFrameRate(from: [23.976]) == 24)
        #expect(MultiTakeVideoComposer.snappedFrameRate(from: []) == 30)
    }

    @MainActor
    @Test
    func composerStitchesRealSyntheticPortraitClipsWithBurnedInKineticCaptions() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Issue27ComposeE2E-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clip1URL = tempDir.appendingPathComponent("scene1.mov")
        let clip2URL = tempDir.appendingPathComponent("scene2.mov")
        let outputURL = tempDir.appendingPathComponent("stitched.mp4")

        // Write two real 16-aligned 640x480 clips with 90-degree portrait transform (oriented 480x640)
        // on a dark solid background (RGB 12, 12, 16) so burned-in white/yellow captions stand out cleanly.
        try await Self.writeSyntheticClip(
            to: clip1URL,
            width: 640,
            height: 480,
            frameCount: 45,
            fps: 30,
            preferredTransform: CGAffineTransform(rotationAngle: .pi / 2)
        )
        try await Self.writeSyntheticClip(
            to: clip2URL,
            width: 640,
            height: 480,
            frameCount: 45,
            fps: 30,
            preferredTransform: CGAffineTransform(rotationAngle: .pi / 2)
        )

        let composer = MultiTakeVideoComposer()
        let result = try await composer.compose(
            segments: [
                MultiTakeComposeSegment(
                    url: clip1URL,
                    sceneTitle: "Hook",
                    spokenText: "HELLO CREATORS WELCOME STUDIO",
                    transcriptRecord: nil
                ),
                MultiTakeComposeSegment(
                    url: clip2URL,
                    sceneTitle: "Outro",
                    spokenText: "SUBSCRIBE AND KEEP RECORDING",
                    transcriptRecord: nil
                )
            ],
            outputURL: outputURL,
            options: MultiTakeComposeOptions(
                captionsEnabled: true,
                captionStyle: .boldPop,
                captionPosition: .lowerThird,
                scriptTitle: "E2E Kinetic Test"
            )
        )

        #expect(FileManager.default.fileExists(atPath: outputURL.path))
        #expect(result.renderSize == CGSize(width: 480, height: 640))
        #expect(result.durationSeconds >= 2.7 && result.durationSeconds <= 3.3)
        #expect(!result.captionPlan.phrases.isEmpty)

        // Verify output MP4 is decodable and has burned-in caption pixels in the lower-third band.
        let exportedAsset = AVURLAsset(url: outputURL)
        let videoTracks = try await exportedAsset.loadTracks(withMediaType: .video)
        #expect(!videoTracks.isEmpty)
        let exportedNaturalSize = try await videoTracks[0].load(.naturalSize)
        #expect(exportedNaturalSize == CGSize(width: 480, height: 640))

        // Extract a frame right in the middle of the first phrase and verify spatial luma contrast:
        // lower-third caption band vs uncaptioned upper-third band.
        let firstPhrase = try #require(result.captionPlan.phrases.first)
        let sampleTimeSeconds = (firstPhrase.startSeconds + firstPhrase.endSeconds) * 0.5
        let generator = AVAssetImageGenerator(asset: exportedAsset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)
        let generated = try await generator.image(
            at: CMTime(seconds: sampleTimeSeconds, preferredTimescale: 600)
        )

        let (upperMeanLuma, lowerMaxLuma) = await Self.measureCaptionBandLuma(in: generated.image)
        // Dark background upper band stays low (< 40/255); burned-in white/yellow caption pixels in lower band exceed 150/255!
        #expect(upperMeanLuma < 40.0)
        #expect(lowerMaxLuma > 150.0)

        // Verify Studio Pill (with narrow single-character token "I") and Minimal Classic styles export valid burned-in captions
        for style in [KineticCaptionStyle.studioPill, KineticCaptionStyle.minimalClassic] {
            let styledURL = tempDir.appendingPathComponent("stitched-\(style.rawValue).mp4")
            let styledResult = try await composer.compose(
                segments: [
                    MultiTakeComposeSegment(
                        url: clip1URL,
                        sceneTitle: "Hook",
                        spokenText: "I TEST STUDIO CAPTION STYLE",
                        transcriptRecord: nil
                    )
                ],
                outputURL: styledURL,
                options: MultiTakeComposeOptions(
                    captionsEnabled: true,
                    captionStyle: style,
                    captionPosition: .lowerThird,
                    scriptTitle: "Style \(style.rawValue)"
                )
            )
            #expect(FileManager.default.fileExists(atPath: styledURL.path))
            #expect(styledResult.durationSeconds > 1.0)
            let styledPhrase = try #require(styledResult.captionPlan.phrases.first)
            let styledSample = (styledPhrase.startSeconds + styledPhrase.endSeconds) * 0.5
            let styledGen = AVAssetImageGenerator(asset: AVURLAsset(url: styledURL))
            styledGen.appliesPreferredTrackTransform = true
            styledGen.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
            styledGen.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)
            let styledFrame = try await styledGen.image(at: CMTime(seconds: styledSample, preferredTimescale: 600))
            let (styledUpper, styledLower) = await Self.measureCaptionBandLuma(in: styledFrame.image)
            #expect(styledUpper < 40.0)
            #expect(styledLower > 150.0)
        }
    }

    @MainActor
    @Test
    func multiTakeStoreDeletePromotesKeeperAndSweepsOrphansAndExpiredSessions() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Issue27SweepTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = MultiTakeSessionStore(
            baseDirectory: tempRoot.appendingPathComponent("staging", isDirectory: true),
            exportTemporaryDirectory: tempRoot.appendingPathComponent("exports", isDirectory: true)
        )
        let scene = RecordingScene(
            index: 0,
            title: "Hook",
            rawText: "Hook line",
            spokenText: "Hook line",
            targetDurationSeconds: 15,
            sourcePageIndex: 0,
            sourceRangeInPage: 0..<9
        )
        var session = MultiTakeSession(scriptTitle: "Sweep Demo", scenes: [scene])

        let take1ID = UUID()
        let take2ID = UUID()
        let (take1URL, take1File) = try store.makeTakeURL(sessionID: session.id, takeID: take1ID)
        let (take2URL, take2File) = try store.makeTakeURL(sessionID: session.id, takeID: take2ID)
        try Data("clip1".utf8).write(to: take1URL)
        try Data("clip2".utf8).write(to: take2URL)

        session.takesBySceneID[scene.id] = [
            try RecordedSceneTake(id: take1ID, sceneID: scene.id, takeNumber: 1, relativeFilename: take1File, durationSeconds: 1.5, isKeeper: false),
            try RecordedSceneTake(id: take2ID, sceneID: scene.id, takeNumber: 2, relativeFilename: take2File, durationSeconds: 2.0, isKeeper: true)
        ]
        #expect(store.saveSession(session))

        // Deleting keeper Take 2 promotes Take 1 to keeper and unlinks Take 2 file
        #expect(store.deleteTake(in: &session, sceneID: scene.id, takeID: take2ID))
        #expect(!FileManager.default.fileExists(atPath: take2URL.path))
        #expect(session.keeperTake(for: scene.id)?.id == take1ID)

        // Create an old orphan .mov and a fresh active .mov
        let oldOrphanID = UUID()
        let activeID = UUID()
        let (oldOrphanURL, _) = try store.makeTakeURL(sessionID: session.id, takeID: oldOrphanID)
        let (activeURL, _) = try store.makeTakeURL(sessionID: session.id, takeID: activeID)
        try Data("orphan".utf8).write(to: oldOrphanURL)
        try Data("active".utf8).write(to: activeURL)
        let twoMinutesAgo = Date().addingTimeInterval(-120)
        try FileManager.default.setAttributes([.modificationDate: twoMinutesAgo], ofItemAtPath: oldOrphanURL.path)

        store.sweepOrphanedTakes(in: session.id, activeRecordingURL: activeURL, gracePeriodSeconds: 60)
        #expect(!FileManager.default.fileExists(atPath: oldOrphanURL.path))
        #expect(FileManager.default.fileExists(atPath: activeURL.path))
        #expect(FileManager.default.fileExists(atPath: take1URL.path))
    }

    @MainActor
    @Test
    func multiTakeInlineEditShiftsSubsequentSceneProvenanceAndUpdatesTalkingPointsTitle() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Issue27Provenance-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = MultiTakeSessionStore(
            baseDirectory: tempRoot.appendingPathComponent("staging", isDirectory: true),
            exportTemporaryDirectory: tempRoot.appendingPathComponent("exports", isDirectory: true)
        )
        let mock = Issue27MockCaptureController()
        let outline = "## Section [1:00]\n- First bullet original\n- Second bullet unchanged"
        let controller = PromptSessionController(
            configuration: makeConfig(
                script: outline,
                pages: [outline],
                sessionMode: .record,
                followMode: .classic,
                displayMode: .talkingPoints,
                multiTakeEnabled: true
            ),
            captureBridge: mock,
            multiTakeStore: store
        )
        defer { controller.shutdown() }

        await controller.prepare()
        let beforeSecondRange = try #require(controller.multiTakeSession?.scenes[1].sourceRangeInPage)
        let beforeBudget = try #require(controller.multiTakeSession?.scenes[0].targetDurationSeconds)
        #expect(controller.talkingPointsDeck.cards.first?.targetDurationSeconds == beforeBudget)

        _ = try #require(controller.beginInlineEdit())
        let edited = "- First bullet expanded with extra wording"
        #expect(controller.commitInlineEdit(editedText: edited, resumeAfterSave: false))

        let updatedSession = try #require(controller.multiTakeSession)
        #expect(updatedSession.scenes[0].title.contains("First bullet expanded"))
        let afterSecondRange = updatedSession.scenes[1].sourceRangeInPage
        let expectedDelta = edited.count - "- First bullet original".count
        #expect(afterSecondRange.lowerBound == beforeSecondRange.lowerBound + expectedDelta)
    }

    @MainActor
    @Test
    func speechFollowerUpdateSourcePreservesCharacterCountAndUpdatesSmartRetakeFlag() {
        let original = PromptScript("Alpha beta gamma delta epsilon")
        let follower = SpeechFollower()
        follower.updateSource(original, preservingCharacterCount: 0, smartRetakeEnabled: true)
        let offset = original.words[2].characterRange.lowerBound
        follower.jump(to: offset, forceRestart: false)
        #expect(follower.recognizedCharacterCount == offset)
        #expect(follower.smartRetakeEnabled)

        let updated = PromptScript("Alpha beta gamma zeta theta")
        follower.updateSource(updated, preservingCharacterCount: offset, smartRetakeEnabled: false)
        #expect(follower.recognizedCharacterCount == offset)
        #expect(!follower.smartRetakeEnabled)
    }

    @MainActor
    @Test
    func speechFollowerClosedGateCleansUpAndPreservesOffsetWithoutLeakingLease() async {
        let (follower, coordinator) = SpeechFollower.makeIsolatedForTesting()
        let initial = PromptScript("Alpha beta gamma delta epsilon")
        let prepared = await follower.prepare(
            source: initial,
            mode: .voiceActivated,
            localeIdentifier: "en-US",
            smartRetakeEnabled: false
        )
        #expect(prepared)
        let offset = initial.words[2].characterRange.lowerBound
        follower.jump(to: offset, forceRestart: false)
        follower.start()
        #expect(follower.isListening)
        #expect(follower.hasActiveLiveASRLease)

        // Closing AudioInputGate during active following must tear down listening and release liveASR lease
        // when updateSource(_:preservingCharacterCount:smartRetakeEnabled:) or resume(preservingOffset:) runs.
        _ = coordinator.beginSynthesisPlayback()
        #expect(!coordinator.isMicCaptureAllowed)

        let updated = PromptScript("Alpha beta gamma zeta theta")
        follower.updateSource(updated, preservingCharacterCount: offset, smartRetakeEnabled: false)
        #expect(!follower.isListening)
        #expect(!follower.hasActiveLiveASRLease)
        #expect(follower.recognizedCharacterCount == offset)

        follower.resume(preservingOffset: true)
        #expect(!follower.isListening)
        #expect(!follower.hasActiveLiveASRLease)
        #expect(follower.recognizedCharacterCount == offset)

        // Updating to an empty source while gate is open must also release any active lease.
        coordinator.abortSynthesisPlaybackImmediately()
        #expect(coordinator.isMicCaptureAllowed)
        follower.resume(preservingOffset: true)
        #expect(follower.isListening)
        #expect(follower.hasActiveLiveASRLease)
        #expect(follower.recognizedCharacterCount == offset)

        follower.updateSource(PromptScript(""), preservingCharacterCount: 0, smartRetakeEnabled: false)
        #expect(!follower.isListening)
        #expect(!follower.hasActiveLiveASRLease)
    }

    // MARK: - Synthetic Video & Luma Helpers

    private nonisolated static func writeSyntheticClip(
        to url: URL,
        width: Int,
        height: Int,
        frameCount: Int,
        fps: Int32,
        preferredTransform: CGAffineTransform
    ) async throws {
        // Run pixel generation and AVAssetWriter encoding off MainActor so Swift 6.2
        // SE-0461 caller-inherited isolation never starves MainActor timer tests running in parallel.
        try await Task.detached(priority: .utility) {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            input.expectsMediaDataInRealTime = false
            input.transform = preferredTransform

            let sourcePixelAttributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: sourcePixelAttributes
            )
            writer.add(input)
            guard writer.startWriting() else {
                throw writer.error ?? NSError(domain: "Issue27SyntheticWriter", code: -1)
            }
            writer.startSession(atSourceTime: .zero)

            let rowByteCount = width * 4
            var rowTemplate = [UInt8](repeating: 0, count: rowByteCount)
            for x in 0..<width {
                let offset = x * 4
                rowTemplate[offset] = 16     // B
                rowTemplate[offset + 1] = 12 // G
                rowTemplate[offset + 2] = 12 // R
                rowTemplate[offset + 3] = 255 // A
            }

            for frameIdx in 0..<frameCount {
                var waitIterations = 0
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else {
                        throw writer.error ?? NSError(domain: "Issue27SyntheticWriter", code: -2)
                    }
                    waitIterations += 1
                    if waitIterations > 1000 {
                        throw NSError(domain: "Issue27SyntheticWriter", code: -3)
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
                var pixelBuffer: CVPixelBuffer?
                let status: CVReturn
                if let pool = adaptor.pixelBufferPool {
                    status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
                } else {
                    status = CVPixelBufferCreate(
                        kCFAllocatorDefault,
                        width,
                        height,
                        kCVPixelFormatType_32BGRA,
                        sourcePixelAttributes as CFDictionary,
                        &pixelBuffer
                    )
                }
                guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
                    throw NSError(domain: "Issue27SyntheticWriter", code: Int(status))
                }
                CVPixelBufferLockBaseAddress(buffer, [])
                if let base = CVPixelBufferGetBaseAddress(buffer) {
                    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
                    let copyCount = min(rowByteCount, bytesPerRow)
                    rowTemplate.withUnsafeBytes { src in
                        if let srcBase = src.baseAddress {
                            for y in 0..<height {
                                memcpy(base.advanced(by: y * bytesPerRow), srcBase, copyCount)
                            }
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])

                let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)
                guard adaptor.append(buffer, withPresentationTime: pts) else {
                    throw writer.error ?? NSError(domain: "Issue27SyntheticWriter", code: -4)
                }
            }

            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frameCount), timescale: fps))
            await writer.finishWriting()
            guard writer.status == .completed else {
                throw writer.error ?? NSError(domain: "Issue27SyntheticWriter", code: -5)
            }
        }.value
    }

    private nonisolated static func measureCaptionBandLuma(
        in image: CGImage
    ) async -> (upperMean: Double, lowerMax: Double) {
        await Task.detached(priority: .utility) {
            let width = image.width
            let height = image.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return (0.0, 0.0)
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

            // CGContext uses top-left memory order: row 0 = top of image, row height-1 = bottom.
            let upperEnd = max(1, Int(Double(height) * 0.25))
            let lowerStart = max(0, Int(Double(height) * 0.68))
            let lowerEnd = min(height, Int(Double(height) * 0.96))

            var upperSum: Double = 0
            var upperCount: Double = 0
            for y in 0..<upperEnd {
                for x in 0..<width {
                    let idx = (y * width + x) * 4
                    let luma = 0.299 * Double(bytes[idx]) + 0.587 * Double(bytes[idx + 1]) + 0.114 * Double(bytes[idx + 2])
                    upperSum += luma
                    upperCount += 1
                }
            }

            var lowerMax: Double = 0
            for y in lowerStart..<lowerEnd {
                for x in 0..<width {
                    let idx = (y * width + x) * 4
                    let luma = 0.299 * Double(bytes[idx]) + 0.587 * Double(bytes[idx + 1]) + 0.114 * Double(bytes[idx + 2])
                    if luma > lowerMax { lowerMax = luma }
                }
            }
            return (upperCount > 0 ? upperSum / upperCount : 0.0, lowerMax)
        }.value
    }
}
