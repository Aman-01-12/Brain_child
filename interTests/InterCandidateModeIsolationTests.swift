// ============================================================================
// interTests/InterCandidateModeIsolationTests.swift
//
// Interviewer-controlled candidate mode toggle — regression tests for the
// per-connection isolation of `InterRoomController.activeCandidateMode`,
// following InterPresenceSessionIsolationTests.swift's conventions: a fresh
// `InterRoomController()` per test, a seeded "normal" leftover from a
// previous session at the start of each one, and assertions made at the
// exact point ordering matters (synchronously, or from inside the
// pre-connect consent gate) rather than after an arbitrary delay.
//
// What each test pins down (requirements.md AC10):
//
//   (a)/(b)/(c) Create / join / scheduled connect all reset to "secure"
//       synchronously, before the server has answered — a leftover "normal"
//       from a previous room must not survive into a brand new connection.
//   (d)/(e) Lobby connect reads the server's answer (carried on
//       `configuration.serverCandidateMode`) applied AFTER the reset, so it
//       is not clobbered by it — "" reads secure, "normal" reads normal.
//   (f) A rejected double-connect does not clear a live "normal" session —
//       the reset sits after the connect guards.
//   (g) `applyServerCandidateMode`'s normalization table.
//   (h) A late reply tagged with an earlier connection's generation is
//       dropped.
//   (i)/(j) `prepareLobbyAdmission` — the lobby glue that fills
//       `serverCandidateMode` and the leave-token store from the
//       `/room/lobby-status` JSON before `connect(withToken:)` runs.
//
// AC13 (response parsing defaults) is also covered here, since it uses the
// same `InterCandidateMode.normalized` the connect paths rely on.
// ============================================================================

import XCTest
@testable import inter

final class InterCandidateModeIsolationTests: XCTestCase {

    private var controller: InterRoomController!

    override func setUp() {
        super.setUp()
        controller = InterRoomController()
        // Every test starts with a leftover "normal" from a previous session —
        // the exact shape a long-lived InterRoomController would be in if the
        // reset were missing or misplaced.
        controller.applyServerCandidateMode(InterCandidateMode.normal,
                                            generation: controller.candidateModeGenerationForTesting)
        XCTAssertEqual(controller.activeCandidateMode, InterCandidateMode.normal)
    }

