import AVFoundation
import Foundation
import os
import XCTest
@testable import DanteSynthesisKit

final class DanteSynthesisKitTests: XCTestCase {

    // MARK: - Capability Registry Policy Tests

    func testIntelMacAlwaysFallsBackToAppleSpeech() {
        let intelMac = HardwareCapabilitySnapshot(
            platform: .macOS,
            architecture: .x86_64,
            osMajor: 15,
            osMinor: 4,
            physicalMemoryBytes: 32 * 1024 * 1024 * 1024
        )
        let decision = SpeechSynthesisCapabilityRegistry.evaluate(hardware: intelMac, isKokoroPackInstalled: true)
        XCTAssertEqual(decision.preferredProvider, .appleSystemSpeech)
        XCTAssertFalse(decision.kokoroEligible)
        XCTAssertNil(decision.routeProfile)
        XCTAssertNotNil(decision.fallbackReason)
    }

    func testAppleSiliconMacOS26SelectsEnV3GPU() {
        let m4Mac = HardwareCapabilitySnapshot(
            platform: .macOS,
            architecture: .arm64,
            osMajor: 26,
            osMinor: 2,
            physicalMemoryBytes: 24 * 1024 * 1024 * 1024
        )
        let decision = SpeechSynthesisCapabilityRegistry.evaluate(hardware: m4Mac, isKokoroPackInstalled: true)
        XCTAssertEqual(decision.preferredProvider, .fluidAudioKokoroV3)
        XCTAssertTrue(decision.kokoroEligible)
        XCTAssertEqual(decision.routeProfile, .enV3GPU)
        XCTAssertNil(decision.fallbackReason)
    }

    func testLowRAMMacWithLargeASRModelUsesCPUBaseRoute() {
        let m18GB = HardwareCapabilitySnapshot(
            platform: .macOS,
            architecture: .arm64,
            osMajor: 15,
            osMinor: 5,
            physicalMemoryBytes: 8 * 1024 * 1024 * 1024,
            activeLocalASRModelBytes: 512 * 1024 * 1024
        )
        let decision = SpeechSynthesisCapabilityRegistry.evaluate(hardware: m18GB, isKokoroPackInstalled: true)
        XCTAssertEqual(decision.preferredProvider, .fluidAudioKokoroV3)
        XCTAssertEqual(decision.routeProfile, .enV3CPUBase)
    }

    func testMacOS26Point4And26Point5FailClosedToAppleSpeechDueToBNNSWindow() {
        for minor in [4, 5] {
            let mac = HardwareCapabilitySnapshot(
                platform: .macOS,
                architecture: .arm64,
                osMajor: 26,
                osMinor: minor,
                physicalMemoryBytes: 16 * 1024 * 1024 * 1024
            )
            let decision = SpeechSynthesisCapabilityRegistry.evaluate(hardware: mac, isKokoroPackInstalled: true)
            XCTAssertEqual(decision.preferredProvider, .appleSystemSpeech)
            XCTAssertFalse(decision.kokoroEligible)
            XCTAssertNil(decision.routeProfile)
            XCTAssertNotNil(decision.fallbackReason)
        }

        // macOS 26.6 resumes .enV3GPU; macOS 27.0 routes to .enV3CPUBase
        let mac266 = HardwareCapabilitySnapshot(
            platform: .macOS,
            architecture: .arm64,
            osMajor: 26,
            osMinor: 6,
            physicalMemoryBytes: 16 * 1024 * 1024 * 1024
        )
        let d266 = SpeechSynthesisCapabilityRegistry.evaluate(hardware: mac266, isKokoroPackInstalled: true)
        XCTAssertTrue(d266.kokoroEligible)
        XCTAssertEqual(d266.routeProfile, .enV3GPU)

        let mac270 = HardwareCapabilitySnapshot(
            platform: .macOS,
            architecture: .arm64,
            osMajor: 27,
            osMinor: 0,
            physicalMemoryBytes: 32 * 1024 * 1024 * 1024
        )
        let d270 = SpeechSynthesisCapabilityRegistry.evaluate(hardware: mac270, isKokoroPackInstalled: true)
        XCTAssertTrue(d270.kokoroEligible)
        XCTAssertEqual(d270.routeProfile, .enV3CPUBase)
    }

