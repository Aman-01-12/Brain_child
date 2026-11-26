// interTests/InterCandidateModeSignalTests.swift
//
// Interviewer-controlled candidate mode toggle — AC12 coverage: the
// `.candidateModeChanged` signal is trusted only as a reason to ask the
// server, never for its payload.
//
// What each test pins down:
//
//   1. testShouldRefetch_nonModeratorSender_isFalse
//      — `InterModerationController.shouldRefetchCandidateMode` (the pure
//        predicate factored out of the receive-path gate) returns false for a
//        non-moderator sender, whichever identity the signal targets.
//   2. testShouldRefetch_moderatorSender_isTrue
//      — the same predicate returns true for a moderator sender, both when
//        targeting the local identity (the candidate asking about itself) and
//        when targeting someone else (a fellow moderator's snapshot refresh).
//   3. testHandleControlSignal_fromNonModeratorSender_doesNotNotifyEitherPath
//      — through the REAL receive path (`attach` + `handleControlSignal`, no
//        live LiveKit room so `role(forParticipantIdentity:)` resolves to
//        `.participant`), a remote sender's `.candidateModeChanged` signal is
//        discarded before either the local-signalled delegate callback or
//        `moderationControllerCandidateModesDidChange` fires.
//   4. testHandleControlSignal_payloadNeverChangesTheOutcome
//      — the SAME discard happens whether `extraData["mode"]` says "normal"
//        or "secure": the payload has zero influence on what the receiver
//        does, which is the whole point of FR8/AC12.
// ============================================================================

import XCTest
@testable import inter

// MARK: - Delegate Spy

private final class CandidateModeDelegateSpy: NSObject, InterModerationDelegate {
    var localCandidateModeSignalledCount = 0
    var candidateModesDidChangeCount = 0

    // MARK: Required (non-optional) no-ops
    func moderationController(_ controller: InterModerationController, chatDisabledStateChanged isDisabled: Bool) {}
    func moderationController(_ controller: InterModerationController, receivedUnmuteRequest fromIdentity: String, displayName: String) {}
    func moderationController(_ controller: InterModerationController, meetingLockStateChanged isLocked: Bool) {}
    func moderationController(_ controller: InterModerationController, participantSuspendStateChanged identity: String, isSuspended: Bool) {}
    func moderationController(_ controller: InterModerationController, forceSpotlightOnParticipants identities: [String]) {}
    func moderationControllerDidClearForceSpotlight(_ controller: InterModerationController) {}
    func moderationControllerLocalParticipantWasRemoved(_ controller: InterModerationController) {}
    func moderationController(_ controller: InterModerationController, participantRoleChanged identity: String, newRole: String) {}

    // MARK: Candidate mode
    func moderationControllerLocalCandidateModeSignalled(_ controller: InterModerationController) {
        localCandidateModeSignalledCount += 1
    }

    func moderationControllerCandidateModesDidChange(_ controller: InterModerationController) {
        candidateModesDidChangeCount += 1
    }
}

// MARK: - Tests

final class InterCandidateModeSignalTests: XCTestCase {

    private var roomController: InterRoomController!
    private var moderationController: InterModerationController!
    private var delegateSpy: CandidateModeDelegateSpy!

    override func setUp() {
        super.setUp()
        roomController = InterRoomController()
        moderationController = InterModerationController()
        delegateSpy = CandidateModeDelegateSpy()
        moderationController.delegate = delegateSpy
        // No connect() — role(forParticipantIdentity:) then resolves every remote
        // identity to .participant, which is exactly the "non-moderator sender"
        // shape these tests need from the real receive path.
        moderationController.attach(to: roomController,
                                    identity: "cand-1",
                                    displayName: "Candidate",
                                    serverURL: "http://127.0.0.1:1",
                                    roomCode: "ABC123")
    }

    override func tearDown() {
        moderationController.detach()
        moderationController = nil
        roomController = nil
        delegateSpy = nil
        super.tearDown()
    }

    // MARK: - 1. Pure predicate: non-moderator sender

    func testShouldRefetch_nonModeratorSender_isFalse() {
        XCTAssertFalse(InterModerationController.shouldRefetchCandidateMode(
            senderRole: .participant, targetIsLocal: true))
        XCTAssertFalse(InterModerationController.shouldRefetchCandidateMode(
            senderRole: .participant, targetIsLocal: false))
        XCTAssertFalse(InterModerationController.shouldRefetchCandidateMode(
            senderRole: .presenter, targetIsLocal: true))
    }

    // MARK: - 2. Pure predicate: moderator sender

    func testShouldRefetch_moderatorSender_isTrue() {
        // Targeting the local identity — the candidate asking the server about itself.
        XCTAssertTrue(InterModerationController.shouldRefetchCandidateMode(
            senderRole: .host, targetIsLocal: true))
        // Targeting someone else — a fellow moderator refreshing its own snapshot.
        XCTAssertTrue(InterModerationController.shouldRefetchCandidateMode(
            senderRole: .coHost, targetIsLocal: false))
    }

    // MARK: - 3. Real receive path: non-moderator sender is discarded

    func testHandleControlSignal_fromNonModeratorSender_doesNotNotifyEitherPath() {
        let targetedAtLocal = InterControlSignal(
            type: .candidateModeChanged,
            senderIdentity: "not-really-a-moderator",
            senderName: "Impostor",
            targetIdentity: "cand-1",
            extraData: ["mode": "normal"]
        )
        moderationController.handleControlSignal(targetedAtLocal)

        let targetedAtSomeoneElse = InterControlSignal(
            type: .candidateModeChanged,
            senderIdentity: "not-really-a-moderator",
            senderName: "Impostor",
            targetIdentity: "cand-2",
            extraData: ["mode": "normal"]
        )
        moderationController.handleControlSignal(targetedAtSomeoneElse)

        XCTAssertEqual(delegateSpy.localCandidateModeSignalledCount, 0)
        XCTAssertEqual(delegateSpy.candidateModesDidChangeCount, 0)
        XCTAssertTrue(moderationController.candidateNormalModeIdentities.isEmpty)
    }

    // MARK: - 4. The payload never changes the outcome

    func testHandleControlSignal_payloadNeverChangesTheOutcome() {
        // Same unprivileged sender, same target, opposite claimed "mode" — the
        // discard must be identical either way, because the gate never reads
        // extraData at all.
        let claimsNormal = InterControlSignal(
            type: .candidateModeChanged,
            senderIdentity: "unprivileged",
            senderName: "Someone",
            targetIdentity: "cand-1",
            extraData: ["mode": "normal"]
        )
        moderationController.handleControlSignal(claimsNormal)
        let countAfterNormalClaim = delegateSpy.localCandidateModeSignalledCount

        let claimsSecure = InterControlSignal(
            type: .candidateModeChanged,
            senderIdentity: "unprivileged",
            senderName: "Someone",
            targetIdentity: "cand-1",
            extraData: ["mode": "secure"]
        )
        moderationController.handleControlSignal(claimsSecure)
        let countAfterSecureClaim = delegateSpy.localCandidateModeSignalledCount

        XCTAssertEqual(countAfterNormalClaim, 0)
        XCTAssertEqual(countAfterNormalClaim, countAfterSecureClaim,
                       "the claimed mode in extraData must not change whether a refetch is triggered")
        XCTAssertEqual(roomController.activeCandidateMode, InterCandidateMode.secure,
                       "the signal's payload must never be the thing that writes activeCandidateMode")
    }
}
