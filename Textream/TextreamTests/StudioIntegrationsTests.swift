//
//  StudioIntegrationsTests.swift
//  TextreamTests
//
//  Unit tests for Phase 5: StudioRemoteProtocol wire encoding/decoding & legacy
//  compatibility, StudioControlBindings key/clicker/foot-pedal mappings, and
//  OBS WebSocket v5 SHA-256 authentication + RecordStateChanged event parsing.
//

import XCTest
@testable import Textream

final class StudioIntegrationsTests: XCTestCase {

    func testStudioRemoteCommandAndStateRoundTripAndLegacyCompatibility() throws {
        let command = StudioRemoteCommand(
            action: .adjustSpeed,
            delta: 0.5,
            label: "Boost"
        )
        let cmdData = try JSONEncoder().encode(command)
        let decodedCmd = try JSONDecoder().decode(StudioRemoteCommand.self, from: cmdData)
        XCTAssertEqual(decodedCmd, command)
        XCTAssertEqual(decodedCmd.action, .adjustSpeed)
        XCTAssertEqual(decodedCmd.delta, 0.5)

        let state = StudioRemoteState(
            highlightedCharCount: 120,
            totalCharCount: 240,
            isActive: true,
            isDone: false,
            isListening: true,
            fontColor: "#ffffff",
            cueColor: "#38bdf8",
            lastSpokenText: "hello world",
            audioLevels: [0.2, 0.5],
            pageIndex: 1,
            pageCount: 4,
            currentWPM: 152,
            paceDeltaSeconds: -2,
            elapsedSeconds: 45,
            retakeCount: 1,
            scriptTitle: "Product Launch",
            scrollSpeed: 3.5,
            preRollRemaining: 3
        )
        let stateData = try JSONEncoder().encode(state)
        let decodedState = try JSONDecoder().decode(StudioRemoteState.self, from: stateData)
        XCTAssertEqual(decodedState, state)
        XCTAssertEqual(decodedState.progress, 0.5, accuracy: 0.001)
        XCTAssertEqual(decodedState.preRollRemaining, 3)

        // Legacy DirectorState JSON (without extended Pro Studio fields) decodes cleanly
        let legacyJSON = """
        {
          "highlightedCharCount": 50,
          "totalCharCount": 100,
          "isActive": true,
          "isDone": false,
          "isListening": true,
          "fontColor": "#ffffff",
          "cueColor": "#ffffff",
          "lastSpokenText": "hello",
          "audioLevels": [0.1]
        }
        """
        let decodedLegacy = try JSONDecoder().decode(StudioRemoteState.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.highlightedCharCount, 50)
        XCTAssertEqual(decodedLegacy.progress, 0.5, accuracy: 0.001)
        XCTAssertNil(decodedLegacy.currentWPM)
        XCTAssertNil(decodedLegacy.scriptTitle)
        XCTAssertNil(decodedLegacy.preRollRemaining)
    }

    func testStudioControlBindingsDefaultClickerAndFootPedalMappingsAndPersistence() {
        let bindings = StudioControlBindings()
        XCTAssertEqual(bindings.action(forKeyCode: 49), .togglePause)    // Space
        XCTAssertEqual(bindings.action(forKeyCode: 123), .rewindSentence) // Left arrow
        XCTAssertEqual(bindings.action(forKeyCode: 121), .nextPage)       // Page Down (clicker)
        XCTAssertEqual(bindings.action(forKeyCode: 116), .previousPage)   // Page Up (clicker)
        XCTAssertEqual(bindings.action(forKeyCode: 105), .togglePause)    // F13 (foot pedal 1)
        XCTAssertEqual(bindings.action(forKeyCode: 107), .rewindSentence) // F14 (foot pedal 2)
        XCTAssertEqual(bindings.action(forKeyCode: 113), .dropMarker)     // F15 (foot pedal 3)
        XCTAssertEqual(bindings.action(forKeyCode: 46), .dropMarker)      // M key
        XCTAssertEqual(bindings.action(forKeyCode: 53), .stop)            // Esc

        // Custom override persists cleanly to UserDefaults
        let suiteName = "StudioIntegrationsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var custom = StudioControlBindings()
        custom.bind(keyCode: 99, to: .dropMarker)
        custom.bind(keyCode: 49, to: nil)
        custom.save(to: defaults)

        let reloaded = StudioControlBindings.load(from: defaults)
        XCTAssertEqual(reloaded.action(forKeyCode: 99), .dropMarker)
        XCTAssertNil(reloaded.action(forKeyCode: 49))
    }