    func testIOSSimulatorAndUnallowlistedIOSFailClosedToAppleSpeech() {
        let sim = HardwareCapabilitySnapshot(
            platform: .iOSSimulator,
            architecture: .arm64,
            osMajor: 26,
            osMinor: 0,
            physicalMemoryBytes: 16 * 1024 * 1024 * 1024,
            isPhysicalSoakAllowlisted: true
        )
        let simDecision = SpeechSynthesisCapabilityRegistry.evaluate(hardware: sim, isKokoroPackInstalled: true)
        XCTAssertEqual(simDecision.preferredProvider, .appleSystemSpeech)
        XCTAssertFalse(simDecision.kokoroEligible)

        let unallowlistedPhone = HardwareCapabilitySnapshot(
            platform: .iOS,
            architecture: .arm64,
            osMajor: 26,
            osMinor: 0,
            physicalMemoryBytes: 8 * 1024 * 1024 * 1024,
            isPhysicalSoakAllowlisted: false
        )
        let phoneDecision = SpeechSynthesisCapabilityRegistry.evaluate(hardware: unallowlistedPhone, isKokoroPackInstalled: true)
        XCTAssertEqual(phoneDecision.preferredProvider, .appleSystemSpeech)
        XCTAssertFalse(phoneDecision.kokoroEligible)

        let lowRAMPhone = HardwareCapabilitySnapshot(
            platform: .iOS,
            architecture: .arm64,
            osMajor: 26,
            osMinor: 0,
            physicalMemoryBytes: 4 * 1024 * 1024 * 1024,
            isPhysicalSoakAllowlisted: true
        )
        let lowRAMDecision = SpeechSynthesisCapabilityRegistry.evaluate(hardware: lowRAMPhone, isKokoroPackInstalled: true)
        XCTAssertEqual(lowRAMDecision.preferredProvider, .appleSystemSpeech)
        XCTAssertFalse(lowRAMDecision.kokoroEligible)

        let allowlistedPhone = HardwareCapabilitySnapshot(
            platform: .iOS,
            architecture: .arm64,
            osMajor: 26,
            osMinor: 1,
            physicalMemoryBytes: 8 * 1024 * 1024 * 1024,
            isPhysicalSoakAllowlisted: true
        )
        let allowlistedDecision = SpeechSynthesisCapabilityRegistry.evaluate(hardware: allowlistedPhone, isKokoroPackInstalled: true)
        XCTAssertEqual(allowlistedDecision.preferredProvider, .fluidAudioKokoroV3)
        XCTAssertTrue(allowlistedDecision.kokoroEligible)
        XCTAssertEqual(allowlistedDecision.routeProfile, .enV3CPUBase)
    }

    func testUninstalledPackFallsBackToAppleSpeechWhileEligible() {
        let mac = HardwareCapabilitySnapshot(
            platform: .macOS,
            architecture: .arm64,
            osMajor: 15,
            osMinor: 4,
            physicalMemoryBytes: 16 * 1024 * 1024 * 1024
        )
        let decision = SpeechSynthesisCapabilityRegistry.evaluate(hardware: mac, isKokoroPackInstalled: false)
        XCTAssertEqual(decision.preferredProvider, .appleSystemSpeech)
        XCTAssertTrue(decision.kokoroEligible)
        XCTAssertEqual(decision.routeProfile, .enV3GPU)
        XCTAssertNotNil(decision.fallbackReason)
    }

    // MARK: - Catalog & Voice Validation Tests