    override func tearDown() {
        controller.disconnect()
        controller = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    /// An interview config pointed at a closed port, so nothing actually connects.
    private func intervieweeConfig(roomCode: String = "ABC123") -> InterRoomConfiguration {
        return InterRoomConfiguration(
            serverURL: "ws://127.0.0.1:1",
            tokenServerURL: "http://127.0.0.1:1",
            roomCode: roomCode,
            participantIdentity: "cand-1",
            participantName: "Candidate",
            isHost: false,
            roomType: "interview"
        )
    }

    private func hostConfig() -> InterRoomConfiguration {
        return InterRoomConfiguration(
            serverURL: "ws://127.0.0.1:1",
            tokenServerURL: "http://127.0.0.1:1",
            roomCode: "",
            participantIdentity: "host-1",
            participantName: "Host",
            isHost: true,
            roomType: "interview"
        )
    }

    private func scheduledConfig() -> InterRoomConfiguration {
        let config = intervieweeConfig()
        config.scheduledMeetingId = "meeting-1"
        return config
    }

    // MARK: - (a) Create

    func testCreateConnect_resetsToSecure_immediately() {
        let exp = expectation(description: "create connect settles")
        controller.connect(configuration: hostConfig()) { _ in exp.fulfill() }

        // Asserted before the run loop turns again — the reset is synchronous.
        XCTAssertEqual(controller.activeCandidateMode, InterCandidateMode.secure)
        waitForExpectations(timeout: 15)
    }

    // MARK: - (b) Join

    func testJoinConnect_resetsToSecure_immediately() {
        let exp = expectation(description: "join connect settles")
        controller.connect(configuration: intervieweeConfig()) { _ in exp.fulfill() }

        XCTAssertEqual(controller.activeCandidateMode, InterCandidateMode.secure)
        waitForExpectations(timeout: 15)
    }

    // MARK: - (c) Scheduled

    func testScheduledConnect_resetsToSecure_immediately() {
        let exp = expectation(description: "scheduled connect settles")
        controller.connect(configuration: scheduledConfig()) { _ in exp.fulfill() }

        XCTAssertEqual(controller.activeCandidateMode, InterCandidateMode.secure)
        waitForExpectations(timeout: 15)
    }

    // MARK: - (d) Lobby: empty serverCandidateMode reads secure

    func testLobbyConnect_emptyServerCandidateMode_preConnectGateSeesSecure() {
        let config = intervieweeConfig()
        XCTAssertEqual(config.serverCandidateMode, "", "default is empty until the lobby glue fills it in")

        var observedMode: String?
        controller.preConnectConsentGate = { [weak controller] _, _, decide in
            observedMode = controller?.activeCandidateMode
            decide(false)
        }

        let exp = expectation(description: "declined completion")
        controller.connect(withToken: "faketoken", serverURL: "ws://127.0.0.1:1",
                           configuration: config) { _ in exp.fulfill() }
        waitForExpectations(timeout: 5)

        XCTAssertEqual(observedMode, InterCandidateMode.secure)
    }

    // MARK: - (e) Lobby: "normal" serverCandidateMode reads normal

    func testLobbyConnect_normalServerCandidateMode_preConnectGateSeesNormal() {
        let config = intervieweeConfig()
        config.serverCandidateMode = InterCandidateMode.normal

        var observedMode: String?
        controller.preConnectConsentGate = { [weak controller] _, _, decide in
            observedMode = controller?.activeCandidateMode
            decide(false)
        }

        let exp = expectation(description: "declined completion")
        controller.connect(withToken: "faketoken", serverURL: "ws://127.0.0.1:1",
                           configuration: config) { _ in exp.fulfill() }
        waitForExpectations(timeout: 5)

        XCTAssertEqual(observedMode, InterCandidateMode.normal,
                       "the server's answer is applied after the reset, not overwritten by it")
    }

    // MARK: - (f) A rejected double connect must not clear a live "normal" session

    func testRejectedDoubleConnect_doesNotClearALiveNormalSession() {
        let first = expectation(description: "first connect settles")
        controller.connect(configuration: intervieweeConfig()) { _ in first.fulfill() }

        // Same run-loop turn: a live "normal" session is already established.
        controller.applyServerCandidateMode(InterCandidateMode.normal,
                                            generation: controller.candidateModeGenerationForTesting)
        XCTAssertEqual(controller.activeCandidateMode, InterCandidateMode.normal)

        let second = expectation(description: "second connect rejected")
        controller.connect(configuration: intervieweeConfig()) { error in
            XCTAssertNotNil(error, "double-connect must be rejected")
            second.fulfill()
        }

        XCTAssertEqual(controller.activeCandidateMode, InterCandidateMode.normal,
                       "a rejected connect must not clear the live session's normal mode")

        waitForExpectations(timeout: 15)
    }

    // MARK: - (g) applyServerCandidateMode normalization table

    func testApplyServerCandidateMode_normalizationTable() {
        let gen = controller.candidateModeGenerationForTesting
        let inputsExpectingSecure: [Any?] = [nil, "", "NORMAL", "open", NSNull(), 42, true]

        for input in inputsExpectingSecure {
            controller.applyServerCandidateMode(input, generation: gen)
            XCTAssertEqual(controller.activeCandidateMode, InterCandidateMode.secure,
                           "\(String(describing: input)) must normalize to secure")
        }

        controller.applyServerCandidateMode("normal", generation: gen)
        XCTAssertEqual(controller.activeCandidateMode, InterCandidateMode.normal,
                       "only the literal string \"normal\" normalizes to normal")
    }

    // MARK: - (h) A late reply tagged with an earlier generation is dropped

    func testApplyServerCandidateMode_staleGenerationIsDropped() {
        let staleGeneration = controller.candidateModeGenerationForTesting
        XCTAssertEqual(controller.activeCandidateMode, InterCandidateMode.normal) // seeded in setUp

        // A new connection bumps the generation and resets to secure synchronously.
        let exp = expectation(description: "connect settles")
        controller.connect(configuration: intervieweeConfig()) { _ in exp.fulfill() }

        let currentGeneration = controller.candidateModeGenerationForTesting
        XCTAssertNotEqual(currentGeneration, staleGeneration)
        XCTAssertEqual(controller.activeCandidateMode, InterCandidateMode.secure)

        // A reply that belongs to the EARLIER connection arrives late.
        controller.applyServerCandidateMode(InterCandidateMode.normal, generation: staleGeneration)
        XCTAssertEqual(controller.activeCandidateMode, InterCandidateMode.secure,
                       "a reply tagged with an earlier connection's generation must be dropped")

        waitForExpectations(timeout: 15)
    }

    // MARK: - (i) Lobby glue: prepareLobbyAdmission with a normal mode + leave token

    func testPrepareLobbyAdmission_withNormalModeAndLeaveToken_setsConfigAndStoresToken() {
        let config = intervieweeConfig(roomCode: "LOBBY1")
        let response: [AnyHashable: Any] = ["candidateMode": "normal", "leaveToken": "t1"]

        controller.prepareLobbyAdmission(response, configuration: config)

        XCTAssertEqual(config.serverCandidateMode, InterCandidateMode.normal)
        XCTAssertEqual(controller.tokenService.storedLeaveToken(forRoom: "LOBBY1"), "t1")

        // Ties (i) to (e): passing this configuration into connect(withToken:) makes
        // the pre-connect gate see "normal".
        var observedMode: String?
        controller.preConnectConsentGate = { [weak controller] _, _, decide in
            observedMode = controller?.activeCandidateMode
            decide(false)
        }
        let exp = expectation(description: "declined completion")
        controller.connect(withToken: "faketoken", serverURL: "ws://127.0.0.1:1",
                           configuration: config) { _ in exp.fulfill() }
        waitForExpectations(timeout: 5)
        XCTAssertEqual(observedMode, InterCandidateMode.normal)
    }

    // MARK: - (j) Lobby glue: missing or malformed values default safely

    func testPrepareLobbyAdmission_withMalformedValues_defaultsSafelyWithNoCrash() {
        let config = intervieweeConfig(roomCode: "LOBBY2")
        let response: [AnyHashable: Any] = ["candidateMode": NSNull(), "leaveToken": NSNull()]

        controller.prepareLobbyAdmission(response, configuration: config)

        XCTAssertEqual(config.serverCandidateMode, InterCandidateMode.secure)
        XCTAssertNil(controller.tokenService.storedLeaveToken(forRoom: "LOBBY2"),
                    "NSNull must store no leave token, not crash or store a bogus one")
    }

    func testPrepareLobbyAdmission_withAbsentResponse_defaultsSafelyWithNoCrash() {
        let config = intervieweeConfig(roomCode: "LOBBY3")

        controller.prepareLobbyAdmission(nil, configuration: config)

        XCTAssertEqual(config.serverCandidateMode, InterCandidateMode.secure)
        XCTAssertNil(controller.tokenService.storedLeaveToken(forRoom: "LOBBY3"))
    }

    func testPrepareLobbyAdmission_withEmptyLeaveToken_storesNoToken() {
        let config = intervieweeConfig(roomCode: "LOBBY4")
        let response: [AnyHashable: Any] = ["candidateMode": "normal", "leaveToken": ""]

        controller.prepareLobbyAdmission(response, configuration: config)

        XCTAssertEqual(config.serverCandidateMode, InterCandidateMode.normal)
        XCTAssertNil(controller.tokenService.storedLeaveToken(forRoom: "LOBBY4"),
                    "an empty leave token must leave any existing entry alone, not overwrite with empty")
    }

    // MARK: - AC13: response parsing defaults

    func testInterJoinRoomResponse_defaultsCandidateModeToSecure() {
        let response = InterJoinRoomResponse(roomName: "inter-ABC123", token: "t", serverURL: "ws://x")
        XCTAssertEqual(response.candidateMode, InterCandidateMode.secure)
    }

    func testInterJoinRoomResponse_malformedValueNormalizesToSecure() {
        // Mirrors exactly what joinRoom's parser does: route the raw JSON value
        // through InterCandidateMode.normalized before constructing the response.
        let response = InterJoinRoomResponse(roomName: "inter-ABC123", token: "t", serverURL: "ws://x",
                                             candidateMode: InterCandidateMode.normalized("OPEN"))
        XCTAssertEqual(response.candidateMode, InterCandidateMode.secure)
    }

    func testInterJoinRoomResponse_acceptsNormal() {
        let response = InterJoinRoomResponse(roomName: "inter-ABC123", token: "t", serverURL: "ws://x",
                                             candidateMode: InterCandidateMode.normalized("normal"))
        XCTAssertEqual(response.candidateMode, InterCandidateMode.normal)
    }

    func testInterCreateRoomResponse_defaultsCandidateModeToSecure() {
        let response = InterCreateRoomResponse(roomCode: "ABC123", roomName: "inter-ABC123",
                                               token: "t", serverURL: "ws://x")
        XCTAssertEqual(response.candidateMode, InterCandidateMode.secure)
    }

    func testInterCreateRoomResponse_malformedValueNormalizesToSecure() {
        let response = InterCreateRoomResponse(roomCode: "ABC123", roomName: "inter-ABC123",
                                               token: "t", serverURL: "ws://x",
                                               candidateMode: InterCandidateMode.normalized(NSNull()))
        XCTAssertEqual(response.candidateMode, InterCandidateMode.secure)
    }

    func testInterCreateRoomResponse_acceptsNormal() {
        let response = InterCreateRoomResponse(roomCode: "ABC123", roomName: "inter-ABC123",
                                               token: "t", serverURL: "ws://x",
                                               candidateMode: InterCandidateMode.normalized("normal"))
        XCTAssertEqual(response.candidateMode, InterCandidateMode.normal)
    }
}