    func testOBSWebSocketV5AuthenticationVectorAndEventParsing() throws {
        // Official OBS WebSocket v5 specification test vector
        let auth = OBSWebSocketProtocol.computeAuthenticationString(
            password: "supersecretpassword",
            salt: "lM1GncleQOaCu9lT1yeUZhFYnqhsLLP1G5lAGo3ixaI=",
            challenge: "+IxH4CnCiqpX1rM9scsNynZzbOe4KhDeYcTNS3PDaeY="
        )
        XCTAssertEqual(auth, "1Ct943GAT+6YQUUX47Ia/ncufilbe6+oD6lY+5kaCu4=")

        // Hello payload parsing (op 0)
        let helloJSON = """
        {
          "op": 0,
          "d": {
            "obsWebSocketVersion": "5.3.0",
            "rpcVersion": 1,
            "authentication": {
              "challenge": "+IxH4CnCiqpX1rM9scsNynZzbOe4KhDeYcTNS3PDaeY=",
              "salt": "lM1GncleQOaCu9lT1yeUZhFYnqhsLLP1G5lAGo3ixaI="
            }
          }
        }
        """
        let hello = OBSWebSocketProtocol.parseHello(from: Data(helloJSON.utf8))
        XCTAssertEqual(hello?.rpcVersion, 1)
        XCTAssertEqual(hello?.challenge, "+IxH4CnCiqpX1rM9scsNynZzbOe4KhDeYcTNS3PDaeY=")
        XCTAssertEqual(hello?.salt, "lM1GncleQOaCu9lT1yeUZhFYnqhsLLP1G5lAGo3ixaI=")

        // Identify payload builder (op 1)
        let identifyData = try XCTUnwrap(
            OBSWebSocketProtocol.makeIdentifyPayload(rpcVersion: 1, authentication: auth)
        )
        let identifyObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: identifyData) as? [String: Any]
        )
        XCTAssertEqual(identifyObj["op"] as? Int, 1)
        let identifyD = try XCTUnwrap(identifyObj["d"] as? [String: Any])
        XCTAssertEqual(identifyD["authentication"] as? String, auth)
        XCTAssertEqual(identifyD["eventSubscriptions"] as? Int, 64)

        // RecordStateChanged events (op 5)
        let startedEvent = """
        {
          "op": 5,
          "d": {
            "eventType": "RecordStateChanged",
            "eventData": {
              "outputActive": true,
              "outputState": "OBS_WEBSOCKET_OUTPUT_STARTED"
            }
          }
        }
        """
        XCTAssertEqual(
            OBSWebSocketProtocol.parseRecordStateEvent(from: Data(startedEvent.utf8)),
            .started
        )

        let stoppedEvent = """
        {
          "op": 5,
          "d": {
            "eventType": "RecordStateChanged",
            "eventData": {
              "outputActive": false,
              "outputState": "OBS_WEBSOCKET_OUTPUT_STOPPED"
            }
          }
        }
        """
        XCTAssertEqual(
            OBSWebSocketProtocol.parseRecordStateEvent(from: Data(stoppedEvent.utf8)),
            .stopped
        )

        let unrelatedEvent = """
        {
          "op": 5,
          "d": {
            "eventType": "CurrentProgramSceneChanged",
            "eventData": { "sceneName": "Camera A" }
          }
        }
        """
        XCTAssertNil(OBSWebSocketProtocol.parseRecordStateEvent(from: Data(unrelatedEvent.utf8)))
    }

    // MARK: - Pillar 06 (#101a) Audio Isolation, OBS Inputs & Director PIN-Tier Security Tests

    func testOBSDesktopAudioCaptureDetectionAndThreeStateRecording() throws {
        XCTAssertEqual(OBSWebSocketProtocol.outputsAndInputsEventSubscription, 72)

        let identify = try XCTUnwrap(
            OBSWebSocketProtocol.makeIdentifyPayload(
                rpcVersion: 1,
                authentication: nil,
                eventSubscriptions: OBSWebSocketProtocol.outputsAndInputsEventSubscription
            )
        )
        let identifyObj = try XCTUnwrap(JSONSerialization.jsonObject(with: identify) as? [String: Any])
        let d = try XCTUnwrap(identifyObj["d"] as? [String: Any])
        XCTAssertEqual(d["eventSubscriptions"] as? Int, 72)

        let inputListJSON = """
        {
          "op": 7,
          "d": {
            "requestType": "GetInputList",
            "requestId": "dante-get-inputs",
            "responseData": {
              "inputs": [
                {"inputName": "Mac Audio", "inputKind": "sck_audio_capture", "inputMuted": false},
                {"inputName": "USB Mic", "inputKind": "coreaudio_input_capture", "inputMuted": false}
              ]
            }
          }
        }
        """
        let inputs = try XCTUnwrap(OBSWebSocketProtocol.parseGetInputListResponse(from: Data(inputListJSON.utf8)))
        XCTAssertEqual(inputs.count, 2)
        XCTAssertTrue(inputs[0].isUnmutedDesktopAudioCapture)
        XCTAssertFalse(inputs[1].isUnmutedDesktopAudioCapture)

        XCTAssertFalse(OBSRecordingState.idle.isLiveOrUnknown)
        XCTAssertTrue(OBSRecordingState.active(recording: true, streaming: false).isLiveOrUnknown)
        XCTAssertTrue(OBSRecordingState.unknownDisconnected.isLiveOrUnknown)
    }

    func testStudioProducerCueSanitizerBlocksInjectionOversizeAndBidiOverrides() {
        XCTAssertEqual(StudioProducerCueSanitizer.sanitize("Slow down slightly"), "Slow down slightly")
        XCTAssertEqual(
            StudioProducerCueSanitizer.sanitize("Look <break time=\"5s\"/> at [pause 3s] camera"),
            "Look at camera"
        )
        // Strip bidi override characters (U+202E RLO) and control characters
        let bidiPayload = "Smile \u{202E}now\u{202C}\u{0007}"
        XCTAssertEqual(StudioProducerCueSanitizer.sanitize(bidiPayload), "Smile now")
        // Reject payload > 200 UTF-8 bytes
        let oversized = String(repeating: "a", count: 201)
        XCTAssertNil(StudioProducerCueSanitizer.sanitize(oversized))
        // Empty after stripping tags returns nil
        XCTAssertNil(StudioProducerCueSanitizer.sanitize("<speak>[pause 2s]</speak>"))
    }

    func testDirectorServerEnforcesPINTierAuthRateLimitAndLockoutRotation() {
        let server = DirectorServer()
        XCTAssertTrue(DirectorServer.constantTimeEquals("123456", "123456"))
        XCTAssertFalse(DirectorServer.constantTimeEquals("123456", "123457"))
        XCTAssertFalse(DirectorServer.constantTimeEquals("", ""))

        let connToken = NSObject()
        let connID = ObjectIdentifier(connToken)
        let t0 = Date(timeIntervalSince1970: 1_000)

        // Default OFF opt-in rejects even pairingPIN
        XCTAssertNil(server.evaluateProducerCueRequest(
            tier: .pairingPIN,
            rawText: "Pause for applause",
            optInEnabled: false,
            connectionID: connID,
            now: t0
        ))

        // Browser HTML token tier can NEVER trigger spoken cues even when opted in
        XCTAssertNil(server.evaluateProducerCueRequest(
            tier: .browserToken,
            rawText: "Pause for applause",
            optInEnabled: true,
            connectionID: connID,
            now: t0
        ))

        // Pairing PIN tier succeeds and enforces 1 cue / 5 s rate limit
        XCTAssertEqual(
            server.evaluateProducerCueRequest(
                tier: .pairingPIN,
                rawText: "Pause for applause",
                optInEnabled: true,
                connectionID: connID,
                now: t0
            ),
            "Pause for applause"
        )
        XCTAssertNil(server.evaluateProducerCueRequest(
            tier: .pairingPIN,
            rawText: "Second cue too fast",
            optInEnabled: true,
            connectionID: connID,
            now: t0.addingTimeInterval(2.0)
        ))
        XCTAssertEqual(
            server.evaluateProducerCueRequest(
                tier: .pairingPIN,
                rawText: "Allowed after 5 seconds",
                optInEnabled: true,
                connectionID: connID,
                now: t0.addingTimeInterval(5.1)
            ),
            "Allowed after 5 seconds"
        )

        // 5 failed auth attempts trigger automatic pairing PIN rotation
        for attempt in 1...4 {
            XCTAssertFalse(server.recordFailedAuthAttemptAndCheckRotation(), "Attempt \(attempt) should not rotate yet")
        }
        XCTAssertTrue(server.recordFailedAuthAttemptAndCheckRotation(), "5th failed attempt must rotate pairing PIN")
        XCTAssertEqual(server.pairingCode.count, 6)
    }

    func testAudioRoutePolicyFailClosedRulesAcrossMacOSAndIOS() {
        let defaultWired = OutputRouteDescriptor(
            identifier: "built-in-hp",
            name: "External Headphones",
            portKind: .wiredHeadphones,
            isDefaultSystemOutput: true,
            isJackConnected: true
        )
        let secondaryWired = OutputRouteDescriptor(
            identifier: "usb-dac-hp",
            name: "Studio Headphones",
            portKind: .wiredHeadphones,
            isDefaultSystemOutput: false,
            isJackConnected: true
        )
        let blackHole = OutputRouteDescriptor(
            identifier: "bh2",
            name: "BlackHole 2ch",
            portKind: .wiredHeadphones,
            isDefaultSystemOutput: false,
            isJackConnected: true
        )
        let bluetooth = OutputRouteDescriptor(
            identifier: "airpods",
            name: "AirPods Pro",
            portKind: .bluetoothA2DP,
            isDefaultSystemOutput: false,
            isJackConnected: true
        )

        // macOS default system output is rejected even if wired headphones
        XCTAssertFalse(AudioRoutePolicy.evaluateLivePrivateCueRoute(
            route: defaultWired,
            isMacOS: true,
            livePrivateCuesOptIn: true,
            screenCaptureDisclosureAccepted: true,
            usbLoopbackVerified: true
        ).isAllowed)

        // macOS secondary wired headphone passes only with opt-in + disclosure + clean OBS
        XCTAssertTrue(AudioRoutePolicy.evaluateLivePrivateCueRoute(
            route: secondaryWired,
            isMacOS: true,
            livePrivateCuesOptIn: true,
            screenCaptureDisclosureAccepted: true,
            usbLoopbackVerified: false
        ).isAllowed)

        // OBS unmuted desktop audio or unexpected disconnect blocks macOS live cues
        XCTAssertFalse(AudioRoutePolicy.evaluateLivePrivateCueRoute(
            route: secondaryWired,
            isMacOS: true,
            livePrivateCuesOptIn: true,
            screenCaptureDisclosureAccepted: true,
            usbLoopbackVerified: false,
            obsRecordingState: .active(recording: true, streaming: false),
            obsHasUnmutedDesktopAudioCapture: true
        ).isAllowed)
        XCTAssertFalse(AudioRoutePolicy.evaluateLivePrivateCueRoute(
            route: secondaryWired,
            isMacOS: true,
            livePrivateCuesOptIn: true,
            screenCaptureDisclosureAccepted: true,
            usbLoopbackVerified: false,
            obsRecordingState: .unknownDisconnected
        ).isAllowed)

        // Virtual loopback drivers and Bluetooth are always rejected
        XCTAssertFalse(AudioRoutePolicy.evaluateLivePrivateCueRoute(
            route: blackHole,
            isMacOS: true,
            livePrivateCuesOptIn: true,
            screenCaptureDisclosureAccepted: true,
            usbLoopbackVerified: true
        ).isAllowed)
        XCTAssertFalse(AudioRoutePolicy.evaluateLivePrivateCueRoute(
            route: bluetooth,
            isMacOS: false,
            livePrivateCuesOptIn: true,
            screenCaptureDisclosureAccepted: true,
            usbLoopbackVerified: true
        ).isAllowed)

        // iOS wired headphones allowed when opted in
        XCTAssertTrue(AudioRoutePolicy.evaluateLivePrivateCueRoute(
            route: defaultWired,
            isMacOS: false,
            livePrivateCuesOptIn: true,
            screenCaptureDisclosureAccepted: false,
            usbLoopbackVerified: false
        ).isAllowed)
    }

    func testDeepLinkValidatorStrictlyAllowsOnlyVisualReadAndBansTTSRoutes() {
        XCTAssertEqual(
            TextreamService.allowedVisualReadText(from: URL(string: "dante://read?text=Hello%20World")!),
            "Hello World"
        )
        XCTAssertNil(TextreamService.allowedVisualReadText(from: URL(string: "dante://speak?text=Inject")!))
        XCTAssertNil(TextreamService.allowedVisualReadText(from: URL(string: "dante://cue?text=Inject")!))
        XCTAssertNil(TextreamService.allowedVisualReadText(from: URL(string: "dante://speak/read?text=Bypass")!))
        XCTAssertNil(TextreamService.allowedVisualReadText(from: URL(string: "dante://read/speak?text=Bypass")!))
        XCTAssertNil(TextreamService.allowedVisualReadText(from: URL(string: "https://read?text=WrongScheme")!))
    }

    func testDirectorServerPINLockoutCooldownAndZeroWidthSanitization() {
        // Zero-width format characters (U+200B, U+FEFF) must be stripped so invisible cues cannot consume rate limit
        XCTAssertNil(StudioProducerCueSanitizer.sanitize("\u{200B}\u{FEFF}\u{2060}"))
        XCTAssertEqual(StudioProducerCueSanitizer.sanitize("Slow\u{200B} down"), "Slow down")

        let server = DirectorServer()
        let t0 = Date(timeIntervalSince1970: 5_000)
        XCTAssertFalse(server.isPINLockedOut(at: t0))
        for _ in 1...4 {
            XCTAssertFalse(server.recordFailedAuthAttemptAndCheckRotation(now: t0))
        }
        XCTAssertTrue(server.recordFailedAuthAttemptAndCheckRotation(now: t0))
        XCTAssertTrue(server.isPINLockedOut(at: t0.addingTimeInterval(10)))
        XCTAssertFalse(server.isPINLockedOut(at: t0.addingTimeInterval(31)))
    }

    @MainActor
    func testAudioRoutingCoordinatorGateHoldEmergencyHaltAndCueVisualFallback() {
        let coordinator = AudioRoutingCoordinator()
        XCTAssertTrue(coordinator.isMicCaptureAllowed)

        var haltReasons: [String] = []
        let token = coordinator.registerEmergencyHaltHandler { reason in
            haltReasons.append(reason)
        }
        defer { coordinator.unregisterEmergencyHaltHandler(token) }

        _ = coordinator.beginSynthesisPlayback()
        XCTAssertFalse(coordinator.isMicCaptureAllowed)

        coordinator.handleAppSceneInactiveOrBackgrounded()
        XCTAssertFalse(haltReasons.isEmpty)
        XCTAssertTrue(coordinator.isMicCaptureAllowed)

        // With live cues disabled by default, RecordingCueScheduler falls back to visual banner
        let scheduler = RecordingCueScheduler(routingCoordinator: coordinator)
        var visualFallback: String?
        scheduler.onVisualCueFallback = { visualFallback = $0 }
        scheduler.enqueueProducerCue("Slow down slightly")
        XCTAssertEqual(visualFallback, "Slow down slightly")
        XCTAssertFalse(scheduler.isPlayingCue)
    }

    func testOBSWebSocketDynamicInputAndStatusParsers() throws {
        let recResp = """
        {"op":7,"d":{"requestType":"GetRecordStatus","requestId":"r1","responseData":{"outputActive":true}}}
        """
        XCTAssertEqual(OBSWebSocketProtocol.parseGetRecordStatusResponse(from: Data(recResp.utf8)), true)

        let streamResp = """
        {"op":7,"d":{"requestType":"GetStreamStatus","requestId":"s1","responseData":{"outputActive":false}}}
        """
        XCTAssertEqual(OBSWebSocketProtocol.parseGetStreamStatusResponse(from: Data(streamResp.utf8)), false)

        let createdEvt = """
        {"op":5,"d":{"eventType":"InputCreated","eventData":{"inputName":"Desktop","inputKind":"sck_audio_capture"}}}
        """
        let created = try XCTUnwrap(OBSWebSocketProtocol.parseInputCreatedEvent(from: Data(createdEvt.utf8)))
        XCTAssertTrue(created.isUnmutedDesktopAudioCapture)

        let removedEvt = """
        {"op":5,"d":{"eventType":"InputRemoved","eventData":{"inputName":"Desktop"}}}
        """
        XCTAssertEqual(OBSWebSocketProtocol.parseInputRemovedEvent(from: Data(removedEvt.utf8)), "Desktop")

        let renamedEvt = """
        {"op":5,"d":{"eventType":"InputNameChanged","eventData":{"oldInputName":"Desktop","inputName":"ScreenAudio"}}}
        """
        let renamed = try XCTUnwrap(OBSWebSocketProtocol.parseInputNameChangedEvent(from: Data(renamedEvt.utf8)))
        XCTAssertEqual(renamed.oldName, "Desktop")
        XCTAssertEqual(renamed.newName, "ScreenAudio")
    }

    @MainActor
    func testOBSWebSocketStartingThenStartedFiresOnRecordingStartedOnce() {
        let client = OBSWebSocketClient()
        var startedCount = 0
        var stoppedCount = 0
        client.onRecordingStarted = { _ in startedCount += 1 }
        client.onRecordingStopped = { _ in stoppedCount += 1 }

        // OBS v5 emits STARTING immediately before STARTED
        client.applyRecordStateEvent(.starting)
        XCTAssertTrue(client.isOBSRecording)
        XCTAssertEqual(startedCount, 0)

        client.applyRecordStateEvent(.started)
        XCTAssertTrue(client.isOBSRecording)
        XCTAssertEqual(startedCount, 1)

        // Duplicate started/resumed events do not double-fire
        client.applyRecordStateEvent(.resumed)
        XCTAssertEqual(startedCount, 1)

        client.applyRecordStateEvent(.stopped)
        XCTAssertFalse(client.isOBSRecording)
        XCTAssertEqual(stoppedCount, 1)

        // A subsequent recording cycle fires again cleanly
        client.applyRecordStateEvent(.starting)
        client.applyRecordStateEvent(.started)
        XCTAssertEqual(startedCount, 2)
        client.disconnect()
    }

    func testOBSWebSocketProtocolRequestsResponsesSanitizationAndFrameCap() throws {
        // op: 6 request builder
        let reqData = try XCTUnwrap(
            OBSWebSocketProtocol.makeRequestPayload(requestType: .startRecord, requestId: "req-1")
        )
        let reqObj = try XCTUnwrap(JSONSerialization.jsonObject(with: reqData) as? [String: Any])
        XCTAssertEqual(reqObj["op"] as? Int, 6)
        let reqD = try XCTUnwrap(reqObj["d"] as? [String: Any])
        XCTAssertEqual(reqD["requestType"] as? String, "StartRecord")
        XCTAssertEqual(reqD["requestId"] as? String, "req-1")

        // op: 7 RequestResponse parsing (StopRecord with POSIX path)
        let stopRespJSON = """
        {
          "op": 7,
          "d": {
            "requestType": "StopRecord",
            "requestId": "req-2",
            "requestStatus": { "result": true, "code": 100 },
            "responseData": {
              "outputPath": "/Users/creator/Movies/2026-11-30 12-00-00.mkv"
            }
          }
        }
        """
        let stopResp = try XCTUnwrap(OBSWebSocketProtocol.parseRequestResponse(from: Data(stopRespJSON.utf8)))
        XCTAssertTrue(stopResp.result)
        XCTAssertEqual(stopResp.statusCode, OBSRequestResponse.statusOK)
        XCTAssertEqual(stopResp.outputFilename, "2026-11-30 12-00-00.mkv")

        // GetRecordStatus op: 7 (including extreme outputDuration overflow DoS guard)
        let statusRespJSON = """
        {
          "op": 7,
          "d": {
            "requestType": "GetRecordStatus",
            "requestId": "req-3",
            "requestStatus": { "result": true, "code": 100 },
            "responseData": {
              "outputActive": true,
              "outputPaused": false,
              "outputDuration": 4521.4
            }
          }
        }
        """
        let statusResp = try XCTUnwrap(OBSWebSocketProtocol.parseRequestResponse(from: Data(statusRespJSON.utf8)))
        XCTAssertEqual(statusResp.outputActive, true)
        XCTAssertEqual(statusResp.outputPaused, false)
        XCTAssertEqual(statusResp.outputDurationMs, 4521)

        let hugeDurationJSON = """
        {
          "op": 7,
          "d": {
            "requestType": "GetRecordStatus",
            "requestId": "req-huge",
            "requestStatus": { "result": true, "code": 100 },
            "responseData": {
              "outputActive": true,
              "outputPaused": false,
              "outputDuration": 1e30
            }
          }
        }
        """
        let hugeDurationResp = try XCTUnwrap(OBSWebSocketProtocol.parseRequestResponse(from: Data(hugeDurationJSON.utf8)))
        XCTAssertNil(hugeDurationResp.outputDurationMs, "Extreme outputDuration must not trap Double->Int")

        // Windows backslash path & bidi/control sanitization
        XCTAssertEqual(
            OBSWebSocketProtocol.sanitizeOutputFilename("C:\\Users\\studio\\Videos\\take\u{202E}_01.mp4\u{0007}"),
            "take_01.mp4"
        )
        XCTAssertNil(OBSWebSocketProtocol.sanitizeOutputFilename(".."))
        XCTAssertNil(OBSWebSocketProtocol.sanitizeOutputFilename("C:\\Users\\studio\\"))
        XCTAssertNil(OBSWebSocketProtocol.sanitizeOutputFilename("   "))

        // Reject CFBoolean false masquerading as op: 0
        XCTAssertNil(OBSWebSocketProtocol.parseOpcode(from: Data("{\"op\": false, \"d\": {}}".utf8)))

        // Reject oversized frames (> 64 KiB)
        let huge = Data(repeating: 0x20, count: OBSWebSocketProtocol.maxIncomingFrameBytes + 1)
        XCTAssertNil(OBSWebSocketProtocol.parseOpcode(from: huge))

        // Close codes
        XCTAssertEqual(OBSWebSocketCloseCode(rawValue: 4009), .authenticationFailed)
        XCTAssertEqual(OBSWebSocketCloseCode(rawValue: 4010), .unsupportedRpcVersion)
        XCTAssertEqual(OBSWebSocketCloseCode(rawValue: 4011), .sessionInvalidated)
    }

    @MainActor
    func testOBSWebSocketClientLifecycleConcurrencyAndErrorHandling() async throws {
        // IPv6 & injection URL checks
        XCTAssertEqual(
            OBSWebSocketClient.makeWebSocketURL(host: "[::1]", port: 4455)?.absoluteString,
            "ws://[::1]:4455"
        )
        XCTAssertEqual(
            OBSWebSocketClient.makeWebSocketURL(host: "::1", port: 4455)?.absoluteString,
            "ws://[::1]:4455"
        )
        XCTAssertNil(OBSWebSocketClient.makeWebSocketURL(host: "user@127.0.0.1", port: 4455))
        XCTAssertNil(OBSWebSocketClient.makeWebSocketURL(host: "127.0.0.1:4455", port: 4455))
        XCTAssertNil(OBSWebSocketClient.makeWebSocketURL(host: "::1::2", port: 4455))
        XCTAssertNil(OBSWebSocketClient.makeWebSocketURL(host: "127.0.0.1%2F", port: 4455))

        let transport = MockOBSTransport()
        var now: TimeInterval = 100.0
        let client = OBSWebSocketClient(
            transportFactory: { _ in transport },
            clock: { now },
            sleep: { duration in try await Task.sleep(for: duration) },
            defaultStartTimeout: .milliseconds(500),
            defaultStopTimeout: .milliseconds(500)
        )

        var startedTimestamps: [TimeInterval] = []
        var stoppedFilenames: [String?] = []
        client.onRecordingStarted = { startedTimestamps.append($0) }
        client.onRecordingStopped = { stoppedFilenames.append($0) }

        client.connect(host: "127.0.0.1", port: 4455, password: "secret-password")
        XCTAssertEqual(client.state, .connecting)

        // Pre-Hello op: 2 (Identified) and op: 5 (Event) must be ignored!
        transport.enqueueString("""
        {"op":2,"d":{"negotiatedRpcVersion":1}}
        """)
        transport.enqueueString("""
        {"op":5,"d":{"eventType":"RecordStateChanged","eventData":{"outputActive":true,"outputState":"OBS_WEBSOCKET_OUTPUT_STARTED"}}}
        """)
        await yieldMainActor(cycles: 5)
        XCTAssertEqual(client.state, .connecting, "op:2 before op:0 Hello must not authenticate")
        XCTAssertTrue(startedTimestamps.isEmpty)

        // Send Hello (op: 0) -> client sends Identify (op: 1)
        transport.enqueueString("""
        {"op":0,"d":{"obsWebSocketVersion":"5.3.0","rpcVersion":1}}
        """)
        await waitUntil { transport.sentMessages.count >= 1 }
        XCTAssertEqual(transport.sentMessages.count, 1)
        XCTAssertTrue(transport.sentMessages[0].contains("\"op\":1"))

        // Send Identified (op: 2) -> client becomes connected and spawns non-blocking GetRecordStatus
        transport.enqueueString("""
        {"op":2,"d":{"negotiatedRpcVersion":1}}
        """)
        await waitUntil { client.state == .connected("127.0.0.1") && transport.sentMessages.count >= 2 }
        XCTAssertEqual(client.state, .connected("127.0.0.1"))
        XCTAssertEqual(transport.sentMessages.count, 2)
        let getStatusReqId = extractRequestID(from: transport.sentMessages[1])
        XCTAssertNotNil(getStatusReqId)

        // Race guard: op: 5 STARTED arrives BEFORE GetRecordStatus response returns outputActive=false
        now = 125.0
        transport.enqueueString("""
        {"op":5,"d":{"eventType":"RecordStateChanged","eventData":{"outputActive":true,"outputState":"OBS_WEBSOCKET_OUTPUT_STARTED"}}}
        """)
        await waitUntil { client.isOBSRecording && startedTimestamps == [125.0] }
        XCTAssertTrue(client.isOBSRecording)
        XCTAssertEqual(startedTimestamps, [125.0])

        transport.enqueueString("""
        {"op":7,"d":{"requestType":"GetRecordStatus","requestId":"\(getStatusReqId!)","requestStatus":{"result":true,"code":100},"responseData":{"outputActive":false,"outputPaused":false}}}
        """)
        await yieldMainActor(cycles: 5)
        XCTAssertTrue(client.isOBSRecording, "Stale GetRecordStatus must not clobber newer op: 5 state")

        // StopRecord request returns op: 7 with sanitized basename
        let stopTask = Task { @MainActor in
            try await client.stopRecord()
        }
        await waitUntil { transport.sentMessages.contains(where: { $0.contains("\"StopRecord\"") }) }
        let stopMessage = try XCTUnwrap(transport.sentMessages.last(where: { $0.contains("\"StopRecord\"") }))
        let stopReqId = try XCTUnwrap(extractRequestID(from: stopMessage))
        transport.enqueueString("""
        {"op":7,"d":{"requestType":"StopRecord","requestId":"\(stopReqId)","requestStatus":{"result":true,"code":100},"responseData":{"outputPath":"/Users/test/Movies/final_take.mkv"}}}
        """)
        let stopResp = try await stopTask.value
        XCTAssertEqual(stopResp.outputFilename, "final_take.mkv")

        // Auth failure close code 4009 maps cleanly
        let authTransport = MockOBSTransport()
        authTransport.closeCodeRawValue = OBSWebSocketCloseCode.authenticationFailed.rawValue
        let authClient = OBSWebSocketClient(transportFactory: { _ in authTransport })
        authClient.connect(host: "127.0.0.1", port: 4455, password: "wrong")
        authTransport.failNextReceive(URLError(.networkConnectionLost))
        await waitUntil { authClient.state == .error("Authentication failed") }
        XCTAssertEqual(authClient.state, .error("Authentication failed"))

        client.disconnect()
        authClient.disconnect()
    }

    @MainActor
    func testOBSSyncCoordinatorCompleteStateMatrix() async throws {
        let transport = MockOBSTransport()
        var now: TimeInterval = 500.0
        let client = OBSWebSocketClient(
            transportFactory: { _ in transport },
            clock: { now },
            sleep: { duration in try await Task.sleep(for: duration) },
            defaultStartTimeout: .milliseconds(400),
            defaultStopTimeout: .milliseconds(400)
        )

        var settingsSnapshot = OBSSyncCoordinator.SettingsSnapshot(
            obsWebSocketEnabled: true,
            obsTriggerRecordingOnStart: true,
            obsStopRecordingOnStop: true,
            obsAutoStartTeleprompter: true,
            obsAutoStopTeleprompter: true
        )
        var canAutoStart = true
        var prompterActive = false
        var launchedCount = 0
        var lastLaunchedAwaiting: Bool?
        var releasedEvents: [(TimeInterval?, Bool, String?)] = []
        var anchoredTimestamps: [TimeInterval] = []
        var dismissedFilenames: [String?] = []
        var attachedFiles: [(String, UUID)] = []

        let coordinator = OBSSyncCoordinator(
            obsClient: client,
            settings: { settingsSnapshot },
            canAutoStartPrompter: { canAutoStart },
            isPrompterActive: { prompterActive },
            launchPrompter: { _, _, awaiting in
                launchedCount += 1
                lastLaunchedAwaiting = awaiting
                prompterActive = true
                return true
            },
            anchorAndResumeActivePrompter: { ts in
                anchoredTimestamps.append(ts)
            },
            releasePrompter: { ts, anchored, warning in
                releasedEvents.append((ts, anchored, warning))
            },
            dismissPrompter: { filename in
                prompterActive = false
                dismissedFilenames.append(filename)
            },
            attachOBSOutputFilename: { filename, id in
                attachedFiles.append((filename, id))
            },
            recordPendingOBSOutputFilename: { _ in },
            clock: { now },
            sleep: { duration in try await Task.sleep(for: duration) },
            startTimeout: .milliseconds(120),
            startingExtendedTimeout: .milliseconds(240),
            cancelGraceDuration: .milliseconds(120),
            stopTimeout: .milliseconds(240)
        )

        client.onRecordingStarting = { coordinator.handleOBSRecordingStarting() }
        client.onRecordingStarted = { coordinator.handleOBSRecordingStarted(at: $0) }
        client.onRecordingStopped = { coordinator.handleOBSRecordingStopped(outputFilename: $0) }
        client.onConnectionStateChanged = { coordinator.handleOBSConnectionStateChanged($0) }

        // Complete handshake to reach .connected
        client.connect(host: "127.0.0.1", port: 4455, password: "")
        transport.enqueueString("{\"op\":0,\"d\":{\"rpcVersion\":1}}")
        await yieldMainActor(cycles: 5)
        transport.enqueueString("{\"op\":2,\"d\":{\"negotiatedRpcVersion\":1}}")
        await yieldMainActor(cycles: 6)
        if let statusMessage = transport.sentMessages.last(where: { $0.contains("\"GetRecordStatus\"") }),
           let statusReqId = extractRequestID(from: statusMessage) {
            transport.enqueueString("{\"op\":7,\"d\":{\"requestType\":\"GetRecordStatus\",\"requestId\":\"\(statusReqId)\",\"requestStatus\":{\"result\":true,\"code\":100},\"responseData\":{\"outputActive\":false,\"outputPaused\":false}}}")
        }
        await yieldMainActor(cycles: 5)
        XCTAssertTrue(client.state.isConnected)

        // 1. Happy path: Dante Start -> StartRecord -> OUTPUT_STARTING extends window -> OUTPUT_STARTED -> anchor
        coordinator.beginPrompterLaunch()
        XCTAssertEqual(launchedCount, 1)
        XCTAssertEqual(lastLaunchedAwaiting, true)
        await yieldMainActor(cycles: 4)
        let startMessage = try XCTUnwrap(transport.sentMessages.last(where: { $0.contains("\"StartRecord\"") }))
        let startReqId = try XCTUnwrap(extractRequestID(from: startMessage))

        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":false,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STARTING\"}}}")
        await yieldMainActor(cycles: 4)
        if case .awaitingOBSStart = coordinator.state {} else {
            XCTFail("Expected .awaitingOBSStart after OUTPUT_STARTING, got \(coordinator.state)")
        }

        now = 501.25
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":true,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STARTED\"}}}")
        transport.enqueueString("{\"op\":7,\"d\":{\"requestType\":\"StartRecord\",\"requestId\":\"\(startReqId)\",\"requestStatus\":{\"result\":true,\"code\":100}}}")
        await yieldMainActor(cycles: 8)
        XCTAssertEqual(launchedCount, 1, "Confirmed StartRecord must suppress obsAutoStartTeleprompter echo")
        XCTAssertEqual(releasedEvents.last?.0, 501.25)
        XCTAssertEqual(releasedEvents.last?.1, true)
        XCTAssertEqual(coordinator.state, .syncedRecording(initiatedByDante: true, obsStartedAt: 501.25))

        // 2. Dismiss prompter -> StopRecord -> attaches outputFilename to persisted takeID
        let take1ID = UUID()
        prompterActive = false
        coordinator.handlePrompterDismissed(persistedTakeID: take1ID)
        await yieldMainActor(cycles: 4)
        let stopReqId = try XCTUnwrap(extractRequestID(from: transport.sentMessages.last ?? ""))
        XCTAssertTrue(transport.sentMessages.last?.contains("\"StopRecord\"") == true)

        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":false,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STOPPED\",\"outputPath\":\"/Movies/take1.mkv\"}}}")
        transport.enqueueString("{\"op\":7,\"d\":{\"requestType\":\"StopRecord\",\"requestId\":\"\(stopReqId)\",\"requestStatus\":{\"result\":true,\"code\":100},\"responseData\":{\"outputPath\":\"/Movies/take1.mkv\"}}}")
        await yieldMainActor(cycles: 8)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(attachedFiles.contains(where: { $0.0 == "take1.mkv" && $0.1 == take1ID }))

        // 3. Esc during arming -> .cancellingOBSStart -> late OUTPUT_STARTED triggers StopRecord (tracked via .awaitingOBSStop) and never re-opens prompter
        let launchesBeforeCancel = launchedCount
        coordinator.beginPrompterLaunch()
        XCTAssertEqual(launchedCount, launchesBeforeCancel + 1)
        prompterActive = false
        coordinator.handlePrompterDismissed(persistedTakeID: nil)
        if case .cancellingOBSStart = coordinator.state {
            // expected
        } else {
            XCTFail("Expected .cancellingOBSStart, got \(coordinator.state)")
        }
        let sentCountBeforeLateStart = transport.sentMessages.count
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":true,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STARTED\"}}}")
        await yieldMainActor(cycles: 8)
        XCTAssertEqual(launchedCount, launchesBeforeCancel + 1, "Late OUTPUT_STARTED after Esc must never re-open prompter")
        if case .awaitingOBSStop = coordinator.state {
            // expected until OUTPUT_STOPPED arrives
        } else {
            XCTFail("Expected .awaitingOBSStop while cancelling late start, got \(coordinator.state)")
        }
        XCTAssertTrue(transport.sentMessages.dropFirst(sentCountBeforeLateStart).contains(where: { $0.contains("\"StopRecord\"") }))

        // Clear OBS recording state -> returns cleanly to .idle
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":false,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STOPPED\"}}}")
        await yieldMainActor(cycles: 6)
        XCTAssertEqual(coordinator.state, .idle)

        // 4. Rapid retake (.awaitingOBSStopThenStart): dismiss Take 2, immediately Start Take 3 before Take 2 stops -> Take 2 file attaches & Take 3 starts cleanly
        coordinator.beginPrompterLaunch()
        await yieldMainActor(cycles: 4)
        now = 600.0
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":true,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STARTED\"}}}")
        await yieldMainActor(cycles: 6)
        let take2ID = UUID()
        prompterActive = false
        coordinator.handlePrompterDismissed(persistedTakeID: take2ID)
        await yieldMainActor(cycles: 4)
        // Immediately press Start while OBS is still flushing Take 2
        coordinator.beginPrompterLaunch()
        if case .awaitingOBSStopThenStart(let prevID, _, _) = coordinator.state {
            XCTAssertEqual(prevID, take2ID)
        } else {
            XCTFail("Expected .awaitingOBSStopThenStart, got \(coordinator.state)")
        }
        // Take 2 finishes flushing -> attaches take2.mkv and automatically sends StartRecord for Take 3
        let sentBeforeHandoff = transport.sentMessages.count
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":false,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STOPPED\",\"outputPath\":\"/Movies/take2.mkv\"}}}")
        await yieldMainActor(cycles: 6)
        XCTAssertTrue(attachedFiles.contains(where: { $0.0 == "take2.mkv" && $0.1 == take2ID }))
        XCTAssertTrue(transport.sentMessages.dropFirst(sentBeforeHandoff).contains(where: { $0.contains("\"StartRecord\"") }))
        now = 605.0
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":true,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STARTED\"}}}")
        await yieldMainActor(cycles: 6)
        XCTAssertEqual(coordinator.state, .syncedRecording(initiatedByDante: true, obsStartedAt: 605.0))

        // 5. Slow-flush timeout on .awaitingOBSStopThenStart: Take 3 times out into local mode, then late OUTPUT_STOPPED for Take 3 attaches to Take 3 WITHOUT dismissing active Take 4
        let take3ID = UUID()
        prompterActive = false
        coordinator.handlePrompterDismissed(persistedTakeID: take3ID)
        await yieldMainActor(cycles: 4)
        coordinator.beginPrompterLaunch()
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(prompterActive, "Take 4 must remain active in local fallback")
        let dismissCountBeforeLateStop = dismissedFilenames.count
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":false,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STOPPED\",\"outputPath\":\"/Movies/take3.mkv\"}}}")
        await yieldMainActor(cycles: 6)
        XCTAssertTrue(prompterActive, "Late OUTPUT_STOPPED from timed-out Take 3 must NOT dismiss active Take 4")
        XCTAssertEqual(dismissedFilenames.count, dismissCountBeforeLateStop)
        XCTAssertTrue(attachedFiles.contains(where: { $0.0 == "take3.mkv" && $0.1 == take3ID }))
        prompterActive = false

        // 6. StartRecord returns 500 OutputRunning -> falls back unanchored immediately
        coordinator.beginPrompterLaunch()
        await yieldMainActor(cycles: 4)
        let runningReqId = try XCTUnwrap(extractRequestID(from: transport.sentMessages.last ?? ""))
        transport.enqueueString("{\"op\":7,\"d\":{\"requestType\":\"StartRecord\",\"requestId\":\"\(runningReqId)\",\"requestStatus\":{\"result\":false,\"code\":500}}}")
        await yieldMainActor(cycles: 6)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(releasedEvents.last?.1, false)
        prompterActive = false
        // Reset OBS recording state back to false
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":false,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STOPPED\"}}}")
        await yieldMainActor(cycles: 5)

        // 7. External OBS start blocked when canAutoStart == false (e.g., modal/settings/dictation active)
        canAutoStart = false
        let launchesBeforeBlocked = launchedCount
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":true,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STARTED\"}}}")
        await yieldMainActor(cycles: 5)
        XCTAssertEqual(launchedCount, launchesBeforeBlocked)

        // 8. One-way obsAutoStopTeleprompter works from .idle
        prompterActive = true
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":false,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STOPPED\",\"outputPath\":\"/Movies/manual.mkv\"}}}")
        await yieldMainActor(cycles: 5)
        XCTAssertFalse(prompterActive)
        XCTAssertEqual(dismissedFilenames.last ?? nil, "manual.mkv")

        // 9. obsStopRecordingOnStop == false returns to .idle on dismiss without sending StopRecord
        settingsSnapshot = OBSSyncCoordinator.SettingsSnapshot(
            obsWebSocketEnabled: true,
            obsTriggerRecordingOnStart: true,
            obsStopRecordingOnStop: false,
            obsAutoStartTeleprompter: true,
            obsAutoStopTeleprompter: true
        )
        coordinator.beginPrompterLaunch()
        await yieldMainActor(cycles: 4)
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":true,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STARTED\"}}}")
        await yieldMainActor(cycles: 5)
        let sentBeforeNoStop = transport.sentMessages.count
        prompterActive = false
        coordinator.handlePrompterDismissed(persistedTakeID: nil)
        await yieldMainActor(cycles: 4)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(transport.sentMessages.count, sentBeforeNoStop)

        // 10. Disconnect mid-arming releases prompter locally
        transport.enqueueString("{\"op\":5,\"d\":{\"eventType\":\"RecordStateChanged\",\"eventData\":{\"outputActive\":false,\"outputState\":\"OBS_WEBSOCKET_OUTPUT_STOPPED\"}}}")
        await yieldMainActor(cycles: 4)
        coordinator.beginPrompterLaunch()
        await yieldMainActor(cycles: 3)
        let releaseCountBeforeDisconnect = releasedEvents.count
        client.disconnect()
        await yieldMainActor(cycles: 4)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(releasedEvents.count, releaseCountBeforeDisconnect + 1)
        XCTAssertEqual(releasedEvents.last?.1, false)
    }

    @MainActor
    func testTakeSessionPreRollTimerAnchoringAndMidPreRollOBSPrecedence() {
        var now: TimeInterval = 500.0
        let controller = TakeSessionController(clock: { now })
        let script = PromptScript("Hello studio pre-roll world")

        // 1. Pre-roll defers timerAnchorDate until markLiveStart() runs.
        controller.beginSession(
            script: script,
            scriptID: UUID(),
            scriptTitle: "Pre-Roll Test",
            targetWPM: 145,
            awaitingPreRoll: true
        )
        XCTAssertNil(controller.timerAnchorDate)
        XCTAssertFalse(controller.isOBSAnchored)

        controller.markLiveStart()
        XCTAssertNotNil(controller.timerAnchorDate)
        XCTAssertFalse(controller.isOBSAnchored)

        // 2. If OBS starts recording mid-pre-roll, markLiveStart() preserves the OBS anchor.
        controller.beginSession(
            script: script,
            scriptID: UUID(),
            scriptTitle: "Mid-PreRoll OBS Test",
            targetWPM: 145,
            awaitingPreRoll: true
        )
        XCTAssertNil(controller.timerAnchorDate)

        now = 502.0
        controller.anchorToOBSStart(at: 500.0)
        XCTAssertTrue(controller.isOBSAnchored)
        let obsAnchorDate = controller.timerAnchorDate
        XCTAssertNotNil(obsAnchorDate)

        now = 505.0
        controller.markLiveStart()
        XCTAssertTrue(controller.isOBSAnchored)
        XCTAssertEqual(controller.timerAnchorDate, obsAnchorDate)
    }

    @MainActor
    func testStartLibraryScriptRejectedWhileAwaitingOBSStart() {
        let service = TextreamService.shared
        let script = PromptScript("Holding for OBS confirmation")
        service.overlayController.takeSession.beginSession(
            script: script,
            scriptID: nil,
            scriptTitle: "OBS Arming Guard Test",
            targetWPM: 145,
            awaitingOBSStart: true
        )
        defer {
            service.overlayController.takeSession.beginSession(
                script: script,
                scriptID: nil,
                scriptTitle: "Cleanup",
                targetWPM: 145,
                awaitingOBSStart: false
            )
        }

        let result = service.startLibraryScript(id: UUID())
        XCTAssertEqual(result.action, StudioRemoteAction.startScript.rawValue)
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.error, "OBS recording is starting. Please wait a moment.")
    }

    @MainActor
    private func yieldMainActor(cycles: Int) async {
        for _ in 0..<cycles {
            await Task.yield()
        }
    }

    @MainActor
    private func waitUntil(timeoutSeconds: Double = 2.0, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() && Date() < deadline {
            await Task.yield()
            if condition() { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func extractRequestID(from jsonString: String) -> String? {
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["d"] as? [String: Any] else {
            return nil
        }
        return d["requestId"] as? String
    }
}

@MainActor
private final class MockOBSTransport: OBSWebSocketTransport {
    var closeCodeRawValue: Int = 0
    var sentMessages: [String] = []
    private var incomingQueue: [Result<OBSWebSocketMessage, Error>] = []
    private var receiveContinuation: CheckedContinuation<OBSWebSocketMessage, Error>?
    private var cancelled = false

    func resume() {}

    func enqueueString(_ text: String) {
        if let continuation = receiveContinuation {
            receiveContinuation = nil
            continuation.resume(returning: .string(text))
        } else {
            incomingQueue.append(.success(.string(text)))
        }
    }

    func failNextReceive(_ error: Error) {
        if let continuation = receiveContinuation {
            receiveContinuation = nil
            continuation.resume(throwing: error)
        } else {
            incomingQueue.append(.failure(error))
        }
    }

    func receive() async throws -> OBSWebSocketMessage {
        if cancelled {
            throw CancellationError()
        }
        if !incomingQueue.isEmpty {
            let next = incomingQueue.removeFirst()
            return try next.get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            receiveContinuation = continuation
        }
    }

    func send(_ text: String) async throws {
        sentMessages.append(text)
    }

    func cancel(closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        cancelled = true
        if let continuation = receiveContinuation {
            receiveContinuation = nil
            continuation.resume(throwing: CancellationError())
        }
    }
}

final class StudioRemoteV2ProtocolTests: XCTestCase {
    func testStudioRemoteV2EnvelopesAndFractionalSecondCodecRoundTrip() throws {
        let scriptID = UUID()
        let requestID = UUID().uuidString
        let preciseDate = Date(timeIntervalSince1970: 1_750_000_000.456)
        let encoder = StudioRemoteCodec.makeEncoder()
        let decoder = StudioRemoteCodec.makeDecoder()

        let startCmd = StudioRemoteCommand(
            action: .startScript,
            scriptID: scriptID,
            pageIndex: 2,
            requestID: requestID
        )
        let startData = try encoder.encode(startCmd)
        let decodedStart = try decoder.decode(StudioRemoteCommand.self, from: startData)
        XCTAssertEqual(decodedStart, startCmd)

        let summary = StudioRemoteScriptSummary(
            id: scriptID,
            title: "Launch Keynote",
            previewSnippet: "Welcome everyone to the studio.",
            pageCount: 3,
            spokenWordCount: 420,
            estimatedSeconds: 174,
            targetWPM: 145,
            presetID: .keynoteLive,
            isPinned: true,
            updatedAt: preciseDate
        )
        let listPayload = StudioRemoteScriptListPayload(
            activeScriptID: scriptID,
            isSessionActive: true,
            scripts: [summary],
            lanSyncEnabled: true,
            requestID: requestID
        )
        let listData = try encoder.encode(listPayload)
        if case let .scriptList(decodedList) = try StudioRemoteServerMessage.decode(from: listData) {
            XCTAssertEqual(decodedList.scripts.count, 1)
            XCTAssertEqual(decodedList.activeScriptID, scriptID)
            XCTAssertTrue(decodedList.isSessionActive)
            XCTAssertTrue(decodedList.lanSyncEnabled)
            XCTAssertEqual(decodedList.requestID, requestID)
            XCTAssertEqual(decodedList.scripts[0].updatedAt.timeIntervalSince1970, preciseDate.timeIntervalSince1970, accuracy: 0.002)
        } else {
            XCTFail("Expected scriptList server message")
        }

        let syncScript = DanteScript(
            id: scriptID,
            title: "Synced Over LAN",
            pages: ["Page 1", "Page 2"],
            updatedAt: preciseDate
        )
        let syncPayload = StudioRemoteSyncPayload(scripts: [syncScript], lanSyncEnabled: true, requestID: requestID)
        let syncData = try encoder.encode(syncPayload)
        if case let .syncScriptsResult(decodedSync) = try StudioRemoteServerMessage.decode(from: syncData) {
            XCTAssertEqual(decodedSync.requestID, requestID)
            XCTAssertTrue(decodedSync.lanSyncEnabled)
            XCTAssertEqual(decodedSync.scripts.count, 1)
            XCTAssertEqual(decodedSync.scripts[0].pages, ["Page 1", "Page 2"])
            XCTAssertEqual(decodedSync.scripts[0].updatedAt.timeIntervalSince1970, preciseDate.timeIntervalSince1970, accuracy: 0.002)
        } else {
            XCTFail("Expected syncScriptsResult server message")
        }

        let cmdResult = StudioRemoteCommandResult(
            action: .restartTake,
            ok: false,
            error: "No active script",
            activeScriptID: nil,
            requestID: requestID
        )
        let resultData = try encoder.encode(cmdResult)
        if case let .commandResult(decodedResult) = try StudioRemoteServerMessage.decode(from: resultData) {
            XCTAssertEqual(decodedResult.action, StudioRemoteAction.restartTake.rawValue)
            XCTAssertFalse(decodedResult.ok)
            XCTAssertEqual(decodedResult.error, "No active script")
            XCTAssertEqual(decodedResult.requestID, requestID)
        } else {
            XCTFail("Expected commandResult server message")
        }

        let libChanged = StudioRemoteLibraryChangedPayload(lanSyncEnabled: true)
        let changedData = try encoder.encode(libChanged)
        if case let .scriptLibraryChanged(decodedChanged) = try StudioRemoteServerMessage.decode(from: changedData) {
            XCTAssertTrue(decodedChanged.lanSyncEnabled)
        } else {
            XCTFail("Expected scriptLibraryChanged server message")
        }
    }

    func testStudioRemoteSecurityConstantTimeComparisonAndPayloadValidation() {
        XCTAssertTrue(StudioRemoteSecurity.constantTimeEquals("123456", "123456"))
        XCTAssertFalse(StudioRemoteSecurity.constantTimeEquals("123456", "123457"))
        XCTAssertFalse(StudioRemoteSecurity.constantTimeEquals("123456", "12345"))
        XCTAssertFalse(StudioRemoteSecurity.constantTimeEquals("", ""))

        let validScript = DanteScript(title: "Valid", pages: ["Hello world"])
        if case .failure(let error) = StudioRemotePayloadValidator.validateSyncScripts([validScript]) {
            XCTFail("Expected valid script payload, got error: \(error)")
        }

        let tooManyPages = DanteScript(
            title: "Oversized Pages",
            pages: Array(repeating: "x", count: StudioBonjour.maxPagesPerScript + 1)
        )
        if case .success = StudioRemotePayloadValidator.validateSyncScripts([tooManyPages]) {
            XCTFail("Expected tooManyPages validation failure")
        }

        let hugeText = String(repeating: "a", count: StudioBonjour.maxSingleScriptBytes + 10)
        let tooLargeScript = DanteScript(title: "Huge", pages: [hugeText])
        if case .success = StudioRemotePayloadValidator.validateSyncScripts([tooLargeScript]) {
            XCTFail("Expected scriptTooLarge validation failure")
        }
    }

    func testDirectorServerOriginValidationRejectsCrossOriginBrowsers() {
        XCTAssertTrue(DirectorServer.isAllowedBrowserOrigin("http://localhost:7575", expectedHTTPPort: 7575))
        XCTAssertTrue(DirectorServer.isAllowedBrowserOrigin("http://192.168.1.42:7575", expectedHTTPPort: 7575))
        XCTAssertTrue(DirectorServer.isAllowedBrowserOrigin("http://10.0.0.5:7575", expectedHTTPPort: 7575))
        XCTAssertTrue(DirectorServer.isAllowedBrowserOrigin("http://172.20.1.5:7575", expectedHTTPPort: 7575))
        XCTAssertTrue(DirectorServer.isAllowedBrowserOrigin("http://studio-mac.local:7575", expectedHTTPPort: 7575))
        XCTAssertFalse(DirectorServer.isAllowedBrowserOrigin("https://evil.example.com", expectedHTTPPort: 7575))
        XCTAssertFalse(DirectorServer.isAllowedBrowserOrigin("http://192.168.1.42:9999", expectedHTTPPort: 7575))
        XCTAssertFalse(DirectorServer.isAllowedBrowserOrigin("http://10.evil.com:7575", expectedHTTPPort: 7575))
        XCTAssertFalse(DirectorServer.isAllowedBrowserOrigin("http://192.168.evil.com:7575", expectedHTTPPort: 7575))
        XCTAssertFalse(DirectorServer.isAllowedBrowserOrigin("http://172.20.evil.com:7575", expectedHTTPPort: 7575))
        XCTAssertFalse(DirectorServer.isAllowedBrowserOrigin("http://169.254.evil.com:7575", expectedHTTPPort: 7575))
        XCTAssertFalse(DirectorServer.isAllowedBrowserOrigin("http://evil.local.attacker.com:7575", expectedHTTPPort: 7575))
        XCTAssertFalse(DirectorServer.isAllowedBrowserOrigin("null", expectedHTTPPort: 7575))
    }

    func testValidateSyncScriptsPreservesFolderTagsAndPageTitles() throws {
        let folderID = UUID()
        let rich = DanteScript(
            title: "Launch Episode",
            pages: ["# Hook\nWelcome **creators**", "Main segment"],
            folderID: folderID,
            tags: ["Launch", "launch", "4K"],
            pageTitles: ["Hook", "Main"]
        )
        switch StudioRemotePayloadValidator.validateSyncScripts([rich]) {
        case .success(let sanitized):
            let first = try XCTUnwrap(sanitized.first)
            XCTAssertEqual(first.folderID, folderID)
            XCTAssertEqual(first.tags, ["Launch", "4K"])
            XCTAssertEqual(first.pageTitles, ["Hook", "Main"])
        case .failure(let error):
            XCTFail("Expected valid rich script payload, got error: \(error)")
        }
    }

    func testDirectorServerSanitizesMarkerLabelsAndValidatesSpeedDeltas() {
        // SEC-3: strip XML, control, bidi, and CSV formula prefixes; bound to <= 80 UTF-8 bytes
        XCTAssertEqual(DirectorServer.sanitizedMarkerLabel("Good Take 1"), "Good Take 1")
        XCTAssertEqual(DirectorServer.sanitizedMarkerLabel("=CMD|' /C calc'!A0"), "CMD|' /C calc'!A0".replacingOccurrences(of: "'", with: ""))
        XCTAssertEqual(DirectorServer.sanitizedMarkerLabel("+-@<script>Alert</script>\u{202E}X"), "scriptAlert/scriptX")
        XCTAssertNil(DirectorServer.sanitizedMarkerLabel("   ==--@@   "))
        let longLabel = String(repeating: "a", count: 120)
        XCTAssertEqual(DirectorServer.sanitizedMarkerLabel(longLabel)?.utf8.count, 80)

        // SEC-3: reject NaN, infinity, zero, and out-of-range speed deltas
        XCTAssertNil(DirectorServer.validatedSpeedDelta(.nan))
        XCTAssertNil(DirectorServer.validatedSpeedDelta(.infinity))
        XCTAssertNil(DirectorServer.validatedSpeedDelta(-.infinity))
        XCTAssertNil(DirectorServer.validatedSpeedDelta(0.0))
        XCTAssertNil(DirectorServer.validatedSpeedDelta(9.5))
        XCTAssertNil(DirectorServer.validatedSpeedDelta(-8.1))
        XCTAssertEqual(DirectorServer.validatedSpeedDelta(0.5), 0.5)
        XCTAssertEqual(DirectorServer.validatedSpeedDelta(-8.0), -8.0)

        // Verify Browser Monitor and Director Console HTML contain hardened elements
        let browserHTML = BrowserServer.generateHTML(wsPort: 7374, authToken: "tok123")
        XCTAssertTrue(browserHTML.contains("id=\"disconnect-banner\""))
        XCTAssertTrue(browserHTML.contains("AUTH_TOKEN='tok123'"))

        let directorHTML = DirectorServer.generateHTML(wsPort: 7576, authToken: "dir123")
        XCTAssertTrue(directorHTML.contains("Dante Director Console"))
        XCTAssertTrue(directorHTML.contains("btn-prev-page"))
        XCTAssertTrue(directorHTML.contains("btn-marker"))
    }
}