    func testBundledCatalogHas28CleanEnglishVoicesAndLicenseText() {
        let catalog = SynthesisModelCatalog.bundled
        XCTAssertEqual(catalog.schemaVersion, 1)
        XCTAssertEqual(catalog.englishVoices.count, 28)
        XCTAssertTrue(catalog.fluidAudioFork.excludedCopyleftTargets.contains("LuxTtsG2pResources"))

        let voices = SpeechVoiceCatalog.kokoroEnglishVoices(from: catalog)
        XCTAssertEqual(voices.count, 28)
        for voice in voices {
            XCTAssertTrue(SpeechVoiceCatalog.isValidKokoroEnglishVoiceID(voice.id))
            XCTAssertTrue(voice.isSyntheticStockVoice)
            XCTAssertTrue(voice.accessibleBadgeLabel.contains("Synthetic"))
        }

        XCTAssertFalse(SpeechVoiceCatalog.isValidKokoroEnglishVoiceID("../evil"))
        XCTAssertFalse(SpeechVoiceCatalog.isValidKokoroEnglishVoiceID("jf_alpha"))
        XCTAssertFalse(SpeechVoiceCatalog.isValidKokoroEnglishVoiceID("custom_clone"))

        let licenseText = SynthesisModelCatalog.bundledLicenseText
        XCTAssertTrue(licenseText.contains("FluidAudio"))
        XCTAssertTrue(licenseText.contains("Apache License, Version 2.0"))
        XCTAssertFalse(licenseText.localizedCaseInsensitiveContains("espeak"))
    }

    func testVoiceJSONToFlatBinaryConversionAndValidation() throws {
        var rows: [String: [Float]] = [:]
        for idx in 1...510 {
            rows[String(idx)] = Array(repeating: Float(idx) * 0.001, count: 256)
        }
        let jsonData = try JSONEncoder().encode(rows)
        let binary = try SynthesisModelCatalog.convertVoiceJSONToFlatBinary(jsonData)
        XCTAssertEqual(binary.count, 522_240)
        XCTAssertTrue(SynthesisModelCatalog.isValidFlatVoiceBinary(binary))

        var corrupted = binary
        let nanBits = Float.nan.bitPattern.littleEndian
        withUnsafeBytes(of: nanBits) { bytes in
            corrupted.replaceSubrange(0..<4, with: bytes)
        }
        XCTAssertFalse(SynthesisModelCatalog.isValidFlatVoiceBinary(corrupted))
    }

    // MARK: - AudioInputGate & Resource Arbiter Tests

    func testAudioInputGateMonotonicGenerationAndMultiTokenHolds() {
        let gate = AudioInputGate()
        XCTAssertTrue(gate.isOpen)
        let g0 = gate.generation

        // Releasing an unknown token while open must not spuriously bump generation
        let unknownRelease = gate.open(token: UUID())
        XCTAssertTrue(unknownRelease.isOpen)
        XCTAssertEqual(unknownRelease.generation, g0)

        let holdA = gate.close()
        XCTAssertFalse(gate.isOpen)
        XCTAssertGreaterThan(holdA.generation, g0)

        let holdB = gate.close()
        XCTAssertFalse(gate.isOpen)
        XCTAssertGreaterThan(holdB.generation, holdA.generation)

        let afterReleaseA = gate.open(token: holdA.token)
        XCTAssertFalse(afterReleaseA.isOpen, "Gate must stay closed until all holds release")

        let afterReleaseB = gate.open(token: holdB.token)
        XCTAssertTrue(afterReleaseB.isOpen)
        XCTAssertGreaterThan(afterReleaseB.generation, holdB.generation)

        let drainHeadphones = AudioInputGate.acousticTailDrainSeconds(
            outputPresentationLatency: 0.02,
            inputPresentationLatency: 0.01,
            isHeadphones: true
        )
        XCTAssertEqual(drainHeadphones, 0.18, accuracy: 0.001)

        let drainBluetooth = AudioInputGate.acousticTailDrainSeconds(
            outputPresentationLatency: 0.02,
            inputPresentationLatency: 0.02,
            isHeadphones: true,
            isBluetooth: true
        )
        XCTAssertGreaterThanOrEqual(drainBluetooth, 0.35)

        let drainSpeaker = AudioInputGate.acousticTailDrainSeconds(
            outputPresentationLatency: 0.05,
            inputPresentationLatency: 0.04,
            isHeadphones: false
        )
        XCTAssertEqual(drainSpeaker, 0.39, accuracy: 0.001)
    }

