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
            scrollSpeed: 3.5
        )
        let stateData = try JSONEncoder().encode(state)
        let decodedState = try JSONDecoder().decode(StudioRemoteState.self, from: stateData)
        XCTAssertEqual(decodedState, state)
        XCTAssertEqual(decodedState.progress, 0.5, accuracy: 0.001)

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
        client.onRecordingStarted = { startedCount += 1 }
        client.onRecordingStopped = { stoppedCount += 1 }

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
}
