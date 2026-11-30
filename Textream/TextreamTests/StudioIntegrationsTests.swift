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
        XCTAssertFalse(DirectorServer.isAllowedBrowserOrigin("http://172.16.evil.com:7575", expectedHTTPPort: 7575))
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
}