    func testSpeechResourceArbiterRecordingPreemptsAndWatchdogIsIdempotent() async {
        let arbiter = SpeechResourceArbiter()
        XCTAssertTrue(arbiter.installSystemWatchdogs())
        XCTAssertFalse(arbiter.installSystemWatchdogs(), "Second watchdog installation must be idempotent no-op")

        let preemptedExpectation = expectation(description: "Synthesis preempted")
        preemptedExpectation.assertForOverFulfill = false
        let unloadedExpectation = expectation(description: "Synthesis proactively unloaded")
        unloadedExpectation.assertForOverFulfill = false

        let didFulfillPreempt = OSAllocatedUnfairLock(initialState: false)
        let didFulfillUnload = OSAllocatedUnfairLock(initialState: false)

        let token = arbiter.registerSynthesisHandlers(
            onPreempt: { reason in
                if reason == .recordingStarted,
                   didFulfillPreempt.withLock({ let was = $0; $0 = true; return !was }) {
                    preemptedExpectation.fulfill()
                }
            },
            onProactiveUnload: {
                if didFulfillUnload.withLock({ let was = $0; $0 = true; return !was }) {
                    unloadedExpectation.fulfill()
                }
            }
        )
        defer { arbiter.unregisterSynthesisHandlers(token) }

        let batchLease = arbiter.acquireLease(priority: .batchSynthesis, label: "batch")
        XCTAssertNotNil(batchLease)
        XCTAssertTrue(arbiter.isBatchSynthesisAllowed)

        let recLease = arbiter.acquireLease(priority: .recording, label: "camera-rec")
        XCTAssertNotNil(recLease)
        XCTAssertTrue(arbiter.isRecordingOrLiveASRActive)
        XCTAssertFalse(arbiter.isBatchSynthesisAllowed)

        let blockedAudition = arbiter.acquireLease(priority: .interactiveAudition, label: "blocked")
        XCTAssertNil(blockedAudition)

        await fulfillment(of: [preemptedExpectation, unloadedExpectation], timeout: 2.0)

        if let recLease { arbiter.releaseLease(recLease) }
        if let batchLease { arbiter.releaseLease(batchLease) }
        XCTAssertFalse(arbiter.isRecordingOrLiveASRActive)

        // Memory pressure blocks batch synthesis leases
        arbiter.handleMemoryPressure()
        XCTAssertNil(arbiter.acquireLease(priority: .batchSynthesis, label: "under-pressure"))
        arbiter.clearMemoryPressureFlag()
        let recovered = arbiter.acquireLease(priority: .batchSynthesis, label: "recovered")
        XCTAssertNotNil(recovered)
        if let recovered { arbiter.releaseLease(recovered) }
    }

    // MARK: - Storage Isolation, Fail-Closed Space Check & Atomic Rollback Tests

    func testStorageIsolationFailClosedFreeSpaceAndOfflineClosure() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dante-synth-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let storage = SynthesisStorageController(
            applicationSupportBase: tmp.appendingPathComponent("AppSupport"),
            cachesBase: tmp.appendingPathComponent("Caches")
        )
        try storage.ensureDirectoriesExist()
        XCTAssertTrue(storage.modelsRoot.path.contains("SynthesisModels"))
        XCTAssertFalse(storage.modelsRoot.path.contains("LocalSpeechModels"))
        XCTAssertFalse(storage.isOfflineClosureComplete(routeProfile: .enV3GPU))

