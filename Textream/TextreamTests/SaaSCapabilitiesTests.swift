import XCTest
@testable import Textream

final class SaaSCapabilitiesTests: XCTestCase {

    // MARK: - 1. Rational NTSC Timebases (23.976 / 29.97 DF / 59.94) & Exact Non-Zero Start Timecode

    func testExportTimecodeConfigParsesAndFormatsExactNonZeroNTSCStartTimecodes() {
        let cinema = ExportTimecodeConfig.cinema23_976OneHour
        XCTAssertEqual(cinema.timebase, .fps23_976)
        // Exact SMPTE 01:00:00:00 at 23.976 NDF = 86,400 frames
        XCTAssertEqual(cinema.startFrameOffset, 86_400)
        XCTAssertEqual(cinema.formattedStartSMPTE, "01:00:00:00")

        // Verify near-24h NDF timecodes (wall-clock > 86,400s) are NOT truncated
        let lateNDF = ExportTimecodeConfig.parse(smpte: "23:59:59:23", timebase: .fps23_976)
        XCTAssertEqual(lateNDF?.formattedStartSMPTE, "23:59:59:23")

        // SMPTE 29.97 DF must reject invalid dropped frame numbers (00:01:00;00 and 00:01:00;01)
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: "00:01:00;00", timebase: .fps29_97DF))
        XCTAssertNil(ExportTimecodeConfig.parse(smpte: "00:01:00;01", timebase: .fps29_97DF))

        // 00:01:00;02 is valid in 29.97 DF, and 01:00:00;00 preset matches exact SMPTE DF
        XCTAssertNotNil(ExportTimecodeConfig.parse(smpte: "00:01:00;02", timebase: .fps29_97DF))
        XCTAssertEqual(ExportTimecodeConfig.broadcast29_97DFOneHour.formattedStartSMPTE, "01:00:00;00")
    }

    func testRationalTimebaseRenderAppliesExactOneHourStartTimecodeAcrossSRTFCPXMLAndEDL() {
        let words = [
            WordTimingSample(wordIndex: 0, text: "Hello", startSeconds: 0.5, endSeconds: 1.0, passIndex: 0),
            WordTimingSample(wordIndex: 1, text: "creators", startSeconds: 1.0, endSeconds: 1.6, passIndex: 0),
        ]
        let markers = [
            TakeMarker(kind: .chapter, timestampSeconds: 0.5, label: "Intro", wordIndex: 0),
        ]
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Broadcast Take",
            createdAt: Date(),
            durationSeconds: 3.0,
            targetWPM: 150,
            wordTimings: words,
            markers: markers
        )

        let config = ExportTimecodeConfig.cinema23_976OneHour

        let srt = TakeExportFormat.srt.render(record: record, timecodeConfig: config)
        XCTAssertTrue(srt.contains("01:00:04,"), "23.976 01:00:00:00 (3603.6s) + 0.5s should land at 01:00:04,xxx: \(srt)")

        let fcpxml = TakeExportFormat.fcpxml.render(record: record, timecodeConfig: config)
        XCTAssertTrue(fcpxml.contains("frameDuration=\"1001/24000s\""))
        XCTAssertFalse(fcpxml.contains("tcStart=\"0s\""))

        let edl = TakeExportFormat.edl.render(record: record, timecodeConfig: config)
        XCTAssertTrue(edl.contains("FCM: NON-DROP FRAME"))
        XCTAssertTrue(edl.contains("01:00:00:12"), "0.5s at 23.976 from 01:00:00:00 must be exactly 01:00:00:12: \(edl)")

        let roughCutFCPXML = TakeExportFormat.roughCutFCPXML.render(record: record, timecodeConfig: config)
        XCTAssertTrue(roughCutFCPXML.contains("frameDuration=\"1001/24000s\""))
        XCTAssertFalse(roughCutFCPXML.contains("tcStart=\"0s\""))
    }

    // MARK: - 2. Elgato Prompter Software Brain Detection & DisplayLink Recovery

    func testElgatoPrompterDetectorIdentifies9InchXLAndDisplayLinkReEnumeration() {
        let macBookMain = ExternalDisplayDescriptor(
            displayID: 1,
            localizedName: "Built-in Retina Display",
            pixelWidth: 3024,
            pixelHeight: 1964,
            isMainDisplay: true
        )
        let studioMonitor = ExternalDisplayDescriptor(
            displayID: 2,
            localizedName: "Studio Display",
            pixelWidth: 5120,
            pixelHeight: 2880,
            isMainDisplay: false
        )
        let elgato9 = ExternalDisplayDescriptor(
            displayID: 42,
            localizedName: "Elgato Prompter",
            pixelWidth: 1024,
            pixelHeight: 600,
            isMainDisplay: false
        )

        let match = ElgatoPrompterDetector.detectBestMatch(in: [macBookMain, studioMonitor, elgato9])
        XCTAssertEqual(match?.model, .prompter9Inch)
        XCTAssertEqual(match?.display.displayID, 42)
        XCTAssertEqual(match?.confidenceScore, 100)

        // Simulate macOS sleep/wake where DisplayLink assigns a brand new CGDirectDisplayID (99)
        let reconnectedElgato = ExternalDisplayDescriptor(
            displayID: 99,
            localizedName: "Elgato Prompter",
            pixelWidth: 1024,
            pixelHeight: 600,
            isMainDisplay: false
        )
        let recoveredID = ElgatoPrompterDetector.resolveTargetDisplayID(
            savedDisplayID: 42,
            preferElgatoAutoRecovery: true,
            in: [macBookMain, studioMonitor, reconnectedElgato]
        )
        XCTAssertEqual(recoveredID, 99)

        // Verify XL detection
        let elgatoXL = ExternalDisplayDescriptor(
            displayID: 77,
            localizedName: "Elgato Prompter XL",
            pixelWidth: 1920,
            pixelHeight: 1080,
            isMainDisplay: false
        )
        XCTAssertEqual(ElgatoPrompterDetector.classify(elgatoXL)?.model, .prompterXL)
    }

    // MARK: - 3. macOS CFR Clean-Feed Frame Pacer (Including Multi-Second Stall Recovery)

    func testCFRFramePacerDropsEarlyJitterFillsShortGapsAndRecoversCleanlyFromLongStalls() {
        var pacer = CFRFramePacer(timebase: .fps23_976, maxConsecutiveRepeats: 3)
        let frameDur = 1001.0 / 24_000.0

        // Frame 0 at t=10.0s
        let d0 = pacer.ingestSample(presentationSeconds: 10.0)
        XCTAssertEqual(d0.emitFrameIndices, [0])

        // Too-early jitter sample (0.2 frames later) -> dropped
        let dJitter = pacer.ingestSample(presentationSeconds: 10.0 + frameDur * 0.2)
        XCTAssertTrue(dJitter.wasDroppedEarly)
        XCTAssertTrue(dJitter.emitFrameIndices.isEmpty)

        // Short 3-frame stall -> emits frames [1, 2, 3] strictly monotonically
        let dStall = pacer.ingestSample(presentationSeconds: 10.0 + frameDur * 3.05)
        XCTAssertEqual(dStall.emitFrameIndices, [1, 2, 3])
        XCTAssertEqual(dStall.repeatedFrameCount, 2)

        // Long 2-second USB stall -> caps repeats to maxConsecutiveRepeats+1 (4) AND rebases origin
        let dLongStall = pacer.ingestSample(presentationSeconds: 12.0)
        XCTAssertEqual(dLongStall.emitFrameIndices.count, 4)

        // Next healthy frame 1 frame later MUST emit exactly 1 frame (zero catch-up burst storm!)
        let dHealthyAfterStall = pacer.ingestSample(presentationSeconds: 12.0 + frameDur * 1.05)
        XCTAssertEqual(dHealthyAfterStall.emitFrameIndices.count, 1)
        XCTAssertEqual(dHealthyAfterStall.repeatedFrameCount, 0)

        XCTAssertEqual(pacer.rationalTimestamp(forFrameIndex: 2).value, 2002)
        XCTAssertEqual(pacer.rationalTimestamp(forFrameIndex: 2).timescale, 24_000)
    }

    // MARK: - 4. Non-Jumpy Staged Script Edit Buffer & SSRF Relay URL Guard

    func testStagedScriptEditBufferHoldsUntilSafeBoundaryAndPreservesNearestReadingAnchor() {
        var buffer = StagedScriptEditBuffer()
        let currentScript = "Welcome back creators. Today we test Dante Studio on set."
        let proposedScript = "Welcome back creators. Today we ship Dante Studio live worldwide."

        let stageResult = buffer.stage(text: proposedScript, authorLabel: "Remote Producer")
        guard case .success = stageResult else {
            return XCTFail("Expected staging to succeed")
        }
        XCTAssertTrue(buffer.hasPendingEdit)

        // Must NOT commit mid-sentence while unsafe
        XCTAssertNil(
            buffer.commitIfSafe(
                currentText: currentScript,
                currentReadCharCount: 22,
                isSafeBoundary: false,
                force: false
            )
        )
        XCTAssertTrue(buffer.hasPendingEdit)

        // Commits cleanly on pause/safe boundary with 0-character shift on unchanged prefix
        let applied = buffer.commitIfSafe(
            currentText: currentScript,
            currentReadCharCount: 22,
            isSafeBoundary: true,
            force: false
        )
        XCTAssertEqual(applied?.committedText, proposedScript)
        XCTAssertEqual(applied?.anchoredReadCharCount, 22)
        XCTAssertFalse(buffer.hasPendingEdit)

        // Rejects empty text
        if case .failure(.emptyText) = buffer.stage(text: "   \n ") {
            // expected
        } else {
            XCTFail("Expected empty staged text rejection")
        }
    }

    @MainActor
    func testRemoteDirectorRelayURLGuardRejectsSSRFTargetsAndAllowsCanonicalOrigin() {
        XCTAssertNotNil(
            RemoteDirectorRelayClient.validatedHostWebSocketURL(
                origin: "wss://creators.usedante.app",
                roomID: "room_studio_01"
            )
        )
        XCTAssertNil(
            RemoteDirectorRelayClient.validatedHostWebSocketURL(
                origin: "wss://evil.example",
                roomID: "room_studio_01"
            )
        )
        XCTAssertNil(
            RemoteDirectorRelayClient.validatedHostWebSocketURL(
                origin: "wss://[::1]",
                roomID: "room_studio_01"
            )
        )
        XCTAssertNil(
            RemoteDirectorRelayClient.validatedHostWebSocketURL(
                origin: "wss://169.254.169.254",
                roomID: "room_studio_01"
            )
        )
        XCTAssertNil(
            RemoteDirectorRelayClient.validatedHostWebSocketURL(
                origin: "wss://creators.usedante.app:8443",
                roomID: "room_studio_01"
            )
        )
    }

    // MARK: - 5. Phase 5: Dante Cloud Sync Backend, INV-01 Endpoint Guard & INV-17 Secret Firewall

    func testScriptSyncBackendEnforcesMutualExclusivityBetweenCloudKitAndDanteCloud() {
        let local = ScriptSyncBackend.localOnly
        XCTAssertTrue(local.isLocalOnly)
        XCTAssertFalse(local.enablesCloudKit)
        XCTAssertFalse(local.enablesDanteCloud)
        XCTAssertFalse(local.hasSplitBrainRisk)

        let icloud = ScriptSyncBackend.iCloudPrivate
        XCTAssertTrue(icloud.enablesCloudKit)
        XCTAssertFalse(icloud.enablesDanteCloud)
        XCTAssertFalse(icloud.hasSplitBrainRisk)
        XCTAssertNil(icloud.danteWorkspaceScope)

        let cloud = ScriptSyncBackend.danteCloud(orgID: "org_acme_01", workspaceID: "ws_main_01")
        XCTAssertFalse(cloud.enablesCloudKit)
        XCTAssertTrue(cloud.enablesDanteCloud)
        XCTAssertFalse(cloud.hasSplitBrainRisk)
        XCTAssertEqual(cloud.danteWorkspaceScope?.orgID, "org_acme_01")
        XCTAssertEqual(cloud.danteWorkspaceScope?.workspaceID, "ws_main_01")

        // Empty identifiers fail closed
        let malformed = ScriptSyncBackend.danteCloud(orgID: "   ", workspaceID: "ws_main_01")
        XCTAssertFalse(malformed.enablesDanteCloud)
        XCTAssertNil(malformed.danteWorkspaceScope)
    }

    func testCloudSyncEndpointValidatorPinsCanonicalOriginsAndRejectsSSRF() {
        // Canonical production hosts on default / 443 port
        XCTAssertEqual(
            CloudSyncEndpointValidator.validatedSyncURL(origin: "https://api.usedante.app")?.absoluteString,
            "https://api.usedante.app/v1/sync"
        )
        XCTAssertEqual(
            CloudSyncEndpointValidator.validatedSyncURL(origin: "https://creators.usedante.app:443")?.absoluteString,
            "https://creators.usedante.app:443/v1/sync"
        )

        // Loopback allowed ONLY with explicit test opt-in
        XCTAssertNil(
            CloudSyncEndpointValidator.validatedSyncURL(
                origin: "http://127.0.0.1:8080",
                allowLoopbackForTesting: false
            )
        )
        XCTAssertEqual(
            CloudSyncEndpointValidator.validatedSyncURL(
                origin: "http://127.0.0.1:8080",
                allowLoopbackForTesting: true
            )?.absoluteString,
            "http://127.0.0.1:8080/v1/sync"
        )

        // Reject HTTP production, arbitrary hosts, subdomains, IP literals, non-443 ports, userinfo, traversal
        let rejectedOrigins = [
            "http://api.usedante.app",
            "https://evil.example",
            "https://api.usedante.app.evil.example",
            "https://sub.api.usedante.app",
            "https://api.usedante.app:8443",
            "https://169.254.169.254",
            "https://[::1]",
            "https://127.0.0.1",
            "https://user:pass@api.usedante.app",
            "https://api.usedante.app/prefix",
            "https://api.usedante.app?foo=bar",
            "ftp://api.usedante.app"
        ]
        for badOrigin in rejectedOrigins {
            XCTAssertNil(
                CloudSyncEndpointValidator.validatedSyncURL(origin: badOrigin),
                "Expected endpoint validator to reject origin: \(badOrigin)"
            )
        }

        let rejectedPaths = [
            "/api/v1/sync/../admin",
            "/api/v1/sync/%2e%2e/admin",
            "/api/v1/sync/%2fdelta",
            "/api/v1/sync/%5cdelta",
            "//evil.example/delta",
            "/api/v1/sync/delta?token=leak"
        ]
        for badPath in rejectedPaths {
            XCTAssertNil(
                CloudSyncEndpointValidator.validatedSyncURL(
                    origin: "https://api.usedante.app",
                    path: badPath
                ),
                "Expected endpoint validator to reject path: \(badPath)"
            )
        }
    }

    func testCloudSyncSecretFirewallBlocksKeysBearerAndPEMBeforeNetworkTransmission() async {
        // 1. Direct pattern checks for INV-17 secret families
        let googleLeak = CloudSyncSecretFirewall.scan(text: "{\"note\":\"AIzaSyDanteSecretKey1234567890\"}")
        XCTAssertEqual(googleLeak.map(\.kind), [.googleAPIKey])

        let skLeak = CloudSyncSecretFirewall.scan(text: "{\"key\":\"sk-proj-secret1234567890\"}")
        XCTAssertEqual(skLeak.map(\.kind), [.secretAPIKey])

        let stripeLiveLeak = CloudSyncSecretFirewall.scan(text: "{\"stripe\":\"sk_live_51N9xSecret12345\"}")
        XCTAssertEqual(stripeLiveLeak.map(\.kind), [.stripeLiveKey])

        let webhookLeak = CloudSyncSecretFirewall.scan(text: "{\"wh\":\"whsec_abcdef1234567890\"}")
        XCTAssertEqual(webhookLeak.map(\.kind), [.webhookSecret])

        let bearerLeak = CloudSyncSecretFirewall.scan(text: "{\"auth\":\"Bearer eyJhbGciOiJFUzI1NiJ9.payload.sig\"}")
        XCTAssertEqual(bearerLeak.map(\.kind), [.bearerToken])

        let pemHeader = "-----BEGIN " + "RSA PRIVATE KEY-----"
        let pemFooter = "-----END " + "RSA PRIVATE KEY-----"
        let pemLeak = CloudSyncSecretFirewall.scan(text: "\(pemHeader)\nMIIEowIBAAKCAQEA\n\(pemFooter)")
        XCTAssertEqual(pemLeak.map(\.kind), [.pemPrivateKey])

        // 2. Benign creator script text must NOT trigger false positives
        let benignScript = """
        {"title":"Studio Desk Tour","body":"Welcome back! Today we cover skating b-roll, being the bearer of good news, and disk-12345678901234 speed tests."}
        """
        XCTAssertTrue(CloudSyncSecretFirewall.scan(text: benignScript).isEmpty)

        // 3. Defense-in-depth inside DanteCloudSyncTransport: zero network requests dispatched when blocked
        actor Counter {
            private(set) var calls = 0
            func increment() { calls += 1 }
        }
        let counter = Counter()

        let poisonedOutbox = CloudSyncOfflineOutbox(
            state: .active,
            lastSyncedRevisionSeq: 4,
            pendingMutations: [
                CloudSyncRecordMutation(
                    recordType: .script,
                    recordID: "script-poisoned",
                    payloadJSON: "{\"body\":\"Do not leak AIzaSyHiddenKey9876543210\"}"
                )
            ]
        )

        let transport = DanteCloudSyncTransport(
            backend: .danteCloud(orgID: "org_1", workspaceID: "ws_1"),
            endpointOrigin: "https://api.usedante.app",
            outbox: poisonedOutbox,
            accessToken: "valid_session_token_01",
            httpExecutor: { request in
                await counter.increment()
                let resp = HTTPURLResponse(
                    url: request.url ?? URL(string: "https://api.usedante.app")!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (Data(), resp)
            }
        )

        do {
            _ = try await transport.syncOnce(deviceID: "mac-studio-01")
            XCTFail("Expected CloudSyncSecretFirewall to block outbound request")
        } catch DanteCloudSyncError.secretFirewallBlocked(let violations) {
            XCTAssertEqual(violations.map(\.kind), [.googleAPIKey])
            XCTAssertEqual(violations.first?.recordID, "script-poisoned")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let networkCalls = await counter.calls
        XCTAssertEqual(networkCalls, 0, "Secret firewall MUST block before any HTTP I/O")
    }

    func testCloudSyncOfflineOutboxCoalescesResolvesServerWinnersAndPreservesLocalFilesOnLogout() throws {
        var outbox = CloudSyncOfflineOutbox()
        XCTAssertFalse(outbox.isFilmingBlocked)

        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)

        // Enqueue rejects secret immediately
        XCTAssertThrowsError(
            try outbox.enqueue(
                CloudSyncRecordMutation(
                    recordType: .script,
                    recordID: "s-bad",
                    payloadJSON: "{\"token\":\"whsec_supersecret999\"}",
                    clientUpdatedAt: t1
                )
            )
        )
        XCTAssertEqual(outbox.pendingCount, 0)

        // Coalesce two edits to the same script while preserving earliest baseRevisionSeq & newest body
        try outbox.enqueue(
            CloudSyncRecordMutation(
                recordType: .script,
                recordID: "s-1",
                payloadJSON: "{\"title\":\"Draft v1\"}",
                baseRevisionSeq: 5,
                clientUpdatedAt: t1,
                idempotencyKey: "idem-s1-v1"
            )
        )
        try outbox.enqueue(
            CloudSyncRecordMutation(
                recordType: .script,
                recordID: "s-2",
                payloadJSON: "{\"title\":\"B-Roll Notes\"}",
                baseRevisionSeq: 7,
                clientUpdatedAt: t1,
                idempotencyKey: "idem-s2-v1"
            )
        )
        try outbox.enqueue(
            CloudSyncRecordMutation(
                recordType: .script,
                recordID: "s-1",
                payloadJSON: "{\"title\":\"Draft v2\"}",
                baseRevisionSeq: 8,
                clientUpdatedAt: t2,
                idempotencyKey: "idem-s1-v2"
            )
        )

        outbox.coalesce()
        XCTAssertEqual(outbox.pendingCount, 2)
        XCTAssertEqual(outbox.pendingMutations[0].recordID, "s-1")
        XCTAssertEqual(outbox.pendingMutations[0].baseRevisionSeq, 5)
        XCTAssertEqual(outbox.pendingMutations[0].payloadJSON, "{\"title\":\"Draft v2\"}")
        XCTAssertEqual(outbox.pendingMutations[0].idempotencyKey, "idem-s1-v2")

        // Server winner with newer timestamp supersedes s-2, while s-1 remains pending
        let serverWinner = CloudSyncWireRecord(
            id: "s-2",
            kind: CloudSyncRecordType.script.rawValue,
            payload: .object(["title": .string("Producer Final Notes")]),
            updatedAt: t3,
            deleted: false,
            deviceID: "web-editor",
            revisionSeq: 12
        )
        let winnersToMerge = outbox.applyServerWinners([serverWinner])
        XCTAssertEqual(winnersToMerge, [serverWinner])
        XCTAssertEqual(outbox.lastSyncedRevisionSeq, 12)
        XCTAssertEqual(outbox.pendingMutations.map(\.recordID), ["s-1"])

        // Enqueue a newer edit to s-1 while prior batch key is acked -> newer edit is NOT lost
        try outbox.enqueue(
            CloudSyncRecordMutation(
                recordType: .script,
                recordID: "s-1",
                payloadJSON: "{\"title\":\"Draft v3\"}",
                baseRevisionSeq: 12,
                clientUpdatedAt: t3,
                idempotencyKey: "idem-s1-v3"
            )
        )
        outbox.markAcked(
            recordIDs: ["s-1"],
            ackedIdempotencyKeys: ["idem-s1-v2"],
            latestRevisionSeq: 13
        )
        XCTAssertEqual(outbox.lastSyncedRevisionSeq, 13)
        XCTAssertEqual(outbox.pendingMutations.map(\.idempotencyKey), ["idem-s1-v3"])

        // Logout MUST pause sync & clear session WITHOUT deleting local scripts/files or dirty edits
        let disposition = outbox.clearSessionOnLogout()
        XCTAssertEqual(outbox.state, .pausedSignedOut)
        XCTAssertEqual(outbox.lastSyncedRevisionSeq, 0)
        XCTAssertFalse(outbox.isFilmingBlocked)
        XCTAssertTrue(disposition.authTokenCleared)
        XCTAssertTrue(disposition.syncPaused)
        XCTAssertFalse(disposition.localScriptsDeleted)
        XCTAssertFalse(disposition.localFilesDeleted)
        XCTAssertEqual(disposition.preservedPendingMutationCount, 1)
    }

    func testDanteCloudSyncTransportWireSchemaRoundTripAndLogoutSafety() async throws {
        let now = Date(timeIntervalSince1970: 1_735_000_000)
        let expectedPushResponse = CloudSyncDeltaResponse(
            savedIDs: ["script-01"],
            serverWinners: [],
            nextRevisionSeq: 42
        )
        let pushResponseBytes = try DanteCloudSyncCodec.makeEncoder().encode(expectedPushResponse)
        let expectedPullResponse = CloudSyncPullResponse(
            records: [
                CloudSyncWireRecord(
                    id: "script-remote",
                    kind: CloudSyncRecordType.script.rawValue,
                    payload: .object(["title": .string("From Web Writer")]),
                    updatedAt: now,
                    deleted: false,
                    deviceID: "web-writer",
                    revisionSeq: 43
                )
            ],
            nextRevisionSeq: 43,
            hasMore: false,
            serverTime: now
        )
        let pullResponseBytes = try DanteCloudSyncCodec.makeEncoder().encode(expectedPullResponse)

        actor RequestRecorder {
            private(set) var lastAuthHeader: String?
            private(set) var lastBodyString: String?
            private(set) var lastPullQuery: String?
            func record(request: URLRequest) {
                lastAuthHeader = request.value(forHTTPHeaderField: "Authorization")
                if request.httpMethod == "POST", let body = request.httpBody {
                    lastBodyString = String(data: body, encoding: .utf8)
                } else if request.httpMethod == "GET" {
                    lastPullQuery = request.url?.query
                }
            }
        }
        let recorder = RequestRecorder()

        let transport = DanteCloudSyncTransport(
            backend: .danteCloud(orgID: "org_studio_01", workspaceID: "ws_studio_01"),
            endpointOrigin: "https://api.usedante.app",
            accessToken: "es256_session_token_abc",
            httpExecutor: { request in
                await recorder.record(request: request)
                let url = request.url ?? URL(string: "https://api.usedante.app/v1/sync")!
                let httpResp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                if request.httpMethod == "GET" {
                    return (pullResponseBytes, httpResp)
                }
                return (pushResponseBytes, httpResp)
            }
        )

        try await transport.enqueueMutation(
            CloudSyncRecordMutation(
                recordType: .script,
                recordID: "script-01",
                payloadJSON: "{\"title\":\"Episode 14\"}",
                baseRevisionSeq: 10,
                clientUpdatedAt: now,
                idempotencyKey: "idem-ep14-1"
            )
        )

        let syncResult = try await transport.syncOnce(deviceID: "macbook-pro-m4")
        XCTAssertEqual(syncResult.nextRevisionSeq, 42)
        XCTAssertEqual(syncResult.savedIDs, ["script-01"])

        let authHeader = await recorder.lastAuthHeader
        let bodyJSON = await recorder.lastBodyString ?? ""
        XCTAssertEqual(authHeader, "Bearer es256_session_token_abc")
        // Verify exact Go `backend/internal/sync.PushRequest` wire schema (`DisallowUnknownFields`)
        XCTAssertTrue(bodyJSON.contains("\"records\":["))
        XCTAssertTrue(bodyJSON.contains("\"id\":\"script-01\""))
        XCTAssertTrue(bodyJSON.contains("\"kind\":\"script\""))
        XCTAssertTrue(bodyJSON.contains("\"payload\":{\"title\":\"Episode 14\"}"))
        XCTAssertTrue(bodyJSON.contains("\"deviceId\":\"macbook-pro-m4\""))
        XCTAssertTrue(bodyJSON.contains("\"revisionSeq\":10"))

        let pullResult = try await transport.pullChanges(limit: 100)
        XCTAssertEqual(pullResult.nextRevisionSeq, 43)
        XCTAssertEqual(pullResult.records.first?.id, "script-remote")
        let pullQuery = await recorder.lastPullQuery
        XCTAssertEqual(pullQuery, "since=42&limit=100")

        let outboxAfterSync = await transport.outbox
        XCTAssertEqual(outboxAfterSync.pendingCount, 0)
        XCTAssertEqual(outboxAfterSync.lastSyncedRevisionSeq, 43)

        // Enterprise NDA policy blocks thumbnail/media uploads locally BEFORE network transmission
        await transport.updateNDAPolicy(.strictNDA(orgName: "NDA Corp", policyHash: String(repeating: "f", count: 64)))
        try await transport.enqueueMutation(
            CloudSyncRecordMutation(
                recordType: .thumbnail,
                recordID: "thumb-01",
                payloadJSON: "{\"url\":\"local-thumb\"}",
                clientUpdatedAt: now
            )
        )
        do {
            _ = try await transport.syncOnce(deviceID: "macbook-pro-m4")
            XCTFail("Expected NDA policy to block thumbnail upload before network transmission")
        } catch DanteCloudSyncError.ndaLocalOnlyMediaBlocked(let recordID) {
            XCTAssertEqual(recordID, "thumb-01")
        }

        // Logout clears token and pauses sync without deleting local data
        let logoutDisposition = await transport.logout()
        XCTAssertTrue(logoutDisposition.authTokenCleared)
        XCTAssertFalse(logoutDisposition.localScriptsDeleted)
        XCTAssertFalse(logoutDisposition.localFilesDeleted)
        let hasToken = await transport.hasActiveAccessToken()
        XCTAssertFalse(hasToken)

        do {
            _ = try await transport.syncOnce(deviceID: "macbook-pro-m4")
            XCTFail("Expected signed-out transport to refuse sync")
        } catch DanteCloudSyncError.syncPausedSignedOut {
            // expected
        }
    }

    // MARK: - 6. Phase 5: Enterprise NDA Policy Enforcement

    func testEnterpriseNDAPolicyEnforcesLocalOnlyMediaBlocksR2AndGatesHostedAI() throws {
        let sha = String(repeating: "a", count: 64)
        let ndaPolicy = EnterpriseNDAPolicy(
            enforceLocalOnlyMedia: true,
            allowHostedAI: true, // Even if misconfigured true, enforceLocalOnlyMedia fails closed!
            orgName: "Apex Film Studios",
            policyHash: sha
        )

        XCTAssertFalse(ndaPolicy.isCloudSpeechPermitted)
        XCTAssertEqual(ndaPolicy.requiredSpeechMode, .localOfflineGGUF)
        XCTAssertFalse(ndaPolicy.isCloudAssetUploadPermitted)
        XCTAssertFalse(ndaPolicy.isHostedAIProxyPermitted)
        XCTAssertTrue(ndaPolicy.hasCanonicalSHA256Hash)
        XCTAssertEqual(ndaPolicy.shieldStatusLabel, "NDA Shield Active · Local-Only Media")
        XCTAssertTrue(ndaPolicy.complianceAuditSummary.contains("Apex Film Studios"))
        XCTAssertTrue(ndaPolicy.complianceAuditSummary.contains("speech=local-only-gguf"))
        XCTAssertTrue(ndaPolicy.complianceAuditSummary.contains("r2_uploads=blocked"))
        XCTAssertTrue(ndaPolicy.complianceAuditSummary.contains("hosted_ai=blocked"))

        XCTAssertFalse(ndaPolicy.evaluate(.cloudSpeechRecognition).isPermitted)
        XCTAssertFalse(ndaPolicy.evaluate(.cloudAssetUpload).isPermitted)
        XCTAssertFalse(ndaPolicy.evaluate(.hostedAIProxy).isPermitted)

        // Standard cloud policy with hosted AI disabled
        let noAIPolicy = EnterpriseNDAPolicy(
            enforceLocalOnlyMedia: false,
            allowHostedAI: false,
            orgName: "Creator Collective",
            policyHash: "policy-v2"
        )
        XCTAssertTrue(noAIPolicy.isCloudSpeechPermitted)
        XCTAssertEqual(noAIPolicy.requiredSpeechMode, .userSelectable)
        XCTAssertTrue(noAIPolicy.isCloudAssetUploadPermitted)
        XCTAssertFalse(noAIPolicy.isHostedAIProxyPermitted)
        XCTAssertEqual(noAIPolicy.shieldStatusLabel, "Org Policy · Hosted AI Disabled")

        // Standard cloud policy with hosted AI allowed
        let openPolicy = EnterpriseNDAPolicy.standardDefault
        XCTAssertTrue(openPolicy.isCloudSpeechPermitted)
        XCTAssertTrue(openPolicy.isCloudAssetUploadPermitted)
        XCTAssertTrue(openPolicy.isHostedAIProxyPermitted)
        XCTAssertEqual(openPolicy.shieldStatusLabel, "Standard Cloud Policy")

        // Verify snake_case JSON schema round-trip
        let encoded = try JSONEncoder().encode(ndaPolicy)
        let rawJSON = String(data: encoded, encoding: .utf8) ?? ""
        XCTAssertTrue(rawJSON.contains("\"enforce_local_only_media\":true"))
        XCTAssertTrue(rawJSON.contains("\"allow_hosted_ai\":true"))
        XCTAssertTrue(rawJSON.contains("\"org_name\":\"Apex Film Studios\""))
        XCTAssertTrue(rawJSON.contains("\"policy_hash\":\"\(sha)\""))

        let decoded = try JSONDecoder().decode(EnterpriseNDAPolicy.self, from: encoded)
        XCTAssertEqual(decoded, ndaPolicy)
    }

    // MARK: - 7. Phase 5: Better Auth RFC 8628 Device Auth Client & State Machine

    func testBetterAuthDeviceAuthEndpointValidatorPinsCreatorsOriginAndBlocksPhishing() {
        XCTAssertEqual(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                path: "/api/auth/device/code"
            )?.absoluteString,
            "https://creators.usedante.app/api/auth/device/code"
        )
        XCTAssertEqual(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                origin: "https://creators.usedante.app:443",
                path: "/api/auth/device/token"
            )?.absoluteString,
            "https://creators.usedante.app:443/api/auth/device/token"
        )

        // Must reject other hosts (even api.usedante.app!), non-device paths, traversal, SSRF, userinfo
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                origin: "https://api.usedante.app",
                path: "/api/auth/device/code"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                origin: "https://evil.example",
                path: "/api/auth/device/code"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                origin: "http://creators.usedante.app",
                path: "/api/auth/device/code"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                origin: "https://creators.usedante.app:8443",
                path: "/api/auth/device/code"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                origin: "https://user:pass@creators.usedante.app",
                path: "/api/auth/device/code"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                origin: "https://169.254.169.254",
                path: "/api/auth/device/code"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                origin: "https://creators.usedante.app",
                path: "/api/auth/device/../admin"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                origin: "https://creators.usedante.app",
                path: "/api/auth/device/%2e%2e/admin"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                origin: "https://creators.usedante.app",
                path: "/api/v1/sync/delta"
            )
        )

        // Verification URI allowlist blocks phishing redirects while accepting /app/security and /handoff/device
        XCTAssertEqual(
            BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                "https://creators.usedante.app/app/security"
            )?.absoluteString,
            "https://creators.usedante.app/app/security"
        )
        XCTAssertEqual(
            BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                "https://creators.usedante.app/handoff/device"
            )?.absoluteString,
            "https://creators.usedante.app/handoff/device"
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                "https://phishing.example/app/security"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                "https://creators.usedante.app/open-redirect"
            )
        )
    }

    func testBetterAuthDeviceClientHandlesRFC8628LifecycleSlowDownDenialExpiryAndRedaction() async throws {
        let start = Date(timeIntervalSince1970: 1_735_100_000)

        // 1. State machine transitions (pending -> slow_down +5s -> approved)
        var machine = BetterAuthDeviceAuthStateMachine()
        XCTAssertEqual(machine.state, .idle)

        let codeResp = DeviceAuthCodeResponse(
            deviceCode: "dev_code_998877",
            userCode: "AB3-K9Q",
            verificationURI: "https://creators.usedante.app/app/security",
            expiresIn: 600,
            interval: 5
        )
        XCTAssertEqual(codeResp.normalizedUserCode, "AB3K9Q")

        let awaiting = try machine.beginAuthorization(response: codeResp, now: start)
        guard case .awaitingUserApproval(_, let code, let uri, _, let interval) = awaiting else {
            return XCTFail("Expected awaitingUserApproval state")
        }
        XCTAssertEqual(code, "AB3K9Q")
        XCTAssertEqual(uri.absoluteString, "https://creators.usedante.app/app/security")
        XCTAssertEqual(interval, 5)

        // authorization_pending keeps interval unchanged
        let afterPending = machine.applyPollResult(.authorizationPending, now: start.addingTimeInterval(5))
        if case .awaitingUserApproval(_, _, _, _, let pendingInterval) = afterPending {
            XCTAssertEqual(pendingInterval, 5)
        } else {
            XCTFail("Expected awaitingUserApproval after authorizationPending")
        }

        // slow_down MUST increase interval by at least +5 seconds (RFC 8628 §3.5)
        let afterSlowDown = machine.applyPollResult(.slowDown(newIntervalSeconds: 10), now: start.addingTimeInterval(10))
        if case .awaitingUserApproval(_, _, _, _, let slowedInterval) = afterSlowDown {
            XCTAssertEqual(slowedInterval, 10)
        } else {
            XCTFail("Expected awaitingUserApproval with increased interval after slowDown")
        }

        // Approval transitions cleanly to .authorized and redacts accessToken in description
        let session = BetterAuthSessionEnvelope(
            accessToken: "dante_secret_access_token_xyz123",
            tokenType: "Bearer",
            expiresIn: 3600,
            sessionID: "sess_01",
            user: BetterAuthUserSummary(id: "usr_01", email: "creator@usedante.app", name: "Dana"),
            orgID: "org_01",
            workspaceID: "ws_01"
        )
        XCTAssertFalse(session.description.contains("dante_secret_access_token_xyz123"))
        XCTAssertTrue(session.description.contains("<redacted>"))

        let authorized = machine.applyPollResult(.approved(session), now: start.addingTimeInterval(20))
        XCTAssertEqual(authorized, .authorized(session))

        // 2. Wall-clock expiration & access_denied branches
        var deniedMachine = BetterAuthDeviceAuthStateMachine()
        try deniedMachine.beginAuthorization(response: codeResp, now: start)
        XCTAssertEqual(deniedMachine.applyPollResult(.accessDenied, now: start.addingTimeInterval(15)), .denied)

        var expiredMachine = BetterAuthDeviceAuthStateMachine()
        try expiredMachine.beginAuthorization(response: codeResp, now: start)
        XCTAssertEqual(
            expiredMachine.applyPollResult(.authorizationPending, now: start.addingTimeInterval(601)),
            .expired
        )

        // 3. Phishing verification_uri rejected by state machine
        var phishingMachine = BetterAuthDeviceAuthStateMachine()
        let phishingResp = DeviceAuthCodeResponse(
            deviceCode: "dev_bad",
            userCode: "ZZ99AA",
            verificationURI: "https://evil.example/app/security",
            expiresIn: 300,
            interval: 5
        )
        XCTAssertThrowsError(try phishingMachine.beginAuthorization(response: phishingResp, now: start))

        // 4. End-to-end BetterAuthDeviceClient actor wire round-trip
        actor StepScript {
            private var pollAttempt = 0
            func nextPollResponse(url: URL) -> (Data, HTTPURLResponse) {
                pollAttempt += 1
                if pollAttempt == 1 {
                    let body = Data("{\"error\":\"authorization_pending\"}".utf8)
                    let resp = HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!
                    return (body, resp)
                }
                if pollAttempt == 2 {
                    let body = Data("{\"error\":\"slow_down\"}".utf8)
                    let resp = HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!
                    return (body, resp)
                }
                let body = Data("""
                {"access_token":"tok_approved_999","token_type":"Bearer","expires_in":3600,"session_id":"sess_99","org_id":"org_acme","workspace_id":"ws_main"}
                """.utf8)
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (body, resp)
            }
        }
        let script = StepScript()

        let client = BetterAuthDeviceClient(
            origin: "https://creators.usedante.app",
            httpExecutor: { request in
                let url = request.url ?? URL(string: "https://creators.usedante.app/api/auth/device/code")!
                if url.path == "/api/auth/device/code" {
                    let body = Data("""
                    {"device_code":"dev_wire_01","user_code":"DAN-42X","verification_uri":"https://creators.usedante.app/app/security","expires_in":600,"interval":5}
                    """.utf8)
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (body, resp)
                }
                return await script.nextPollResponse(url: url)
            }
        )

        let requested = try await client.requestDeviceCode(now: start)
        XCTAssertEqual(requested.normalizedUserCode, "DAN42X")

        let poll1 = try await client.pollTokenOnce(deviceCode: requested.deviceCode, now: start.addingTimeInterval(5))
        XCTAssertEqual(poll1, .authorizationPending)

        let poll2 = try await client.pollTokenOnce(deviceCode: requested.deviceCode, now: start.addingTimeInterval(10))
        XCTAssertEqual(poll2, .slowDown(newIntervalSeconds: 10))

        let poll3 = try await client.pollTokenOnce(deviceCode: requested.deviceCode, now: start.addingTimeInterval(20))
        guard case .approved(let approvedSession) = poll3 else {
            return XCTFail("Expected approved session on third poll")
        }
        XCTAssertEqual(approvedSession.accessToken, "tok_approved_999")
        XCTAssertEqual(approvedSession.orgID, "org_acme")
        XCTAssertEqual(approvedSession.workspaceID, "ws_main")

        let finalState = await client.currentState()
        XCTAssertEqual(finalState, .authorized(approvedSession))
    }

    // MARK: - 8. Phase 5 Hardening: Reentrancy, Firewall, Recursive NDA, Verification URI, Redaction & Redirects

    func testCloudSyncActorReentrancyLogoutDuringInFlightSyncDiscardsStaleResponseAndKeepsCursorZero() async throws {
        actor InFlightGate {
            private var enteredContinuation: CheckedContinuation<Void, Never>?
            private var releaseContinuation: CheckedContinuation<Void, Never>?
            private var hasEntered = false
            private var isReleased = false

            func markEnteredAndWaitForRelease() async {
                hasEntered = true
                enteredContinuation?.resume()
                enteredContinuation = nil
                if !isReleased {
                    await withCheckedContinuation { cont in
                        releaseContinuation = cont
                    }
                }
            }

            func waitUntilEntered() async {
                if !hasEntered {
                    await withCheckedContinuation { cont in
                        enteredContinuation = cont
                    }
                }
            }

            func release() {
                isReleased = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }
        }

        let gate = InFlightGate()
        let staleResponse = CloudSyncDeltaResponse(
            savedIDs: ["script-inflight"],
            serverWinners: [],
            nextRevisionSeq: 99
        )
        let staleBytes = try DanteCloudSyncCodec.makeEncoder().encode(staleResponse)

        let transport = DanteCloudSyncTransport(
            backend: .danteCloud(orgID: "org_reentry", workspaceID: "ws_reentry"),
            endpointOrigin: "https://api.usedante.app",
            accessToken: "session_token_reentry",
            httpExecutor: { request in
                await gate.markEnteredAndWaitForRelease()
                let url = request.url ?? URL(string: "https://api.usedante.app/v1/sync")!
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (staleBytes, resp)
            }
        )

        try await transport.enqueueMutation(
            CloudSyncRecordMutation(
                recordType: .script,
                recordID: "script-inflight",
                payloadJSON: "{\"title\":\"Local Draft\"}",
                idempotencyKey: "idem-inflight-1"
            )
        )

        let syncTask = Task {
            try await transport.syncOnce(deviceID: "mac-studio-01")
        }

        await gate.waitUntilEntered()
        // Logout while syncOnce() is suspended in httpExecutor
        _ = await transport.logout()
        await gate.release()

        do {
            _ = try await syncTask.value
            XCTFail("Expected in-flight syncOnce() to discard stale response after logout()")
        } catch DanteCloudSyncError.staleSessionResponse {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let outboxAfter = await transport.outbox
        XCTAssertEqual(outboxAfter.state, .pausedSignedOut)
        XCTAssertEqual(outboxAfter.lastSyncedRevisionSeq, 0, "Stale sync response MUST NOT advance revision cursor after logout")
        XCTAssertEqual(outboxAfter.pendingCount, 1, "Stale sync response MUST NOT drop preserved local mutation")
    }

    func testBetterAuthActorReentrancyResetDuringInFlightPollDiscardsStaleToken() async throws {
        actor PollGate {
            private var enteredContinuation: CheckedContinuation<Void, Never>?
            private var releaseContinuation: CheckedContinuation<Void, Never>?
            private var hasEntered = false
            private var isReleased = false

            func enterAndWait() async {
                hasEntered = true
                enteredContinuation?.resume()
                enteredContinuation = nil
                if !isReleased {
                    await withCheckedContinuation { cont in
                        releaseContinuation = cont
                    }
                }
            }

            func waitForEntry() async {
                if !hasEntered {
                    await withCheckedContinuation { cont in
                        enteredContinuation = cont
                    }
                }
            }

            func release() {
                isReleased = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }
        }

        let gate = PollGate()
        let start = Date(timeIntervalSince1970: 1_735_200_000)

        let client = BetterAuthDeviceClient(
            origin: "https://creators.usedante.app",
            httpExecutor: { request in
                let url = request.url ?? URL(string: "https://creators.usedante.app/api/auth/device/code")!
                if url.path == "/api/auth/device/code" {
                    let body = Data("""
                    {"device_code":"dev_race_01","user_code":"RAC-E01","verification_uri":"https://creators.usedante.app/app/security","expires_in":600,"interval":5}
                    """.utf8)
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (body, resp)
                }
                await gate.enterAndWait()
                let body = Data("""
                {"access_token":"stale_token_must_discard","token_type":"Bearer","expires_in":3600}
                """.utf8)
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (body, resp)
            }
        )

        let codeResp = try await client.requestDeviceCode(now: start)
        let pollTask = Task {
            try await client.pollTokenOnce(deviceCode: codeResp.deviceCode, now: start.addingTimeInterval(5))
        }

        await gate.waitForEntry()
        // Reset client while pollTokenOnce() is suspended in httpExecutor
        await client.reset()
        await gate.release()

        do {
            _ = try await pollTask.value
            XCTFail("Expected in-flight pollTokenOnce() to discard stale token after reset()")
        } catch BetterAuthDeviceAuthError.staleSessionResponse {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let stateAfter = await client.currentState()
        XCTAssertEqual(stateAfter, .idle, "Stale poll response MUST NOT transition reset client to .authorized")
    }

    func testSecretFirewallDetectsDanteKeysAndRawJWTsAndNDABlocksNestedMediaKeysOnScriptRecords() async throws {
        // 1. Dante scoped API key (`dante_[A-Za-z0-9_-]{16,}`)
        let danteKeyPrefix = "dante_"
        let danteKeyPayload = "{\"key\":\"\(danteKeyPrefix)liveKey9876543210abcd\"}"
        let danteHits = CloudSyncSecretFirewall.scan(text: danteKeyPayload)
        XCTAssertEqual(danteHits.map(\.kind), [.danteAPIKey])

        // 2. Raw JWT (`eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}`)
        let jwtPart1 = "eyJhbGciOiJFUzI1NiJ9"
        let jwtPart2 = "eyJzdWIiOiJ1c2VyXzAxIn0"
        let jwtPart3 = "c2lnbmF0dXJlMTIzNDU2"
        let rawJWT = "\(jwtPart1).\(jwtPart2).\(jwtPart3)"
        let jwtHits = CloudSyncSecretFirewall.scan(text: "{\"session\":\"\(rawJWT)\"}")
        XCTAssertEqual(jwtHits.map(\.kind), [.jwtToken])

        // 3. Direct CloudSyncJSONValue wire record scanning (no lossy JSON re-encoding of `/`)
        let wireWithSlashBearer = CloudSyncWireRecord(
            id: "rec-slash",
            kind: CloudSyncRecordType.script.rawValue,
            payload: .object([
                "nested": .array([
                    .object(["header": .string("Bearer abc12345/def67890==")])
                ])
            ]),
            updatedAt: Date()
        )
        let wireHits = CloudSyncSecretFirewall.scan(record: wireWithSlashBearer)
        XCTAssertEqual(wireHits.map(\.kind), [.bearerToken])

        // 4. Recursive client-side NDA enforcement blocks restricted media keys inside `.script` records BEFORE I/O
        actor CallCounter {
            private(set) var count = 0
            func bump() { count += 1 }
        }
        let counter = CallCounter()
        let strictNDA = EnterpriseNDAPolicy.strictNDA(
            orgName: "Restricted NDA Studios",
            policyHash: String(repeating: "c", count: 64)
        )
        XCTAssertTrue(strictNDA.localOnlyNDAMode)

        let restrictedKeys = [
            "thumbnailBase64",
            "audioData",
            "videoData",
            "mediaBytes",
            "thumbnailBytes",
            "rawAudio",
            "rawVideo",
            "mediaBase64",
            "audioBase64",
            "videoBase64"
        ]

        for restrictedKey in restrictedKeys {
            let transport = DanteCloudSyncTransport(
                backend: .danteCloud(orgID: "org_nda", workspaceID: "ws_nda"),
                endpointOrigin: "https://api.usedante.app",
                ndaPolicy: strictNDA,
                accessToken: "valid_nda_token",
                httpExecutor: { request in
                    await counter.bump()
                    let resp = HTTPURLResponse(
                        url: request.url ?? URL(string: "https://api.usedante.app/v1/sync")!,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: nil
                    )!
                    return (Data(), resp)
                }
            )

            let nestedJSON = "{\"title\":\"NDA Script\",\"packaging\":{\"attachments\":[{\"\(restrictedKey)\":\"AAAA\"}]}}"
            try await transport.enqueueMutation(
                CloudSyncRecordMutation(
                    recordType: .script,
                    recordID: "script-nda-\(restrictedKey)",
                    payloadJSON: nestedJSON
                )
            )

            do {
                _ = try await transport.syncOnce(deviceID: "mac-nda-01")
                XCTFail("Expected NDA policy to block nested restricted media key `\(restrictedKey)` on .script record")
            } catch DanteCloudSyncError.ndaLocalOnlyMediaBlocked(let blockedID) {
                XCTAssertEqual(blockedID, "script-nda-\(restrictedKey)")
            }
        }

        let dispatchedCalls = await counter.count
        XCTAssertEqual(dispatchedCalls, 0, "NDA media key enforcement MUST block locally before any HTTP I/O")

        // 5. markAcked with nil ackedIdempotencyKeys matches by BOTH (recordType, recordID)
        var outbox = CloudSyncOfflineOutbox()
        try outbox.enqueue(
            CloudSyncRecordMutation(
                recordType: .script,
                recordID: "shared-id-1",
                payloadJSON: "{\"title\":\"Script\"}",
                idempotencyKey: "k-script"
            )
        )
        try outbox.enqueue(
            CloudSyncRecordMutation(
                recordType: .project,
                recordID: "shared-id-1",
                payloadJSON: "{\"name\":\"Project\"}",
                idempotencyKey: "k-project"
            )
        )

        // Without recordType or idempotency keys, fails closed and drops nothing
        outbox.markAcked(recordIDs: ["shared-id-1"], ackedIdempotencyKeys: nil, latestRevisionSeq: 3)
        XCTAssertEqual(outbox.pendingCount, 2)
        XCTAssertEqual(outbox.lastSyncedRevisionSeq, 3)

        // Matching by explicit (recordType, recordID) drops ONLY .script and preserves .project
        outbox.markAcked(
            recordKeys: [CloudSyncRecordKey(recordType: .script, recordID: "shared-id-1")],
            ackedIdempotencyKeys: nil,
            latestRevisionSeq: 4
        )
        XCTAssertEqual(outbox.pendingCount, 1)
        XCTAssertEqual(outbox.pendingMutations.first?.recordType, .project)
        XCTAssertEqual(outbox.pendingMutations.first?.recordID, "shared-id-1")
    }

    func testBetterAuthRejectsVerificationURICompletePhishingDoubleEncodingAndRedactsDeviceCode() async throws {
        let start = Date(timeIntervalSince1970: 1_735_300_000)

        // 1. Reject %25 double-encoded tokens, arbitrary prefix bypasses, and out-of-range loopback ports
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceEndpointURL(
                origin: "https://creators.usedante.app",
                path: "/api/auth/device/%252e%252e/admin"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceURLString(
                "https://creators.usedante.app/api/auth/device/%252fcode"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceURLString(
                "http://127.0.0.1:0/api/auth/device/code",
                allowLoopbackForTesting: true
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedDeviceURLString(
                "http://127.0.0.1:70000/api/auth/device/code",
                allowLoopbackForTesting: true
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                "https://creators.usedante.app/app/security/evil-redirect"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                "https://creators.usedante.app/device/%252e%252e/phish"
            )
        )
        XCTAssertNil(
            BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                "http://127.0.0.1:0/app/security",
                allowLoopbackForTesting: true
            )
        )
        XCTAssertNotNil(
            BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                "https://creators.usedante.app/app/security?user_code=AB3K9Q"
            )
        )

        // 2. beginAuthorization rejects malicious verificationURIComplete even when verificationURI is valid
        var phishingCompleteMachine = BetterAuthDeviceAuthStateMachine()
        let maliciousCompleteResp = DeviceAuthCodeResponse(
            deviceCode: "dev_secret_phish_123",
            userCode: "AB3-K9Q",
            verificationURI: "https://creators.usedante.app/app/security",
            verificationURIComplete: "https://evil.example/app/security?user_code=AB3K9Q",
            expiresIn: 600,
            interval: 5
        )
        XCTAssertThrowsError(try phishingCompleteMachine.beginAuthorization(response: maliciousCompleteResp, now: start)) { error in
            XCTAssertEqual(error as? BetterAuthDeviceAuthError, .invalidVerificationURI)
        }

        // Valid verificationURIComplete succeeds
        var validMachine = BetterAuthDeviceAuthStateMachine()
        let validResp = DeviceAuthCodeResponse(
            deviceCode: "dev_secret_raw_98765",
            userCode: "AB3-K9Q",
            verificationURI: "https://creators.usedante.app/app/security",
            verificationURIComplete: "https://creators.usedante.app/app/security?user_code=AB3K9Q",
            expiresIn: 600,
            interval: 5
        )
        let state = try validMachine.beginAuthorization(response: validResp, now: start)

        // 3. deviceCode MUST be redacted in String(describing:) and String(reflecting:) on response & state
        let respDesc = String(describing: validResp)
        let respDebug = String(reflecting: validResp)
        XCTAssertFalse(respDesc.contains("dev_secret_raw_98765"))
        XCTAssertFalse(respDebug.contains("dev_secret_raw_98765"))
        XCTAssertTrue(respDesc.contains("<redacted>"))

        let stateDesc = String(describing: state)
        let stateDebug = String(reflecting: state)
        XCTAssertFalse(stateDesc.contains("dev_secret_raw_98765"))
        XCTAssertFalse(stateDebug.contains("dev_secret_raw_98765"))
        XCTAssertTrue(stateDesc.contains("<redacted>"))

        // 4. slow_down backoff caps at 60s and pollUntilAuthorized honors cancellation
        var capMachine = BetterAuthDeviceAuthStateMachine()
        let highIntervalResp = DeviceAuthCodeResponse(
            deviceCode: "dev_cap_01",
            userCode: "CAP-060",
            verificationURI: "https://creators.usedante.app/app/security",
            expiresIn: 600,
            interval: 58
        )
        _ = try capMachine.beginAuthorization(response: highIntervalResp, now: start)
        let cappedState = capMachine.applyPollResult(.slowDown(newIntervalSeconds: 120), now: start.addingTimeInterval(5))
        if case .awaitingUserApproval(_, _, _, _, let interval) = cappedState {
            XCTAssertEqual(interval, 60, "slow_down backoff MUST be capped at 60s")
        } else {
            XCTFail("Expected awaitingUserApproval state")
        }

        // 5. NoRedirectURLSessionDelegate fails closed by returning nil on 302 redirection callback
        let delegate = NoRedirectURLSessionDelegate()
        let session = NoRedirectURLSessionDelegate.makeEphemeralSession(delegate: delegate)
        defer { session.invalidateAndCancel() }
        let redirectURL = URL(string: "https://evil.example/steal-token")!
        let dummyTask = session.dataTask(with: URL(string: "https://api.usedante.app/v1/sync")!)
        let redirectResponse = HTTPURLResponse(
            url: URL(string: "https://api.usedante.app/v1/sync")!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: ["Location": redirectURL.absoluteString]
        )!
        let redirectedRequest: URLRequest? = await withCheckedContinuation { cont in
            delegate.urlSession(
                session,
                task: dummyTask,
                willPerformHTTPRedirection: redirectResponse,
                newRequest: URLRequest(url: redirectURL)
            ) { nextRequest in
                cont.resume(returning: nextRequest)
            }
        }
        XCTAssertNil(redirectedRequest, "NoRedirectURLSessionDelegate MUST return nil to block HTTP 3xx redirects")
    }

    func testBetterAuthPollUntilAuthorizedHonorsCancellationBackoffCapAndDeadline() async throws {
        let start = Date(timeIntervalSince1970: 1_735_400_000)

        actor SleepRecorder {
            private(set) var recordedDelays: [TimeInterval] = []
            func append(_ delay: TimeInterval) { recordedDelays.append(delay) }
        }
        actor PollSequence {
            private var attempts = 0
            func next(url: URL) -> (Data, HTTPURLResponse) {
                attempts += 1
                if attempts == 1 {
                    let body = Data("{\"error\":\"slow_down\"}".utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!)
                }
                let body = Data("""
                {"access_token":"tok_polled_ok","token_type":"Bearer","expires_in":3600}
                """.utf8)
                return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }

        let sleeps = SleepRecorder()
        let sequence = PollSequence()
        let client = BetterAuthDeviceClient(
            origin: "https://creators.usedante.app",
            httpExecutor: { request in
                let url = request.url ?? URL(string: "https://creators.usedante.app/api/auth/device/code")!
                if url.path == "/api/auth/device/code" {
                    let body = Data("""
                    {"device_code":"dev_poll_loop_01","user_code":"POL-001","verification_uri":"https://creators.usedante.app/app/security","expires_in":600,"interval":58}
                    """.utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                return await sequence.next(url: url)
            }
        )

        _ = try await client.requestDeviceCode(now: start)
        let session = try await client.pollUntilAuthorized(
            maxAttempts: 5,
            initialPollDelaySeconds: 0,
            nowProvider: { start.addingTimeInterval(10) },
            sleepImpl: { delay in
                await sleeps.append(delay)
            }
        )
        XCTAssertEqual(session.accessToken, "tok_polled_ok")
        let recorded = await sleeps.recordedDelays
        XCTAssertEqual(recorded, [60], "slow_down backoff delay MUST be capped at 60 seconds")

        // Cooperative cancellation check: pre-cancelled Task immediately throws CancellationError
        _ = try await client.requestDeviceCode(now: start)
        let cancelledTask = Task { () throws -> BetterAuthSessionEnvelope in
            try await client.pollUntilAuthorized(
                maxAttempts: 5,
                nowProvider: { start.addingTimeInterval(10) },
                sleepImpl: { _ in
                    throw CancellationError()
                }
            )
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected pollUntilAuthorized to honor cooperative Task cancellation")
        } catch is CancellationError {
            // expected
        }
    }

    // MARK: - 8. Dante Cloud Keychain Store, Redaction & Settings Integration

    func testInMemoryDanteCloudTokenStoreRoundTripOverwriteClearAndRedaction() throws {
        let store = InMemoryDanteCloudTokenStore()
        XCTAssertFalse(store.hasStoredSession())
        XCTAssertNil(try store.loadSession())

        let accessSecret = "dante_session_access_secret_value_01"
        let refreshSecret = "dante_session_refresh_secret_value_02"
        let expiry = Date().addingTimeInterval(3600)

        let sessionV1 = DanteCloudAuthSession(
            accessToken: accessSecret,
            refreshToken: refreshSecret,
            userEmail: "creator@usedante.app",
            orgID: "org_studio_alpha",
            expiresAt: expiry
        )

        // CustomStringConvertible & CustomDebugStringConvertible MUST redact both tokens
        let desc = String(describing: sessionV1)
        let debugDesc = String(reflecting: sessionV1)
        XCTAssertTrue(desc.contains("accessToken=<redacted>"))
        XCTAssertTrue(desc.contains("refreshToken=<redacted>"))
        XCTAssertFalse(desc.contains(accessSecret))
        XCTAssertFalse(desc.contains(refreshSecret))
        XCTAssertTrue(debugDesc.contains("accessToken=<redacted>"))
        XCTAssertTrue(debugDesc.contains("refreshToken=<redacted>"))
        XCTAssertFalse(debugDesc.contains(accessSecret))
        XCTAssertFalse(debugDesc.contains(refreshSecret))

        // Save & round-trip
        try store.saveSession(sessionV1)
        XCTAssertTrue(store.hasStoredSession())
        XCTAssertEqual(try store.loadSession(), sessionV1)
        XCTAssertFalse(sessionV1.isExpired(at: expiry.addingTimeInterval(-1)))
        XCTAssertTrue(sessionV1.isExpired(at: expiry))

        // Overwrite with a fresh session built from BetterAuthSessionEnvelope
        let envelope = BetterAuthSessionEnvelope(
            accessToken: "dante_session_access_secret_v2",
            expiresIn: 3600,
            user: BetterAuthUserSummary(id: "usr_42", email: "producer@usedante.app", name: "Producer"),
            orgID: "org_studio_beta"
        )
        let now = Date(timeIntervalSince1970: 1_760_001_000)
        let sessionV2 = DanteCloudAuthSession(envelope: envelope, now: now)
        try store.saveSession(sessionV2)

        let loadedV2 = try store.loadSession()
        XCTAssertEqual(loadedV2?.accessToken, "dante_session_access_secret_v2")
        XCTAssertNil(loadedV2?.refreshToken)
        XCTAssertEqual(loadedV2?.userEmail, "producer@usedante.app")
        XCTAssertEqual(loadedV2?.orgID, "org_studio_beta")
        XCTAssertEqual(loadedV2?.expiresAt, now.addingTimeInterval(3600))
        XCTAssertFalse(String(describing: sessionV2).contains("dante_session_access_secret_v2"))

        // Clear removes stored session cleanly
        try store.clearSession()
        XCTAssertFalse(store.hasStoredSession())
        XCTAssertNil(try store.loadSession())
    }

    func testDanteCloudKeychainStoreValidationCodecAndEmptyBehaviorWithoutPrompts() throws {
        XCTAssertEqual(
            DanteCloudKeychainStore.defaultServiceName,
            "com.playbookinteractivemediallc.app.dante-cloud"
        )
        XCTAssertEqual(
            DanteCloudKeychainStore.defaultAccountName,
            "better-auth-session"
        )

        // Isolated non-existent service name avoids touching any real user Keychain item or prompting in CI
        let isolatedStore = DanteCloudKeychainStore(
            serviceName: "com.playbookinteractivemediallc.app.dante-cloud.test.\(UUID().uuidString)",
            accountName: "better-auth-session-ci"
        )

        // Invalid sessions MUST fail validation before calling Security framework APIs
        XCTAssertThrowsError(try isolatedStore.saveSession(DanteCloudAuthSession(accessToken: "   \n  "))) { error in
            guard case DanteCloudKeychainError.invalidSession = error else {
                return XCTFail("Expected DanteCloudKeychainError.invalidSession, got \(error)")
            }
        }
        XCTAssertThrowsError(try isolatedStore.saveSession(DanteCloudAuthSession(accessToken: "bad token with space"))) { error in
            guard case DanteCloudKeychainError.invalidSession = error else {
                return XCTFail("Expected DanteCloudKeychainError.invalidSession, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try isolatedStore.saveSession(
                DanteCloudAuthSession(accessToken: "valid_access_tok", refreshToken: "bad\nrefresh")
            )
        ) { error in
            guard case DanteCloudKeychainError.invalidSession = error else {
                return XCTFail("Expected DanteCloudKeychainError.invalidSession, got \(error)")
            }
        }

        // JSON codec round-trip & corrupt/empty payload error handling
        let sample = DanteCloudAuthSession(
            accessToken: "codec_access_tok_01",
            refreshToken: "codec_refresh_tok_02",
            userEmail: "studio@usedante.app",
            orgID: "org_codec_01",
            expiresAt: Date(timeIntervalSince1970: 1_760_123_456)
        )
        let encoded = try DanteCloudKeychainStore.encodeSession(sample)
        let decoded = try DanteCloudKeychainStore.decodeSession(from: encoded)
        XCTAssertEqual(decoded, sample)

        XCTAssertThrowsError(try DanteCloudKeychainStore.decodeSession(from: Data())) { error in
            guard case DanteCloudKeychainError.decodingFailed = error else {
                return XCTFail("Expected decodingFailed on empty payload, got \(error)")
            }
        }
        XCTAssertThrowsError(try DanteCloudKeychainStore.decodeSession(from: Data("not-json".utf8))) { error in
            guard case DanteCloudKeychainError.decodingFailed = error else {
                return XCTFail("Expected decodingFailed on malformed JSON, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try DanteCloudKeychainStore.decodeSession(from: Data("{\"accessToken\":\"\"}".utf8))
        ) { error in
            guard case DanteCloudKeychainError.invalidSession = error else {
                return XCTFail("Expected invalidSession on empty decoded token, got \(error)")
            }
        }

        // Non-existent item lookup & clear must report empty cleanly without interactive prompts
        XCTAssertFalse(isolatedStore.hasStoredSession())
        do {
            let loaded = try isolatedStore.loadSession()
            XCTAssertNil(loaded)
        } catch DanteCloudKeychainError.keychainFailure {
            // Acceptable on headless runners without an active Keychain session
        }
        do {
            try isolatedStore.clearSession()
        } catch DanteCloudKeychainError.keychainFailure {
            // Acceptable on headless runners without an active Keychain session
        }
    }

    func testDanteCloudSettingsDefaultsOptInPersistenceAndSearchCatalog() throws {
        let suiteName = "com.dante.tests.dantecloud.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertFalse(settings.cloudSyncEnabled, "Cloud Script Sync must be off by default (zero-cloud-by-default)")
        XCTAssertFalse(settings.enterpriseNDALocalOnly)
        XCTAssertFalse(settings.effectiveEnterpriseNDAPolicy.localOnlyNDAMode)
        XCTAssertEqual(settings.effectiveEnterpriseNDAPolicy.shieldStatusLabel, "Standard Cloud Policy")

        settings.cloudSyncEnabled = true
        settings.enterpriseNDALocalOnly = true
        XCTAssertTrue(settings.effectiveEnterpriseNDAPolicy.localOnlyNDAMode)
        XCTAssertEqual(
            settings.effectiveEnterpriseNDAPolicy.shieldStatusLabel,
            "NDA Shield Active · Local-Only Media"
        )

        let reloaded = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertTrue(reloaded.cloudSyncEnabled)
        XCTAssertTrue(reloaded.enterpriseNDALocalOnly)

        reloaded.resetToDefaults()
        XCTAssertFalse(reloaded.cloudSyncEnabled)
        XCTAssertFalse(reloaded.enterpriseNDALocalOnly)

        let cloudResults = SettingsSearchIndex.search("dante cloud device code")
        XCTAssertTrue(cloudResults.contains(where: { $0.id == "connections.danteCloud" && $0.tab == .danteCloud }))
        XCTAssertTrue(SettingsCategory.connections.tabs.contains(.danteCloud))
    }

    // MARK: - 9. Phase 5 Security Review Fixes: Verification Fragment, Sign-Out & Concurrent Keychain Safety

    func testBetterAuthVerificationURIAcceptsCanonicalDeviceAuthFragmentAndRejectsArbitraryFragments() throws {
        // Canonical verification URIs (without and with `#device-auth` anchor) MUST be accepted
        XCTAssertEqual(
            BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                "https://creators.usedante.app/app/security"
            )?.absoluteString,
            "https://creators.usedante.app/app/security"
        )
        XCTAssertEqual(
            BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                "https://creators.usedante.app/app/security#device-auth"
            )?.absoluteString,
            "https://creators.usedante.app/app/security#device-auth"
        )
        XCTAssertEqual(
            BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(
                "https://creators.usedante.app/app/security?user_code=AB3K9Q#device-auth"
            )?.absoluteString,
            "https://creators.usedante.app/app/security?user_code=AB3K9Q#device-auth"
        )

        // Arbitrary fragments, empty fragments, wrong paths, and untrusted hosts MUST still be rejected
        let rejectedURIs = [
            "https://creators.usedante.app/app/security#evil",
            "https://creators.usedante.app/app/security#",
            "https://creators.usedante.app/app/security#device-auth-extra",
            "https://creators.usedante.app/handoff/device#device-auth",
            "https://creators.usedante.app/device#device-auth",
            "https://evil.example/app/security#device-auth",
            "https://creators.usedante.app.evil.example/app/security#device-auth",
            "http://creators.usedante.app/app/security#device-auth"
        ]
        for badURI in rejectedURIs {
            XCTAssertNil(
                BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(badURI),
                "Expected validator to reject verification URI: \(badURI)"
            )
        }

        // State machine accepts `#device-auth` verification_uri end-to-end
        var machine = BetterAuthDeviceAuthStateMachine()
        let resp = DeviceAuthCodeResponse(
            deviceCode: "dev_frag_01",
            userCode: "FRG-821",
            verificationURI: "https://creators.usedante.app/app/security#device-auth",
            expiresIn: 600,
            interval: 5
        )
        let state = try machine.beginAuthorization(response: resp, now: Date(timeIntervalSince1970: 1_735_500_000))
        guard case .awaitingUserApproval(_, let userCode, let uri, _, _) = state else {
            return XCTFail("Expected awaitingUserApproval for canonical #device-auth verification URI")
        }
        XCTAssertEqual(userCode, "FRG821")
        XCTAssertEqual(uri.absoluteString, "https://creators.usedante.app/app/security#device-auth")
    }

    func testBetterAuthDeviceClientSignOutSendsAuthorizedPostAndIgnoresOfflineErrors() async {
        actor SignOutRecorder {
            private(set) var requests: [URLRequest] = []
            func append(_ request: URLRequest) { requests.append(request) }
        }
        let recorder = SignOutRecorder()

        let client = BetterAuthDeviceClient(
            origin: "https://creators.usedante.app",
            httpExecutor: { request in
                await recorder.append(request)
                let url = request.url ?? URL(string: "https://creators.usedante.app/api/auth/sign-out")!
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data("{\"success\":true}".utf8), resp)
            }
        )

        await client.signOut(accessToken: "tok_signout_test_123")

        let captured = await recorder.requests
        XCTAssertEqual(captured.count, 1)
        let req = captured[0]
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString, "https://creators.usedante.app/api/auth/sign-out")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer tok_signout_test_123")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Origin"), "https://creators.usedante.app")
        XCTAssertEqual(String(data: req.httpBody ?? Data(), encoding: .utf8), "{}")

        // Blank or header-injection tokens MUST NOT dispatch network requests
        await client.signOut(accessToken: "   \n  ")
        await client.signOut(accessToken: "bad\r\ntoken")
        let afterInvalidCount = await recorder.requests.count
        XCTAssertEqual(afterInvalidCount, 1)

        // Offline / transport errors MUST be swallowed gracefully (best-effort)
        let offlineClient = BetterAuthDeviceClient(
            origin: "https://creators.usedante.app",
            httpExecutor: { _ in
                throw URLError(.notConnectedToInternet)
            }
        )
        await offlineClient.signOut(accessToken: "tok_offline_test_456")
    }

    func testDanteCloudTokenStoresHandleConcurrentSaveLoadAndClearWithoutDataRaces() async throws {
        // 1. High-concurrency stress test on InMemoryDanteCloudTokenStore
        let memStore = InMemoryDanteCloudTokenStore()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<40 {
                group.addTask {
                    let session = DanteCloudAuthSession(
                        accessToken: "concurrent_mem_token_\(idx)",
                        userEmail: "creator\(idx)@usedante.app",
                        orgID: "org_\(idx)"
                    )
                    try memStore.saveSession(session)
                    _ = try memStore.loadSession()
                    _ = memStore.hasStoredSession()
                    if idx % 3 == 0 {
                        try memStore.clearSession()
                    }
                }
            }
            try await group.waitForAll()
        }
        try memStore.clearSession()
        XCTAssertNil(try memStore.loadSession())

        // 2. Concurrent NSLock-serialized access on an isolated DanteCloudKeychainStore
        let isolatedKeychain = DanteCloudKeychainStore(
            serviceName: "com.playbookinteractivemediallc.app.dante-cloud.concurrent.\(UUID().uuidString)",
            accountName: "better-auth-session-concurrent"
        )
        defer { try? isolatedKeychain.clearSession() }

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<16 {
                group.addTask {
                    let session = DanteCloudAuthSession(
                        accessToken: "concurrent_kc_token_\(idx)",
                        userEmail: "kc\(idx)@usedante.app"
                    )
                    do {
                        try isolatedKeychain.saveSession(session)
                        _ = try isolatedKeychain.loadSession()
                        if idx % 4 == 0 {
                            try isolatedKeychain.clearSession()
                        }
                    } catch DanteCloudKeychainError.keychainFailure {
                        // Acceptable on headless CI runners without an unlocked Keychain session
                    } catch {
                        XCTFail("Unexpected non-Keychain error under concurrent access: \(error)")
                    }
                }
            }
            await group.waitForAll()
        }
    }

    // MARK: - 10. Round 5A: Session Hydration, Go SecurityPolicy, NDA Enforcement, 429 Backoff, Keychain Expiry & Token Validation

    func testBetterAuthDeviceClientHydratesSessionAndExchangesJWTWithGracefulFallback() async throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let opaqueToken = "ba_opaque_device_tok_987654"
        let exchangedJWT = "eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ1c3JfMDEiLCJvcmdfaWQiOiJvcmdfYXBleCJ9.c2lnbmF0dXJlMTIzNDU2"

        actor RequestLog {
            private(set) var pathsAndAuth: [(String, String?)] = []
            func record(_ request: URLRequest) {
                pathsAndAuth.append((request.url?.path ?? "", request.value(forHTTPHeaderField: "Authorization")))
            }
        }
        let log = RequestLog()

        let client = BetterAuthDeviceClient(
            origin: "https://creators.usedante.app",
            httpExecutor: { request in
                await log.record(request)
                let url = request.url ?? URL(string: "https://creators.usedante.app")!
                switch url.path {
                case "/api/auth/device/code":
                    let body = Data("""
                    {"device_code":"dev_hydrate_01","user_code":"HYD-001","verification_uri":"https://creators.usedante.app/app/security","expires_in":600,"interval":5}
                    """.utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                case "/api/auth/device/token":
                    let body = Data("""
                    {"access_token":"\(opaqueToken)","token_type":"Bearer","expires_in":3600}
                    """.utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                case "/api/auth/get-session":
                    let body = Data("""
                    {
                      "user": {"id": "usr_01", "email": "director@apexstudio.tv", "name": "Alex Director"},
                      "session": {"id": "sess_hydrated_42", "activeOrganizationId": "org_apex_42"}
                    }
                    """.utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                case "/api/auth/token":
                    let body = Data("{\"token\":\"\(exchangedJWT)\"}".utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                default:
                    return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
                }
            }
        )

        let codeResp = try await client.requestDeviceCode(now: start)
        let pollResult = try await client.pollTokenOnce(deviceCode: codeResp.deviceCode, now: start.addingTimeInterval(5))
        guard case .approved(let hydratedEnvelope) = pollResult else {
            return XCTFail("Expected hydrated .approved result")
        }

        XCTAssertEqual(hydratedEnvelope.accessToken, exchangedJWT)
        XCTAssertEqual(hydratedEnvelope.refreshToken, opaqueToken)
        XCTAssertEqual(hydratedEnvelope.user?.email, "director@apexstudio.tv")
        XCTAssertEqual(hydratedEnvelope.orgID, "org_apex_42")
        XCTAssertEqual(hydratedEnvelope.sessionID, "sess_hydrated_42")

        let stored = DanteCloudAuthSession(envelope: hydratedEnvelope, now: start)
        XCTAssertEqual(stored.accessToken, exchangedJWT)
        XCTAssertEqual(stored.refreshToken, opaqueToken)
        XCTAssertEqual(stored.userEmail, "director@apexstudio.tv")
        XCTAssertEqual(stored.orgID, "org_apex_42")

        let calls = await log.pathsAndAuth
        XCTAssertTrue(calls.contains(where: { $0.0 == "/api/auth/get-session" && $0.1 == "Bearer \(opaqueToken)" }))
        XCTAssertTrue(calls.contains(where: { $0.0 == "/api/auth/token" && $0.1 == "Bearer \(opaqueToken)" }))

        // Graceful fallback when /api/auth/token is unavailable (404)
        let fallbackClient = BetterAuthDeviceClient(
            origin: "https://creators.usedante.app",
            httpExecutor: { request in
                let url = request.url ?? URL(string: "https://creators.usedante.app")!
                if url.path == "/api/auth/get-session" {
                    let body = Data("""
                    {"user":{"id":"usr_02","email":"solo@usedante.app"},"session":{"id":"sess_02","activeOrganizationId":"org_solo"}}
                    """.utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            }
        )
        let fallbackEnvelope = await fallbackClient.hydrateSession(opaqueToken: opaqueToken)
        XCTAssertEqual(fallbackEnvelope.accessToken, opaqueToken)
        XCTAssertNil(fallbackEnvelope.refreshToken)
        XCTAssertEqual(fallbackEnvelope.user?.email, "solo@usedante.app")
        XCTAssertEqual(fallbackEnvelope.orgID, "org_solo")
    }

    func testEnterpriseNDAPolicyDecodesGoSecurityPolicyAndTransportFailsClosedOffline() async throws {
        // 1. Exact Go `org.SecurityPolicy` JSON from `GET /v1/orgs/{orgId}/security`
        let goSecurityJSON = Data("""
        {
          "org_id": "org_enterprise_99",
          "enforce_local_only_media": true,
          "allow_hosted_ai": false,
          "sso_enforced": true,
          "require_mfa": true,
          "updated_at": "2026-12-13T18:30:00.123456Z"
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(EnterpriseNDAPolicy.self, from: goSecurityJSON)
        XCTAssertEqual(decoded.orgID, "org_enterprise_99")
        XCTAssertTrue(decoded.enforceLocalOnlyMedia)
        XCTAssertFalse(decoded.allowHostedAI)
        XCTAssertTrue(decoded.ssoEnforced)
        XCTAssertTrue(decoded.requireMFA)
        XCTAssertNotNil(decoded.updatedAt)
        XCTAssertEqual(decoded.orgName, "")
        XCTAssertEqual(decoded.policyHash, "")
        XCTAssertTrue(decoded.localOnlyNDAMode)
        XCTAssertEqual(decoded.requiredSpeechMode, .localOfflineGGUF)
        XCTAssertFalse(decoded.isHostedAIProxyPermitted)
        XCTAssertFalse(decoded.isCloudAssetUploadPermitted)

        // 2. DanteCloudSyncTransport.fetchOrganizationSecurityPolicy caching + fail-closed on expired cache offline
        actor OfflineSwitch {
            private(set) var isOffline = false
            private(set) var lastPath: String?
            func setOffline(_ offline: Bool) { isOffline = offline }
            func recordPath(_ path: String?) { lastPath = path }
        }
        let toggle = OfflineSwitch()
        let permissiveGoJSON = Data("""
        {
          "org_id": "org_standard_01",
          "enforce_local_only_media": false,
          "allow_hosted_ai": true,
          "sso_enforced": false,
          "require_mfa": false,
          "updated_at": "2026-12-13T18:30:00Z"
        }
        """.utf8)

        let transport = DanteCloudSyncTransport(
            backend: .danteCloud(orgID: "org_standard_01", workspaceID: "ws_01"),
            endpointOrigin: "https://api.usedante.app",
            accessToken: "valid_jwt_token_01",
            httpExecutor: { request in
                await toggle.recordPath(request.url?.path)
                if await toggle.isOffline {
                    throw URLError(.notConnectedToInternet)
                }
                let url = request.url ?? URL(string: "https://api.usedante.app/v1/orgs/org_standard_01/security")!
                return (permissiveGoJSON, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )

        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        let fetched = try await transport.fetchOrganizationSecurityPolicy(
            orgID: "org_standard_01",
            now: t0,
            cacheTTL: 300
        )
        let lastPath = await toggle.lastPath
        XCTAssertEqual(lastPath, "/v1/orgs/org_standard_01/security")
        XCTAssertFalse(fetched.enforceLocalOnlyMedia)
        XCTAssertTrue(fetched.allowHostedAI)

        // Offline while cache is still fresh (< 300s): returns cached policy
        await toggle.setOffline(true)
        let cachedWhileOffline = try await transport.fetchOrganizationSecurityPolicy(
            orgID: "org_standard_01",
            now: t0.addingTimeInterval(120),
            cacheTTL: 300
        )
        XCTAssertFalse(cachedWhileOffline.enforceLocalOnlyMedia)
        XCTAssertTrue(cachedWhileOffline.allowHostedAI)

        // Offline after cache expires (>= 300s): MUST fail closed to local-only media + no hosted AI!
        let failClosed = try await transport.fetchOrganizationSecurityPolicy(
            orgID: "org_standard_01",
            now: t0.addingTimeInterval(301),
            cacheTTL: 300
        )
        XCTAssertTrue(failClosed.enforceLocalOnlyMedia)
        XCTAssertFalse(failClosed.allowHostedAI)
        XCTAssertFalse(failClosed.isHostedAIProxyPermitted)
        XCTAssertFalse(failClosed.isCloudAssetUploadPermitted)
        let activePolicy = await transport.ndaPolicy
        XCTAssertTrue(activePolicy.enforceLocalOnlyMedia)
        XCTAssertFalse(activePolicy.allowHostedAI)

        // Invalid orgID is rejected before any network I/O
        do {
            _ = try await transport.fetchOrganizationSecurityPolicy(orgID: "../evil")
            XCTFail("Expected invalid orgID to throw invalidEndpoint")
        } catch DanteCloudSyncError.invalidEndpoint {
            // expected
        }
    }

    func testEnterpriseNDARuntimeEnforcementOnGeminiSnapshotSpeechEngineAndCloudKitMutualExclusion() throws {
        let suiteName = "com.dante.tests.nda.runtime.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        settings.geminiEnabled = true
        settings.geminiProviderMode = .hostedProxy
        settings.geminiAllowMediaUpload = true
        settings.speechEngine = .apple

        // Standard default policy permits hosted proxy, media upload, and Apple speech
        XCTAssertTrue(settings.geminiSettingsSnapshot.isEnabled)
        XCTAssertTrue(settings.geminiSettingsSnapshot.allowMediaUpload)
        XCTAssertEqual(SpeechRecognizer.effectiveSpeechEngine(for: settings), .apple)
        XCTAssertTrue(settings.iCloudSyncEnabled)
        XCTAssertFalse(settings.cloudSyncEnabled)

        // CloudKit <-> Dante Cloud mutual exclusion (P1-4)
        settings.cloudSyncEnabled = true
        XCTAssertFalse(settings.iCloudSyncEnabled, "Enabling Dante Cloud sync MUST disable iCloud CloudKit sync")
        settings.iCloudSyncEnabled = true
        XCTAssertTrue(settings.iCloudSyncEnabled)
        XCTAssertFalse(settings.cloudSyncEnabled, "Enabling iCloud CloudKit sync MUST disable Dante Cloud sync")

        // Enterprise NDA enforcement at runtime (P0-2)
        settings.enterpriseNDALocalOnly = true
        XCTAssertFalse(settings.iCloudSyncEnabled, "Enterprise NDA local-only MUST disable iCloud CloudKit sync")
        settings.iCloudSyncEnabled = true
        XCTAssertFalse(settings.iCloudSyncEnabled, "iCloud CloudKit sync MUST stay disabled while Enterprise NDA is active")

        // Hosted AI proxy is forced off and media upload is forced off
        let hostedSnapshotUnderNDA = settings.geminiSettingsSnapshot
        XCTAssertFalse(hostedSnapshotUnderNDA.isEnabled, "Enterprise NDA MUST disable hosted AI proxy")
        XCTAssertFalse(hostedSnapshotUnderNDA.allowMediaUpload, "Enterprise NDA MUST disable cloud media uploads")

        // BYOK mode under NDA still blocks media upload
        settings.geminiProviderMode = .byok
        let byokSnapshotUnderNDA = settings.geminiSettingsSnapshot
        XCTAssertTrue(byokSnapshotUnderNDA.isEnabled)
        XCTAssertFalse(byokSnapshotUnderNDA.allowMediaUpload, "Enterprise NDA MUST force allowMediaUpload = false even in BYOK mode")

        // SpeechRecognizer MUST force offline local GGUF ASR and block Apple cloud speech
        XCTAssertEqual(SpeechRecognizer.effectiveSpeechEngine(for: settings), .local)
    }

    func testBetterAuthDeviceClientHandlesHTTP429NonOAuthSlowDownAndInitialPollDelay() async throws {
        // 1. Direct parseTokenPollResponse tests for HTTP 429 without OAuth "error" JSON
        let betterAuth429Body = Data("{\"message\":\"Too many requests. Please try again later.\"}".utf8)

        let withXRetry = try BetterAuthDeviceClient.parseTokenPollResponse(
            statusCode: 429,
            data: betterAuth429Body,
            currentIntervalSeconds: 5,
            responseHeaders: ["X-Retry-After": "17"]
        )
        XCTAssertEqual(withXRetry, .slowDown(newIntervalSeconds: 17))

        let withClampedRetry = try BetterAuthDeviceClient.parseTokenPollResponse(
            statusCode: 429,
            data: betterAuth429Body,
            currentIntervalSeconds: 5,
            responseHeaders: ["Retry-After": "120"]
        )
        XCTAssertEqual(withClampedRetry, .slowDown(newIntervalSeconds: 60))

        let withoutHeader = try BetterAuthDeviceClient.parseTokenPollResponse(
            statusCode: 429,
            data: betterAuth429Body,
            currentIntervalSeconds: 10,
            responseHeaders: [:]
        )
        XCTAssertEqual(withoutHeader, .slowDown(newIntervalSeconds: 15))

        // 2. End-to-end pollUntilAuthorized: sleeps pollIntervalSeconds BEFORE attempt 0 and backs off on HTTP 429
        let start = Date(timeIntervalSince1970: 1_790_100_000)
        actor PollState {
            private var tokenPolls = 0
            private(set) var sleeps: [TimeInterval] = []
            func recordSleep(_ seconds: TimeInterval) { sleeps.append(seconds) }
            func nextTokenResponse(url: URL) -> (Data, HTTPURLResponse) {
                tokenPolls += 1
                if tokenPolls == 1 {
                    let body = Data("{\"message\":\"Too many requests\"}".utf8)
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 429,
                        httpVersion: nil,
                        headerFields: ["X-Retry-After": "12"]
                    )!
                    return (body, resp)
                }
                let body = Data("{\"access_token\":\"tok_after_429\",\"token_type\":\"Bearer\",\"expires_in\":3600}".utf8)
                return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let state = PollState()
        let client = BetterAuthDeviceClient(
            origin: "https://creators.usedante.app",
            httpExecutor: { request in
                let url = request.url ?? URL(string: "https://creators.usedante.app")!
                if url.path == "/api/auth/device/code" {
                    let body = Data("""
                    {"device_code":"dev_429_01","user_code":"RLM-429","verification_uri":"https://creators.usedante.app/app/security","expires_in":600,"interval":5}
                    """.utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                if url.path == "/api/auth/device/token" {
                    return await state.nextTokenResponse(url: url)
                }
                return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            }
        )

        _ = try await client.requestDeviceCode(now: start)
        let session = try await client.pollUntilAuthorized(
            maxAttempts: 4,
            nowProvider: { start.addingTimeInterval(5) },
            sleepImpl: { delay in
                await state.recordSleep(delay)
            }
        )
        XCTAssertEqual(session.accessToken, "tok_after_429")
        let recordedSleeps = await state.sleeps
        XCTAssertEqual(recordedSleeps, [5, 12], "Production pollUntilAuthorized MUST sleep initial interval before attempt 0 and honor X-Retry-After on 429")
    }

    func testNDARestrictedMediaKeysInlineDataURIsAndQueryStringAPIKeyFirewall() async throws {
        // 1. Go-blocked media keys normalized across snake_case and kebab-case
        let blockedKeys = [
            "media",
            "media_data",
            "media-url",
            "thumbnail",
            "thumbnail_data",
            "thumbnail-url",
            "image_data",
            "video",
            "audio",
            "recording",
            "attachment"
        ]
        for key in blockedKeys {
            XCTAssertTrue(
                EnterpriseNDAPolicy.isRestrictedMediaPayloadKey(key),
                "Expected EnterpriseNDAPolicy to restrict media key: \(key)"
            )
        }
        XCTAssertFalse(EnterpriseNDAPolicy.isRestrictedMediaPayloadKey("title"))
        XCTAssertFalse(EnterpriseNDAPolicy.isRestrictedMediaPayloadKey("scriptBody"))

        // 2. Inline data:image/, data:video/, data:audio/ URIs blocked in CloudSyncJSONValue & transport
        let inlineMediaPayloads = [
            "{\"title\":\"Hook\",\"body\":\"Check ![thumb](data:image/png;base64,iVBORw0KGgo=)\"}",
            "{\"title\":\"Clip\",\"preview\":\"data:video/mp4;base64,AAAA\"}",
            "{\"title\":\"VO\",\"sample\":\"data:audio/wav;base64,UklGRg==\"}"
        ]
        for json in inlineMediaPayloads {
            let parsed = try CloudSyncJSONValue.parse(jsonString: json)
            XCTAssertNotNil(parsed.firstRestrictedMediaKey(), "Expected inline data URI to be flagged: \(json)")
        }

        let strictNDA = EnterpriseNDAPolicy.strictNDA(orgName: "NDA Studio", policyHash: String(repeating: "d", count: 64))
        actor DispatchCounter {
            private(set) var calls = 0
            func bump() { calls += 1 }
        }
        let counter = DispatchCounter()
        let transport = DanteCloudSyncTransport(
            backend: .danteCloud(orgID: "org_nda_uri", workspaceID: "ws_nda_uri"),
            endpointOrigin: "https://api.usedante.app",
            ndaPolicy: strictNDA,
            accessToken: "valid_nda_uri_token",
            httpExecutor: { request in
                await counter.bump()
                let url = request.url ?? URL(string: "https://api.usedante.app/v1/sync")!
                return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        try await transport.enqueueMutation(
            CloudSyncRecordMutation(
                recordType: .script,
                recordID: "script-inline-img",
                payloadJSON: inlineMediaPayloads[0]
            )
        )
        do {
            _ = try await transport.syncOnce(deviceID: "mac-nda-02")
            XCTFail("Expected inline data:image/ URI to be blocked under NDA policy")
        } catch DanteCloudSyncError.ndaLocalOnlyMediaBlocked(let recordID) {
            XCTAssertEqual(recordID, "script-inline-img")
        }
        let calls = await counter.calls
        XCTAssertEqual(calls, 0, "Inline data:image/ URI MUST be blocked before any network I/O")

        // 3. Query-string API key detection matching Go security.DetectSecretRule
        let leakedURLs = [
            "https://generativelanguage.googleapis.com/v1/models?key=secret_abc123",
            "https://example.com/endpoint?foo=bar&key=secret_xyz789",
            "https://example.com/endpoint?api_key=my_api_secret_01",
            "https://example.com/endpoint?apikey=my_api_secret_02",
            "https://example.com/endpoint?access_token=tok_secret_999"
        ]
        for leaked in leakedURLs {
            let hits = CloudSyncSecretFirewall.scan(text: leaked)
            XCTAssertTrue(
                hits.contains(where: { $0.kind == .queryAPIKey }),
                "Expected queryAPIKey detection for: \(leaked)"
            )
        }
        // Redacted or empty query params MUST NOT false-positive
        XCTAssertTrue(CloudSyncSecretFirewall.scan(text: "https://example.com/api?key=[REDACTED]").isEmpty)
        XCTAssertTrue(CloudSyncSecretFirewall.scan(text: "https://example.com/api?key=").isEmpty)
    }

    func testDanteCloudSyncTransportUpdateAccessTokenValidationEpochBumpAndPauseOnNil() async throws {
        let transport = DanteCloudSyncTransport(
            backend: .danteCloud(orgID: "org_tok", workspaceID: "ws_tok"),
            endpointOrigin: "https://api.usedante.app",
            accessToken: "initial_valid_token_01"
        )
        let initialEpoch = await transport.sessionEpoch
        let hasInitialToken = await transport.hasActiveAccessToken()
        XCTAssertTrue(hasInitialToken)

        // Invalid tokens MUST be rejected without mutating token or bumping epoch
        let invalidTokens = [
            "",
            "   ",
            "token with spaces",
            "token\r\nX-Injected: evil",
            "token\nnewline",
            "tok\u{0000}nul",
            String(repeating: "a", count: DanteCloudAuthSession.maxTokenBytes + 1)
        ]
        for badToken in invalidTokens {
            do {
                try await transport.updateAccessToken(badToken)
                XCTFail("Expected invalidAccessToken for token of length \(badToken.count)")
            } catch DanteCloudSyncError.invalidAccessToken {
                // expected
            }
        }
        let epochAfterInvalid = await transport.sessionEpoch
        XCTAssertEqual(epochAfterInvalid, initialEpoch)
        let hasTokenAfterInvalid = await transport.hasActiveAccessToken()
        XCTAssertTrue(hasTokenAfterInvalid)

        // Valid token rotation bumps sessionEpoch
        try await transport.updateAccessToken("rotated_valid_token_02")
        let epochAfterRotate = await transport.sessionEpoch
        XCTAssertEqual(epochAfterRotate, initialEpoch + 1)

        // Setting same token does NOT unnecessarily bump epoch
        try await transport.updateAccessToken("rotated_valid_token_02")
        let epochAfterSame = await transport.sessionEpoch
        XCTAssertEqual(epochAfterSame, epochAfterRotate)

        // Setting nil clears token, bumps epoch, and pauses outbox
        try await transport.updateAccessToken(nil)
        let epochAfterNil = await transport.sessionEpoch
        XCTAssertEqual(epochAfterNil, epochAfterRotate + 1)
        let hasTokenAfterNil = await transport.hasActiveAccessToken()
        XCTAssertFalse(hasTokenAfterNil)
        let outboxState = await transport.outbox.state
        XCTAssertEqual(outboxState, .pausedSignedOut)
    }

    func testDanteCloudTokenStoresReportFalseForExpiredSessions() throws {
        let store = InMemoryDanteCloudTokenStore()

        let expiredSession = DanteCloudAuthSession(
            accessToken: "expired_access_tok_01",
            userEmail: "expired@usedante.app",
            orgID: "org_expired",
            expiresAt: Date().addingTimeInterval(-60)
        )
        try store.saveSession(expiredSession)
        XCTAssertNotNil(try store.loadSession())
        XCTAssertFalse(store.hasStoredSession(), "hasStoredSession() MUST return false for expired sessions")

        let freshSession = DanteCloudAuthSession(
            accessToken: "fresh_access_tok_02",
            userEmail: "fresh@usedante.app",
            orgID: "org_fresh",
            expiresAt: Date().addingTimeInterval(3600)
        )
        try store.saveSession(freshSession)
        XCTAssertTrue(store.hasStoredSession(), "hasStoredSession() MUST return true for unexpired sessions")

        let nonExpiringSession = DanteCloudAuthSession(
            accessToken: "no_expiry_tok_03",
            userEmail: "noexp@usedante.app",
            expiresAt: nil
        )
        try store.saveSession(nonExpiringSession)
        XCTAssertTrue(store.hasStoredSession())
    }

    // MARK: - 11. Round 6C: JWT `exp` Decoding, Separate Refresh Expiry & Automatic Single-Flight Refresh

    private func makeTestJWT(payload: [String: Any]) throws -> String {
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let headerData = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "typ": "JWT"])
        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        let signatureData = Data("dante-test-signature-bytes".utf8)
        return "\(base64URL(headerData)).\(base64URL(payloadData)).\(base64URL(signatureData))"
    }

    func testBetterAuthHydrateSessionDecodes15MinJWTExpAndPreserves7DayRefreshLifetime() async throws {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let jwtExp = now.addingTimeInterval(900) // 15 minutes
        let sevenDays: Int = 604_800
        let opaqueSessionToken = "ba_opaque_7day_session_tok_001"
        let shortLivedJWT = try makeTestJWT(payload: [
            "sub": "usr_creator_6c",
            "org_id": "org_studio_6c",
            "exp": Int(jwtExp.timeIntervalSince1970)
        ])

        // 1. Direct decodeJWTExpiration checks (valid + malformed inputs)
        XCTAssertEqual(BetterAuthDeviceClient.decodeJWTExpiration(from: shortLivedJWT), jwtExp)
        XCTAssertNil(BetterAuthDeviceClient.decodeJWTExpiration(from: "not-a-jwt"))
        XCTAssertNil(BetterAuthDeviceClient.decodeJWTExpiration(from: "only.two"))
        XCTAssertNil(BetterAuthDeviceClient.decodeJWTExpiration(from: "a..c"))
        let noExpJWT = try makeTestJWT(payload: ["sub": "usr_no_exp"])
        XCTAssertNil(BetterAuthDeviceClient.decodeJWTExpiration(from: noExpJWT))

        // 2. hydrateSession decodes 15m JWT exp into expiresIn (~900s, NOT 604800s) and preserves 7d refreshTokenExpiresIn
        let client = BetterAuthDeviceClient(
            origin: "https://creators.usedante.app",
            httpExecutor: { request in
                let url = request.url ?? URL(string: "https://creators.usedante.app")!
                switch url.path {
                case "/api/auth/get-session":
                    let body = Data("""
                    {
                      "user": {"id": "usr_creator_6c", "email": "creator@usedante.app", "name": "Dante Creator"},
                      "session": {"id": "sess_6c", "activeOrganizationId": "org_studio_6c"}
                    }
                    """.utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                case "/api/auth/token":
                    let body = Data("{\"token\":\"\(shortLivedJWT)\"}".utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                default:
                    return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
                }
            }
        )

        let baseEnvelope = BetterAuthSessionEnvelope(
            accessToken: opaqueSessionToken,
            expiresIn: sevenDays
        )
        let hydrated = await client.hydrateSession(
            opaqueToken: opaqueSessionToken,
            baseEnvelope: baseEnvelope,
            now: now
        )
        XCTAssertEqual(hydrated.accessToken, shortLivedJWT)
        XCTAssertEqual(hydrated.refreshToken, opaqueSessionToken)
        XCTAssertEqual(hydrated.expiresIn, 900, "JWT access token TTL MUST come from JWT exp (~900s), never 604800s")
        XCTAssertEqual(hydrated.refreshTokenExpiresIn, sevenDays, "7-day opaque session lifetime MUST be preserved in refreshTokenExpiresIn")

        let session = DanteCloudAuthSession(envelope: hydrated, now: now)
        XCTAssertEqual(session.expiresAt, jwtExp)
        XCTAssertEqual(session.refreshTokenExpiresAt, now.addingTimeInterval(TimeInterval(sevenDays)))
        XCTAssertFalse(session.isExpired(at: now.addingTimeInterval(600)))
        XCTAssertFalse(session.isAccessTokenExpiringSoon(now: now.addingTimeInterval(839), leeway: 60))
        XCTAssertTrue(session.isAccessTokenExpiringSoon(now: now.addingTimeInterval(840), leeway: 60))
        XCTAssertTrue(session.isExpired(at: now.addingTimeInterval(901)))
        XCTAssertTrue(session.canRefresh(now: now.addingTimeInterval(901)))
        XCTAssertFalse(session.canRefresh(now: now.addingTimeInterval(TimeInterval(sevenDays))))

        // 3. hasStoredSession() remains true when 15m JWT is expired but 7-day refresh token is still valid
        let store = InMemoryDanteCloudTokenStore()
        let refreshableExpiredJWT = DanteCloudAuthSession(
            accessToken: shortLivedJWT,
            refreshToken: opaqueSessionToken,
            userEmail: "creator@usedante.app",
            orgID: "org_studio_6c",
            expiresAt: Date().addingTimeInterval(-300),
            refreshTokenExpiresAt: Date().addingTimeInterval(TimeInterval(sevenDays))
        )
        try store.saveSession(refreshableExpiredJWT)
        XCTAssertTrue(store.hasStoredSession(), "Expired 15m JWT with valid 7d refreshToken MUST still report signed-in")

        // When BOTH access JWT and refreshToken are expired, hasStoredSession() MUST return false
        let fullyExpired = DanteCloudAuthSession(
            accessToken: shortLivedJWT,
            refreshToken: opaqueSessionToken,
            userEmail: "creator@usedante.app",
            orgID: "org_studio_6c",
            expiresAt: Date().addingTimeInterval(-3600),
            refreshTokenExpiresAt: Date().addingTimeInterval(-60)
        )
        try store.saveSession(fullyExpired)
        XCTAssertFalse(store.hasStoredSession(), "Fully expired session (JWT + refreshToken expired) MUST report signed-out")

        // 4. Backward-compatible Keychain JSON decoding without refreshTokenExpiresAt
        let legacyJSON = Data("""
        {
          "accessToken": "legacy_tok_abc",
          "refreshToken": "legacy_refresh_xyz",
          "userEmail": "legacy@usedante.app",
          "orgID": "org_legacy",
          "expiresAt": "2026-12-20T00:00:00Z"
        }
        """.utf8)
        let decodedLegacy = try DanteCloudKeychainStore.decodeSession(from: legacyJSON)
        XCTAssertEqual(decodedLegacy.accessToken, "legacy_tok_abc")
        XCTAssertEqual(decodedLegacy.refreshToken, "legacy_refresh_xyz")
        XCTAssertNil(decodedLegacy.refreshTokenExpiresAt)
        XCTAssertTrue(decodedLegacy.canRefresh())

        // 5. Unreadable JWT exp falls back to 900s (15m), NEVER leaving 604800s on a JWT
        let fallbackNoExpClient = BetterAuthDeviceClient(
            origin: "https://creators.usedante.app",
            httpExecutor: { request in
                let url = request.url ?? URL(string: "https://creators.usedante.app")!
                if url.path == "/api/auth/token" {
                    return (Data("{\"token\":\"\(noExpJWT)\"}".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            }
        )
        let hydratedNoExp = await fallbackNoExpClient.hydrateSession(
            opaqueToken: opaqueSessionToken,
            baseEnvelope: baseEnvelope,
            now: now
        )
        XCTAssertEqual(hydratedNoExp.expiresIn, 900)
        XCTAssertEqual(hydratedNoExp.refreshTokenExpiresIn, sevenDays)
    }

    func testBetterAuthDeviceClientRefreshAccessTokenExchangesAndCoalescesConcurrentCalls() async throws {
        let now = Date(timeIntervalSince1970: 1_795_100_000)
        let oldJWTExp = now.addingTimeInterval(-60)
        let freshJWTExp = now.addingTimeInterval(900)
        let refreshExp = now.addingTimeInterval(604_800)
        let refreshToken = "ba_opaque_refresh_coalesce_777"
        let freshJWT = try makeTestJWT(payload: [
            "sub": "usr_refresh_01",
            "exp": Int(freshJWTExp.timeIntervalSince1970)
        ])

        actor RefreshRecorder {
            private(set) var callCount = 0
            private(set) var lastRequest: URLRequest?
            func record(_ request: URLRequest) {
                callCount += 1
                lastRequest = request
            }
        }
        let recorder = RefreshRecorder()

        let client = BetterAuthDeviceClient(
            origin: "https://creators.usedante.app",
            httpExecutor: { request in
                await recorder.record(request)
                // Brief suspension so concurrent callers overlap on the actor's single-flight task
                try await Task.sleep(nanoseconds: 40_000_000)
                let url = request.url ?? URL(string: "https://creators.usedante.app/api/auth/token")!
                let body = Data("{\"token\":\"\(freshJWT)\"}".utf8)
                return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )

        let expiredSession = DanteCloudAuthSession(
            accessToken: "old_expired_jwt_token",
            refreshToken: refreshToken,
            userEmail: "producer@usedante.app",
            orgID: "org_coalesce_01",
            expiresAt: oldJWTExp,
            refreshTokenExpiresAt: refreshExp
        )

        // Dispatch 6 concurrent refreshAccessToken calls -> MUST coalesce to exactly 1 HTTP request
        let results = try await withThrowingTaskGroup(of: DanteCloudAuthSession.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await client.refreshAccessToken(session: expiredSession, now: now)
                }
            }
            var collected: [DanteCloudAuthSession] = []
            for try await result in group {
                collected.append(result)
            }
            return collected
        }

        XCTAssertEqual(results.count, 6)
        for refreshed in results {
            XCTAssertEqual(refreshed.accessToken, freshJWT)
            XCTAssertEqual(refreshed.expiresAt, freshJWTExp)
            XCTAssertEqual(refreshed.refreshToken, refreshToken)
            XCTAssertEqual(refreshed.refreshTokenExpiresAt, refreshExp)
            XCTAssertEqual(refreshed.userEmail, "producer@usedante.app")
            XCTAssertEqual(refreshed.orgID, "org_coalesce_01")
        }

        let totalHTTPCalls = await recorder.callCount
        XCTAssertEqual(totalHTTPCalls, 1, "Concurrent refreshAccessToken calls MUST coalesce into a single /api/auth/token request")

        let capturedReq = await recorder.lastRequest
        XCTAssertEqual(capturedReq?.httpMethod, "GET")
        XCTAssertEqual(capturedReq?.url?.absoluteString, "https://creators.usedante.app/api/auth/token")
        XCTAssertEqual(capturedReq?.value(forHTTPHeaderField: "Authorization"), "Bearer \(refreshToken)")
        XCTAssertEqual(capturedReq?.value(forHTTPHeaderField: "Origin"), "https://creators.usedante.app")

        // Expired refreshToken fails closed before making a network call
        let expiredRefreshSession = DanteCloudAuthSession(
            accessToken: "old_jwt",
            refreshToken: refreshToken,
            expiresAt: oldJWTExp,
            refreshTokenExpiresAt: now.addingTimeInterval(-10)
        )
        do {
            _ = try await client.refreshAccessToken(session: expiredRefreshSession, now: now)
            XCTFail("Expected expired refresh token to throw BetterAuthDeviceAuthError.expiredToken")
        } catch BetterAuthDeviceAuthError.expiredToken {
            // expected
        }
        let callsAfterExpired = await recorder.callCount
        XCTAssertEqual(callsAfterExpired, 1)
    }

    func testDanteCloudSyncTransportRefreshesTokenOn401AndSucceedsOnSingleRetry() async throws {
        let now = Date(timeIntervalSince1970: 1_795_200_000)
        let expiredJWT = "expired_jwt_access_token_01"
        let refreshedJWT = "refreshed_jwt_access_token_02"

        let pushResponse = CloudSyncDeltaResponse(
            savedIDs: ["script-refresh-01"],
            serverWinners: [],
            nextRevisionSeq: 101
        )
        let pushResponseBytes = try DanteCloudSyncCodec.makeEncoder().encode(pushResponse)
        let pullResponse = CloudSyncPullResponse(
            records: [],
            nextRevisionSeq: 102,
            hasMore: false,
            serverTime: now
        )
        let pullResponseBytes = try DanteCloudSyncCodec.makeEncoder().encode(pullResponse)

        actor SyncRefreshProbe {
            private(set) var authHeadersSent: [String] = []
            private(set) var refreshCalls = 0
            private(set) var forceAlways401 = false

            func recordAuth(_ header: String?) {
                authHeadersSent.append(header ?? "<none>")
            }
            func bumpRefresh() -> Int {
                refreshCalls += 1
                return refreshCalls
            }
            func setForceAlways401(_ enabled: Bool) {
                forceAlways401 = enabled
            }
        }
        let probe = SyncRefreshProbe()

        let transport = DanteCloudSyncTransport(
            backend: .danteCloud(orgID: "org_refresh", workspaceID: "ws_refresh"),
            endpointOrigin: "https://api.usedante.app",
            accessToken: expiredJWT,
            tokenRefresher: {
                _ = await probe.bumpRefresh()
                return refreshedJWT
            },
            httpExecutor: { request in
                let auth = request.value(forHTTPHeaderField: "Authorization")
                await probe.recordAuth(auth)
                let url = request.url ?? URL(string: "https://api.usedante.app/v1/sync")!
                if await probe.forceAlways401 || auth != "Bearer \(refreshedJWT)" {
                    return (Data("{\"error\":\"unauthorized\"}".utf8), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
                }
                if request.httpMethod == "GET" {
                    return (pullResponseBytes, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                return (pushResponseBytes, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )

        // 1. syncOnce() gets 401 -> invokes tokenRefresher once -> updates accessToken without epoch mismatch -> succeeds on retry
        let epochBeforeSync = await transport.sessionEpoch
        try await transport.enqueueMutation(
            CloudSyncRecordMutation(
                recordType: .script,
                recordID: "script-refresh-01",
                payloadJSON: "{\"title\":\"Auto Refresh Push\"}",
                baseRevisionSeq: 100,
                clientUpdatedAt: now,
                idempotencyKey: "idem-refresh-01"
            )
        )
        let syncResult = try await transport.syncOnce(deviceID: "mac-studio-refresh")
        XCTAssertEqual(syncResult.savedIDs, ["script-refresh-01"])
        XCTAssertEqual(syncResult.nextRevisionSeq, 101)

        let refreshCallsAfterPush = await probe.refreshCalls
        XCTAssertEqual(refreshCallsAfterPush, 1)
        let headersAfterPush = await probe.authHeadersSent
        XCTAssertEqual(headersAfterPush, ["Bearer \(expiredJWT)", "Bearer \(refreshedJWT)"])
        let epochAfterSync = await transport.sessionEpoch
        XCTAssertEqual(epochAfterSync, epochBeforeSync)

        // 2. Subsequent pullChanges() reuses the refreshed JWT immediately (zero extra refreshes)
        let pullResult = try await transport.pullChanges(limit: 50)
        XCTAssertEqual(pullResult.nextRevisionSeq, 102)
        let refreshCallsAfterPull = await probe.refreshCalls
        XCTAssertEqual(refreshCallsAfterPull, 1)

        // 3. Persistent 401 on pullChanges() retries at most ONCE and surfaces httpStatusError(401)
        await probe.setForceAlways401(true)
        do {
            _ = try await transport.pullChanges(limit: 50)
            XCTFail("Expected persistent 401 to throw httpStatusError(401) after a single retry")
        } catch DanteCloudSyncError.httpStatusError(401) {
            // expected
        }
        let refreshCallsAfterPersistent401 = await probe.refreshCalls
        XCTAssertEqual(refreshCallsAfterPersistent401, 2, "Persistent 401 MUST invoke tokenRefresher at most once per request")
    }
}