        // Fail-closed free space check rejects 0 available bytes
        XCTAssertThrowsError(try storage.checkFreeSpace(requiredBytes: 1024, availableBytes: 0))
        XCTAssertNoThrow(try storage.checkFreeSpace(requiredBytes: 1024, availableBytes: 2048))

        // Populate complete offline closure files (including base/, fast/, decoder/, vocoder-v2-index-v3.json)
        let v3Dir = storage.kokoroV3Directory()
        try FileManager.default.createDirectory(at: v3Dir.appendingPathComponent("base"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: v3Dir.appendingPathComponent("fast"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: v3Dir.appendingPathComponent("decoder"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: v3Dir.appendingPathComponent("voices"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: v3Dir.appendingPathComponent("manifest.json"))
        try Data("{}".utf8).write(to: v3Dir.appendingPathComponent("vocab.json"))
        try Data("{}".utf8).write(to: v3Dir.appendingPathComponent("base-index-v3.json"))
        try Data("{}".utf8).write(to: v3Dir.appendingPathComponent("vocoder-v2-index-v3.json"))
        try Data(count: 16).write(to: v3Dir.appendingPathComponent("voices/af_heart.bin"))
        try Data(count: 8).write(to: v3Dir.appendingPathComponent("base/placeholder"))
        try Data(count: 8).write(to: v3Dir.appendingPathComponent("fast/placeholder"))
        try Data(count: 8).write(to: v3Dir.appendingPathComponent("decoder/placeholder"))

        let g2p = storage.englishG2PDirectory()
        try FileManager.default.createDirectory(at: g2p.appendingPathComponent("G2PEncoder.mlmodelc"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: g2p.appendingPathComponent("G2PDecoder.mlmodelc"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: g2p.appendingPathComponent("g2p_vocab.json"))
        try Data("{}".utf8).write(to: g2p.appendingPathComponent("us_lexicon_cache.json"))

        XCTAssertTrue(storage.isOfflineClosureComplete(routeProfile: .enV3GPU))
        XCTAssertTrue(storage.isOfflineClosureComplete(routeProfile: .enV3CPUBase))

        // Missing vocoder-v2-index-v3.json must fail closure on BOTH routes
        try FileManager.default.removeItem(at: v3Dir.appendingPathComponent("vocoder-v2-index-v3.json"))
        XCTAssertFalse(storage.isOfflineClosureComplete(routeProfile: .enV3GPU))
        XCTAssertFalse(storage.isOfflineClosureComplete(routeProfile: .enV3CPUBase))

        // Clearing generated audio cache must not delete models
        try Data("cached".utf8).write(to: storage.narrationCacheRoot.appendingPathComponent("seg.pcm"))
        try storage.clearGeneratedAudioCache()
        XCTAssertEqual(storage.directorySizeBytes(at: storage.narrationCacheRoot), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: v3Dir.appendingPathComponent("manifest.json").path))

        // Script cascade deletion cleans voiceover, rehearsals, and synthesisQueue
        let scriptID = UUID()
        for root in [storage.voiceoverAssetsRoot, storage.rehearsalsRoot, storage.synthesisQueueRoot] {
            let folder = root.appendingPathComponent(scriptID.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: folder.appendingPathComponent("item.dat"))
        }
        storage.deleteScriptSynthesisArtifacts(scriptID: scriptID)
        for root in [storage.voiceoverAssetsRoot, storage.rehearsalsRoot, storage.synthesisQueueRoot] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(scriptID.uuidString).path))
        }
    }

    @MainActor
    func testSynthesisModelManagerRejectsCorruptedAndEmptyHashesAndRollsBackOnCompileFailure() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dante-mgr-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let storage = SynthesisStorageController(
            applicationSupportBase: tmp.appendingPathComponent("AppSupport"),
            cachesBase: tmp.appendingPathComponent("Caches")
        )
        try storage.ensureDirectoriesExist()

        let dest = storage.modelsRoot.appendingPathComponent("test-pack", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let sentinel = dest.appendingPathComponent("sentinel.txt")
        try Data("working-v1".utf8).write(to: sentinel)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockSynthesisURLProtocol.self]
        let session = URLSession(configuration: config)
        let payload = Data("verified-v2-payload".utf8)
        let payloadHash = SynthesisModelCatalog.sha256Hex(of: payload)
        MockSynthesisURLProtocol.responseData = payload
        MockSynthesisURLProtocol.statusCode = 200

        let manager = SynthesisModelManager(storage: storage, urlSession: session)

        // 1. Empty SHA-256 must fail closed
        let emptyHashEntry = SynthesisPackFileEntry(
            relativePath: "manifest.json",
            remotePath: "manifest.json",
            revision: "rev1",
            sha256: "",
            bytes: Int64(payload.count)
        )
        do {
            try await manager.installFiles(
                packID: "test-pack",
                files: [emptyHashEntry],
                destinationRoot: dest,
                requiredFreeBytes: 1024,
                repository: "PlaybookMediaLLC/test"
            )
            XCTFail("Empty SHA-256 must fail closed")
        } catch {
            XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "working-v1")
        }

        // 2. Post-move compile failure must roll back to working-v1
        let validEntry = SynthesisPackFileEntry(
            relativePath: "manifest.json",
            remotePath: "manifest.json",
            revision: "rev2",
            sha256: payloadHash,
            bytes: Int64(payload.count)
        )
        do {
            try await manager.installFiles(
                packID: "test-pack",
                files: [validEntry],
                destinationRoot: dest,
                requiredFreeBytes: 1024,
                repository: "PlaybookMediaLLC/test",
                postMoveCompile: { _ in
                    throw SpeechSynthesisError.inferenceFailed("Simulated Core ML compile failure")
                }
            )
            XCTFail("Compile failure should throw")
        } catch {
            XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "working-v1")
        }
    }

    @MainActor
    func testPathTraversalRejectedByModelManager() {
        XCTAssertThrowsError(try SynthesisModelManager.validateRelativePath("../escape.json"))
        XCTAssertThrowsError(try SynthesisModelManager.validateRelativePath("/etc/passwd"))
        XCTAssertThrowsError(try SynthesisModelManager.validateRelativePath("foo\\bar"))
        XCTAssertNoThrow(try SynthesisModelManager.validateRelativePath("voices/af_heart.bin"))
    }

    // MARK: - Engine Contract, Whole-Word Lexicon, PCM Normalization & Gate Cancellation Tests

    func testAppleSpeechWholeWordLexiconAndPCMNormalization() throws {
        // Whole-word boundaries: "to" must NOT corrupt "today" or "into"
        let rewritten = AppleSpeechEngine.applyWholeWordLexiconOverrides(
            text: "Go to NVIDIA today into C++ code",
            overrides: ["to": "two", "NVIDIA": "en-vid-ee-uh", "C++": "see plus plus"]
        )
        XCTAssertEqual(rewritten, "Go two en-vid-ee-uh today into see plus plus code")

        // Normalize 48 kHz Int16 stereo -> 24 kHz mono Float32
        let srcFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: false)!
        let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: 960)!
        srcBuf.frameLength = 960
        if let ch0 = srcBuf.int16ChannelData?[0], let ch1 = srcBuf.int16ChannelData?[1] {
            for i in 0..<960 {
                let sample = Int16(sin(Double(i) * 0.1) * 12_000)
                ch0[i] = sample
                ch1[i] = sample
            }
        }
        let normalized = try AppleSpeechEngine.normalizeToCanonicalMonoFloat32(srcBuf, targetSampleRateHz: 24_000)
        XCTAssertFalse(normalized.isEmpty)
        XCTAssertTrue(normalized.allSatisfy(\.isFinite))
    }

    func testSerialAsyncTurnGateCancelsQueuedWaiter() async {
        let gate = SerialAsyncTurnGate()
        let firstStarted = expectation(description: "First turn started")

        let firstTask = Task {
            try await gate.runTurn {
                firstStarted.fulfill()
                try await Task.sleep(for: .milliseconds(250))
            }
        }

        await fulfillment(of: [firstStarted], timeout: 2.0)

        let secondTask = Task {
            try await gate.runTurn {
                XCTFail("Cancelled waiter must never execute turn body")
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        secondTask.cancel()

        do {
            try await secondTask.value
            XCTFail("Expected cancelled error")
        } catch {
            // Expected cancellation
        }
        _ = try? await firstTask.value
    }

    func testFluidAudioEngineFailsClosedOfflineWithoutInstalledPack() async {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dante-offline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let storage = SynthesisStorageController(
            applicationSupportBase: tmp.appendingPathComponent("AppSupport"),
            cachesBase: tmp.appendingPathComponent("Caches")
        )
        let engine = FluidAudioSpeechEngine(storage: storage, routeProfile: .enV3GPU, offlineOnly: true)
        do {
            try await engine.initialize()
            XCTFail("Expected offline initialize without pack to fail")
        } catch let err as SpeechSynthesisError {
            switch err {
            case .modelNotInstalled, .providerUnavailable:
                break
            default:
                XCTFail("Unexpected error: \(err)")
            }
        } catch {
            XCTFail("Unexpected non-SpeechSynthesisError: \(error)")
        }
    }

    func testAppleSpeechEngineRejectsEmptyAndOversizedInput() async {
        let engine = AppleSpeechEngine(renderTimeoutSeconds: 2.0)
        do {
            _ = try await engine.synthesize(SpeechSynthesisRequest(input: .plainText("   \n  ")))
            XCTFail("Expected emptyInput")
        } catch let err as SpeechSynthesisError {
            XCTAssertEqual(err, .emptyInput)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let huge = String(repeating: "a", count: SpeechSynthesisRequest.maxPlainTextCharacters + 1)
        do {
            _ = try await engine.synthesize(SpeechSynthesisRequest(input: .plainText(huge)))
            XCTFail("Expected inputTooLong")
        } catch let err as SpeechSynthesisError {
            if case .inputTooLong = err {
                // expected
            } else {
                XCTFail("Unexpected error: \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testBoundedSynthesisStreamInvokesCancelSynchronouslyOnBreak() async {
        let cancelled = expectation(description: "Bounded stream onCancel invoked")
        let reqID = UUID()
        let stream = BoundedSynthesisStream(
            onCancel: {
                cancelled.fulfill()
            },
            producer: { continuation in
                Task {
                    for idx in 0..<5 {
                        continuation.yield(
                            SpeechSynthesisChunk(
                                requestID: reqID,
                                chunkIndex: idx,
                                pcmSamples: [0.1, 0.2],
                                sampleRateHz: 24_000,
                                timingProvenance: .providerTokenDurations,
                                isFinal: idx == 4
                            )
                        )
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                    continuation.finish()
                }
            }
        )

        var received = 0
        do {
            for try await _ in stream {
                received += 1
                if received == 1 { break }
            }
        } catch {
            XCTFail("Unexpected stream error: \(error)")
        }
        XCTAssertEqual(received, 1)
        await fulfillment(of: [cancelled], timeout: 2.0)
    }

    func testRequestClampsSpeakingRate() {
        let slow = SpeechSynthesisRequest(input: .plainText("hi"), speakingRate: 0.1)
        XCTAssertEqual(slow.speakingRate, SpeechSynthesisRequest.minSpeakingRate)
        let fast = SpeechSynthesisRequest(input: .plainText("hi"), speakingRate: 9.0)
        XCTAssertEqual(fast.speakingRate, SpeechSynthesisRequest.maxSpeakingRate)
    }
}

// MARK: - Deterministic URLProtocol Mock

private final class MockSynthesisURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responseData = Data()
    nonisolated(unsafe) static var statusCode = 200

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: Self.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.responseData)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
