// ============================================================================
// InterModerationController.swift
// inter
//
// Phase 9.2 — Client-side moderation controller.
//
// Orchestrates all Phase 9 meeting management actions:
//   • Server-authoritative: mute, mute-all, remove, lock, suspend (HTTP)
//   • DataChannel-based: disable chat, ask to unmute, force spotlight
//   • Lobby management: admit, deny, admit-all (HTTP)
//   • Password management: set, remove (HTTP)
//   • Role management: promote/demote (HTTP)
//
// OWNERSHIP:
//   Created by AppDelegate. Holds weak refs to roomController & chatController.
//   Uses InterTokenService's URLSession pattern for HTTP calls.
//
// THREADING:
//   All public methods on main queue. Completion blocks on main queue.
//   HTTP calls happen on the URLSession's delegate queue.
//
// ISOLATION INVARIANT [G8]:
//   If nil, the app works identically — just no moderation controls.
// ============================================================================

import Foundation
import os.log
import LiveKit

// MARK: - Moderation Delegate

/// Delegate protocol for moderation events received from server or DataChannel.
/// Implemented by AppDelegate to update UI.
@objc public protocol InterModerationDelegate: AnyObject {

    /// Chat has been disabled/enabled by the host.
    @objc func moderationController(_ controller: InterModerationController,
                                    chatDisabledStateChanged isDisabled: Bool)

    /// A participant is asking us to unmute our microphone.
    @objc func moderationController(_ controller: InterModerationController,
                                    receivedUnmuteRequest fromIdentity: String,
                                    displayName: String)

    /// Host is asking us to turn our camera back on.
    @objc optional func moderationController(_ controller: InterModerationController,
                                             receivedCameraUnmuteRequest fromIdentity: String,
                                             displayName: String)

    /// The meeting has been locked/unlocked.
    @objc func moderationController(_ controller: InterModerationController,
                                    meetingLockStateChanged isLocked: Bool)

    /// A participant has been suspended/unsuspended.
    @objc func moderationController(_ controller: InterModerationController,
                                    participantSuspendStateChanged identity: String,
                                    isSuspended: Bool)

    /// Host is forcing a spotlight on specific participants (1–5).
    /// Replaces the previous single-identity callback.
    @objc func moderationController(_ controller: InterModerationController,
                                    forceSpotlightOnParticipants identities: [String])

    /// Host cleared the forced spotlight.
    @objc func moderationControllerDidClearForceSpotlight(_ controller: InterModerationController)

    /// We (local participant) have been removed from the room.
    @objc func moderationControllerLocalParticipantWasRemoved(_ controller: InterModerationController)

    /// A participant's role has changed.
    @objc func moderationController(_ controller: InterModerationController,
                                    participantRoleChanged identity: String,
                                    newRole: String)

    /// A new participant is waiting in the lobby.
    @objc optional func moderationController(_ controller: InterModerationController,
                                             lobbyParticipantJoined identity: String,
                                             displayName: String)

    /// A participant is no longer waiting in the lobby — they left on their own, or were
    /// admitted/denied out-of-band (e.g. by another moderator, or admit-all elsewhere).
    /// The host UI should remove their row. Detected by reconciling the polled server list.
    @objc optional func moderationController(_ controller: InterModerationController,
                                             lobbyParticipantLeft identity: String)

    /// Host has requested all participants to unmute their microphones.
    @objc optional func moderationControllerReceivedUnmuteAllRequest(_ controller: InterModerationController)

    /// Host has muted all participants' microphones (server-side).
    /// The participant should update local state and UI to reflect the muted mic.
    @objc optional func moderationControllerReceivedMuteAllRequest(_ controller: InterModerationController)

    /// Host has muted this specific participant's microphone (server-side, targeted).
    /// Only the participant whose identity was targeted receives this.
    @objc optional func moderationControllerReceivedMuteOneRequest(_ controller: InterModerationController)

    /// Host has fully lifted the per-participant mic mute on this participant.
    /// The participant's client unmutes the track and clears the host-mute restriction.
    @objc optional func moderationControllerReceivedUnmuteOneRequest(_ controller: InterModerationController)

    /// A participant is requesting permission to speak (after host mute-all).
    @objc optional func moderationController(_ controller: InterModerationController,
                                             receivedSpeakRequest fromIdentity: String,
                                             displayName: String)

    /// Host has allowed us to unmute and speak.
    @objc optional func moderationControllerReceivedAllowToSpeak(_ controller: InterModerationController)

    /// A participant is requesting permission to share their screen.
    /// Only the host receives this; non-host participants ignore it.
    @objc optional func moderationController(_ controller: InterModerationController,
                                             receivedScreenShareRequest fromIdentity: String,
                                             displayName: String)

    /// Host has approved our screen share request. The client should now start sharing.
    @objc optional func moderationControllerScreenShareRequestApproved(_ controller: InterModerationController)

    /// Host has denied our screen share request.
    @objc optional func moderationControllerScreenShareRequestDenied(_ controller: InterModerationController)

    /// Host ordered this local participant to turn their camera off.
    @objc optional func moderationControllerReceivedCameraMuteOne(_ controller: InterModerationController)

    /// Host ordered ALL participants to turn their cameras off.
    @objc optional func moderationControllerReceivedCameraMuteAll(_ controller: InterModerationController)

    /// Host lifted the camera lock for this local participant.
    @objc optional func moderationControllerReceivedCameraLiftOne(_ controller: InterModerationController)

    /// Host lifted the camera lock for ALL participants.
    @objc optional func moderationControllerReceivedCameraLiftAll(_ controller: InterModerationController)

    /// Host (self) should apply a per-participant camera mute to a specific remote tile.
    @objc optional func moderationController(_ controller: InterModerationController,
                                             shouldApplyCameraMuteForParticipant identity: String)

    /// Host (self) should lift the camera lock for a specific remote tile.
    @objc optional func moderationController(_ controller: InterModerationController,
                                             shouldLiftCameraLockForParticipant identity: String)

    /// A locked participant is requesting the host to unlock their camera.
    /// Only the host receives this; non-host participants ignore it.
    @objc optional func moderationController(_ controller: InterModerationController,
                                             receivedCameraUnlockRequest fromIdentity: String,
                                             displayName: String)

    /// Host has approved our camera unlock request. The lock remains active —
    /// the participant may toggle their camera on once; turning it back off
    /// reverts to the "Ask to Unlock" state until the host lifts the lock from the tile.
    @objc optional func moderationControllerCameraUnlockApproved(_ controller: InterModerationController)

    /// Host/co-host denied our camera unlock request. Participant should clear its pending flag.
    @objc optional func moderationControllerCameraUnlockDenied(_ controller: InterModerationController)

    /// A mic-locked participant is requesting the host to grant a temporary unmute.
    /// Only the host receives this; non-host participants ignore it.
    @objc optional func moderationController(_ controller: InterModerationController,
                                             receivedMicUnlockRequest fromIdentity: String,
                                             displayName: String)

    /// Host has approved our mic unlock request — participant may unmute once.
    @objc optional func moderationControllerMicUnlockApproved(_ controller: InterModerationController)

    /// Host/co-host denied our mic unlock request. Participant should clear its pending flag.
    @objc optional func moderationControllerMicUnlockDenied(_ controller: InterModerationController)

    /// Host changed the screen-share permission mode mid-meeting.
    /// All participants (including native co-hosts) receive this to sync their UI.
    @objc optional func moderationController(_ controller: InterModerationController,
                                             receivedScreenShareModeChange mode: String)

    /// Host changed the share-conflict policy mid-meeting.
    /// All participants receive this to sync enforcement of "who can share when sharing".
    @objc optional func moderationController(_ controller: InterModerationController,
                                             receivedShareConflictPolicyChange policy: String)

    /// A moderator (host or co-host) enabled/disabled the waiting room mid-meeting.
    /// Other moderators receive this to sync their in-call lobby toggle.
    @objc optional func moderationController(_ controller: InterModerationController,
                                             receivedLobbyStateChange enabled: Bool)

    /// A host/co-host (or a participant with sufficient policy rights) is asking the
    /// local participant to stop their active screen share.
    /// The local participant should stop sharing and show a dismissible notice.
    @objc optional func moderationControllerReceivedStopScreenShare(
        _ controller: InterModerationController,
        requestedByIdentity senderIdentity: String)

    /// The host/co-host stopped ALL active screen shares. Every participant that is
    /// currently sharing should stop locally and show a dismissible notice.
    @objc optional func moderationControllerReceivedStopScreenShareAll(
        _ controller: InterModerationController,
        requestedByIdentity senderIdentity: String)

    /// A participant's session display name was changed.
    /// Received by all participants including the renamed one.
    @objc optional func moderationController(_ controller: InterModerationController,
                                             participantRenamed identity: String,
                                             newDisplayName: String)

    /// Host changed the "allow co-host local recording" setting.
    @objc optional func moderationControllerAllowCoHostLocalRecordingChanged(
        _ controller: InterModerationController, allowed: Bool)

    /// The interviewer's candidate-mode snapshot changed (after `setCandidateMode` or
    /// `refreshCandidateModes`). The tile UI re-reads `candidateNormalModeIdentities`.
    @objc optional func moderationControllerCandidateModesDidChange(_ controller: InterModerationController)

    /// A `.candidateModeChanged` signal targeted the LOCAL candidate. The receiver
    /// should ask the server for its own mode — never apply the signal's payload.
    @objc optional func moderationControllerLocalCandidateModeSignalled(_ controller: InterModerationController)
}

// MARK: - InterModerationController

@objc public class InterModerationController: NSObject {

    // MARK: - Public Properties

    /// Delegate for moderation events.
    @objc public weak var delegate: InterModerationDelegate?

    /// The local participant's role, derived from room metadata.
    @objc public private(set) dynamic var localRole: InterParticipantRole = .participant

    /// Whether chat is currently disabled by the host.
    @objc public private(set) dynamic var isChatDisabled: Bool = false

    /// Current "who can share when someone is already sharing" policy.
    ///   "oneattime"      — nobody can start until the current sharer stops (default)
    ///   "hostCanPreempt" — only host/co-host can preempt the current sharer
    ///   "anyCanPreempt"  — anyone with share permission can preempt the current sharer
    @objc public private(set) var shareConflictPolicy: String = "oneattime"

    /// Whether the host has enabled local recording for co-hosts in this session.
    /// Defaults to false; updated via `.allowCoHostLocalRecording` DataChannel signal.
    @objc public private(set) dynamic var coHostLocalRecordingAllowed: Bool = false

    /// Whether the meeting is currently locked.
    @objc public private(set) dynamic var isMeetingLocked: Bool = false

    /// Whether the local participant is suspended.
    @objc public private(set) dynamic var isLocalSuspended: Bool = false

    /// Candidate identities the server currently reports as "normal" mode. Populated
    /// from `setCandidateMode`'s own response and `refreshCandidateModes()`'s GET
    /// snapshot — never from a DataChannel signal's payload. Cleared in attach()/detach().
    @objc public private(set) var candidateNormalModeIdentities: Set<String> = []

    /// Whether all participants are currently muted (host-side toggle state).
    @objc public private(set) dynamic var isAllMuted: Bool = false

    /// Whether all participants' cameras are currently locked off (host-side toggle
    /// state). Mirrors `isAllMuted` for the camera "Turn Off All Cameras" control.
    @objc public private(set) dynamic var isAllCameraMuted: Bool = false

    /// The identity of the force-spotlighted participant (first pinned, empty when none).
    /// Kept for backward-compat; prefer forceSpotlightIdentities.
    @objc public private(set) dynamic var forceSpotlightIdentity: String = ""

    /// Ordered list of host-pinned participant identities (up to 5).
    @objc public private(set) dynamic var forceSpotlightIdentities: [String] = []

    /// Accumulated lobby waiting participants: array of {"identity": ..., "displayName": ...}.
    /// Populated by lobbyJoin signals, pruned by admit/deny/admitAll.
    @objc public private(set) var lobbyWaitingParticipants: [[String: String]] = []

    /// Role info for the local participant (convenience wrapper).
    @objc public var localRoleInfo: InterRoleInfo {
        return InterRoleInfo(role: localRole, identity: localIdentity)
    }

    // MARK: - Private Properties

    private weak var roomController: InterRoomController?
    private var localIdentity: String = ""
    private var localDisplayName: String = ""
    private var serverURL: String = ""
    private var roomCode: String = ""
    private let session: URLSession

    /// T8: Tracked in-flight URLSession tasks for lifecycle cleanup.
    private var inflightTasks = Set<URLSessionDataTask>()
    private let inflightLock = NSLock()

    // MARK: - Init

    @objc public override init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10.0
        config.timeoutIntervalForResource = 15.0
        self.session = URLSession(configuration: config)
        super.init()
    }

    deinit {
        inflightLock.lock()
        let tasks = inflightTasks
        inflightTasks.removeAll()
        inflightLock.unlock()
        tasks.forEach { $0.cancel() }
        session.invalidateAndCancel()
    }

    // MARK: - Attach / Detach

    /// Attach to a room controller. Call after room is connected.
    @objc public func attach(to roomController: InterRoomController,
                             identity: String,
                             displayName: String,
                             serverURL: String,
                             roomCode: String) {
        self.roomController = roomController
        self.localIdentity = identity
        self.localDisplayName = displayName
        self.serverURL = serverURL
        self.roomCode = roomCode
        self.candidateNormalModeIdentities = []

        // Parse local role from room controller's host status
        if roomController.isHost {
            self.localRole = .host
        } else {
            self.localRole = .participant
        }

        interLogInfo(InterLog.room, "ModerationController: attached (role=%{public}@)", localRole.stringValue)
    }

    /// Detach and reset state. Call on disconnect.
    @objc public func detach() {
        roomController = nil
        localIdentity = ""
        localDisplayName = ""
        serverURL = ""
        roomCode = ""
        localRole = .participant
        isChatDisabled = false
        coHostLocalRecordingAllowed = false
        isMeetingLocked = false
        isLocalSuspended = false
        candidateNormalModeIdentities = []
        isAllMuted = false
        forceSpotlightIdentity = ""
        forceSpotlightIdentities = []
        lobbyWaitingParticipants = []
    }

    /// Update the local participant's display name. Call when the host renames this user
    /// so future outgoing control signals carry the updated name.
    @objc public func updateLocalDisplayName(_ newName: String) {
        guard !newName.isEmpty else { return }
        localDisplayName = newName
    }

    // MARK: - Role Management (9.1.3)

    /// Update local role when metadata changes (e.g. after promotion).
    ///
    /// Reconciles against the authoritative LiveKit participant metadata. This is the
    /// recovery path for cases where the one-shot `.roleChanged` DataChannel signal was
    /// missed (reconnect, late join): the server stamps `{role:...}` into the local
    /// participant's metadata, LiveKit delivers it here, and we re-derive the role.
    ///
    /// The `newRole != localRole` guard makes this idempotent — when the DataChannel
    /// signal already applied the change, the metadata callback is a no-op, so no
    /// duplicate role-change notification is emitted.
    @objc public func updateLocalRole(from metadata: String?) {
        let newRole = InterParticipantMetadata.parseRole(from: metadata)
        if newRole != localRole {
            let oldRole = localRole
            localRole = newRole
            interLogInfo(InterLog.room, "ModerationController: local role changed %{public}@ -> %{public}@",
                         oldRole.stringValue, newRole.stringValue)
            // Drive UI reconciliation through the same delegate path the
            // `.roleChanged` DataChannel signal uses, so moderation controls
            // (the ⚙️ Moderate button, permissions, badges) recover correctly.
            delegate?.moderationController(self, participantRoleChanged: localIdentity,
                                           newRole: newRole.stringValue)
        }
    }

    /// Promote or demote a participant. Server-authoritative.
    @objc public func promoteParticipant(identity: String,
                                         toRole newRole: InterParticipantRole,
                                         completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canPromoteParticipants) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }
        // Assigning or revoking co-host status is a host-only action.
        // Co-hosts can promote participants to lower roles (presenter, panelist)
        // but cannot create or remove other co-hosts.
        if (newRole == .coHost || newRole == .host) && localRole != .host {
            completion(false, makeError("Only the meeting host can assign or revoke co-host status"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
            "targetIdentity": identity,
            "newRole": newRole.stringValue,
        ]

        performPOST(endpoint: "/room/promote", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                // Broadcast role change via DataChannel
                self.sendControlSignal(type: .roleChanged, targetIdentity: identity,
                                       extraData: ["newRole": newRole.stringValue])
                self.completeOnMain {
                    // Apply locally — the DataChannel sender does not receive its own
                    // broadcast, so the host's tile would never update without this echo.
                    self.delegate?.moderationController(self, participantRoleChanged: identity,
                                                        newRole: newRole.stringValue)
                    completion(true, nil)
                }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    // MARK: - Mute Controls (9.2.1)

    /// Mute a specific participant's microphone or camera. Server-authoritative.
    @objc public func muteParticipant(identity: String,
                                      trackSource: String,
                                      completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
            "targetIdentity": identity,
            "trackSource": trackSource,
        ]

        performPOST(endpoint: "/room/mute", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                interLogInfo(InterLog.room, "ModerationController: muted %{private}@ (%{public}@)",
                             identity, trackSource)
                // Send a targeted DataChannel signal so the muted participant's
                // own UI updates immediately (same as requestMuteAll for everyone,
                // but scoped to this one participant via targetIdentity).
                if trackSource == "microphone" {
                    self.sendControlSignal(type: .requestMuteOne, targetIdentity: identity)
                }
                self.completeOnMain { completion(true, nil) }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    /// Mute all participants' audio. Server-authoritative.
    @objc public func muteAll(completion: @escaping (Bool, Int, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else {
            completion(false, 0, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
        ]

        performPOST(endpoint: "/room/mute-all", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let data):
                let json = self.parseJSON(data)
                let count = json?["mutedCount"] as? Int ?? 0
                interLogInfo(InterLog.room, "ModerationController: muted all (%d participants)", count)
                // Broadcast DataChannel signal so participants update their local UI
                self.sendControlSignal(type: .requestMuteAll)
                self.completeOnMain {
                    self.isAllMuted = true
                    completion(true, count, nil)
                }
            case .failure(let error):
                self.completeOnMain { completion(false, 0, error) }
            }
        }
    }

    /// Request all participants to unmute their microphones via DataChannel.
    /// LiveKit does not allow server-side unmute, so we broadcast a control
    /// signal and each client unmutes locally.
    @objc public func unmuteAll(completion: @escaping (Bool, Int, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else {
            completion(false, 0, makeError("Insufficient permissions"))
            return
        }

        // Clear the server-side GLOBAL mic-mute rule so participants who join AFTER this
        // unmute-all are not auto-muted. Best-effort: live participants are unmuted by the
        // DataChannel broadcast below; this POST only clears the persistent rule.
        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
        ]
        performPOST(endpoint: "/room/unmute-all", body: body) { result in
            if case .failure(let error) = result {
                interLogError(InterLog.room,
                    "ModerationController: unmute-all flag clear failed: %{public}@",
                    error.localizedDescription)
            }
        }

        sendControlSignal(type: .requestUnmuteAll)
        interLogInfo(InterLog.room, "ModerationController: broadcast requestUnmuteAll signal")
        completeOnMain {
            self.isAllMuted = false
            completion(true, 0, nil)
        }
    }

    /// Sync `isAllMuted` when THIS client receives a global mute/unmute signal
    /// sent by ANOTHER host (co-host scenario — Bug 3 fix).
    /// The local DataChannel receive path calls this so the host's "Mute All"
    /// toggle state reflects the room's true mute state even when a co-host
    /// initiated the change.
    @objc public func applyExternalGlobalMuteChanged(_ newValue: Bool) {
        // Use completeOnMain (NOT DispatchQueue.main.async): the callers in
        // _handleControlSignal are ALREADY on the main queue, where a plain
        // main.async would defer this mutation past the synchronous delegate
        // notification that immediately follows — so the delegate (and any KVO
        // observer of the dynamic isAllMuted) would read a stale value. completeOnMain
        // runs synchronously on-main so state is updated BEFORE the delegate is told,
        // and still falls back to async dispatch if ever called off-main.
        completeOnMain { [weak self] in
            self?.isAllMuted = newValue
        }
    }

    // MARK: - Disable Chat (9.2.2)

    /// Disable chat for all participants. DataChannel-based.
    @objc public func disableChat() {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canDisableChat) else { return }
        sendControlSignal(type: .disableChat)
        completeOnMain {
            self.isChatDisabled = true
            self.delegate?.moderationController(self, chatDisabledStateChanged: true)
        }
    }

    /// Re-enable chat. DataChannel-based.
    @objc public func enableChat() {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canDisableChat) else { return }
        sendControlSignal(type: .enableChat)
        completeOnMain {
            self.isChatDisabled = false
            self.delegate?.moderationController(self, chatDisabledStateChanged: false)
        }
    }

    /// Renames a participant's display name (host/co-host only).
    ///
    /// Approach 3 — server-authoritative: persists the name via `/room/rename`, which calls
    /// LiveKit `UpdateParticipant`. The SFU broadcasts the new name to every current client
    /// (so it survives camera toggles, because the *attested* name itself becomes correct)
    /// and delivers it to late joiners in `ParticipantInfo`. The DataChannel signal below
    /// stays for instant in-session propagation; the optimistic delegate call updates the
    /// renaming moderator's own view immediately (the sender does not receive its broadcast).
    @objc public func renameParticipant(identity: String, newDisplayName: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        guard !identity.isEmpty, let cleanName = Self.sanitizedDisplayName(newDisplayName) else { return }
        persistRename(targetIdentity: identity, newName: cleanName)
        sendControlSignal(type: .renameParticipant,
                          targetIdentity: identity,
                          extraData: ["newDisplayName": cleanName])
        completeOnMain {
            self.delegate?.moderationController?(self, participantRenamed: identity,
                                                 newDisplayName: cleanName)
        }
    }

    /// Whether the LOCAL participant may rename themselves. Allowed in any non-interview
    /// room, and in an interview room only for a moderator (the interviewer). Drives the
    /// self-rename UI visibility; the receive side enforces the identical rule independently
    /// so the gate holds even against a hand-crafted signal.
    @objc public var canLocalParticipantSelfRename: Bool {
        let isModerator = InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers)
        let isInterview = (roomController?.roomType == "interview")
        return isModerator || !isInterview
    }

    /// Renames the LOCAL participant's own display name for this session.
    /// Blocked only for an interviewee in an interview room (identity integrity is the
    /// point of the interview). Broadcasts `.renameParticipant` targeting self; ephemeral
    /// (reverts to the join name on rejoin).
    @objc public func renameSelf(newDisplayName: String) {
        guard canLocalParticipantSelfRename else {
            interLogInfo(InterLog.room, "ModerationController: self-rename blocked (interviewee in interview room)")
            return
        }
        guard !localIdentity.isEmpty, let cleanName = Self.sanitizedDisplayName(newDisplayName) else { return }
        persistRename(targetIdentity: localIdentity, newName: cleanName)
        sendControlSignal(type: .renameParticipant,
                          targetIdentity: localIdentity,
                          extraData: ["newDisplayName": cleanName])
        // Apply locally — the sender does not receive its own broadcast.
        completeOnMain {
            self.delegate?.moderationController?(self, participantRenamed: self.localIdentity,
                                                 newDisplayName: cleanName)
        }
    }

    /// Persist a rename to the server for AUTHENTICATED users (Approach 3). The server updates
    /// the LiveKit participant name — broadcast to all current clients and delivered to late
    /// joiners — and the room's names hash (kept across token refresh / reconnect).
    ///
    /// Guests (no access token) are skipped entirely: their rename is handled purely
    /// client-side by the DataChannel `.renameParticipant` signal plus the roster's per-session
    /// name override, so it survives camera toggles in-session without any server round-trip
    /// and does not persist after they leave. Best-effort: failures are logged.
    private func persistRename(targetIdentity: String, newName: String) {
        guard !roomCode.isEmpty, !serverURL.isEmpty else { return }
        // Skip the server call for guests — /room/rename requires auth, so it would only 401.
        // The client-side override (see InterParticipantRoster.setDisplayNameOverride) covers them.
        guard let token = roomController?.tokenService.currentAccessToken, !token.isEmpty else {
            interLogInfo(InterLog.room, "ModerationController: guest rename — client-side override only (no server persist)")
            return
        }
        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
            "targetIdentity": targetIdentity,
            "newDisplayName": newName,
        ]
        performPOST(endpoint: "/room/rename", body: body) { result in
            if case .failure(let error) = result {
                interLogError(InterLog.room, "ModerationController: /room/rename failed: %{public}@",
                              error.localizedDescription)
            }
        }
    }

    /// Sanitises a display name before it is broadcast or applied: strips control
    /// characters and newlines (prevents UI-breaking names and log injection), trims
    /// surrounding whitespace, and caps the length. Returns nil if nothing usable remains.
    /// Applied on BOTH the send and receive paths so a hand-crafted signal is also cleaned.
    static func sanitizedDisplayName(_ raw: String) -> String? {
        let scalars = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        var name = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let maxLength = 50
        if name.count > maxLength {
            name = String(name.prefix(maxLength))
        }
        return name
    }

    /// Broadcasts whether co-hosts may record locally (host only).
    @objc(setCoHostRecordingAllowed:) public func setCoHostLocalRecordingAllowed(_ allowed: Bool) {
        guard localRole == .host else { return }
        sendControlSignal(type: .allowCoHostLocalRecording,
                          extraData: ["allowed": allowed ? "1" : "0"])
        completeOnMain {
            self.coHostLocalRecordingAllowed = allowed
            self.delegate?.moderationControllerAllowCoHostLocalRecordingChanged?(self, allowed: allowed)
        }
    }

    // MARK: - Remove Participant (9.2.3)

    /// Remove a participant from the room. Server-authoritative.
    @objc public func removeParticipant(identity: String,
                                        completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canRemoveParticipant) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
            "targetIdentity": identity,
        ]

        performPOST(endpoint: "/room/remove", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                // Signal after server confirms removal so the target is only
                // notified when the removal actually succeeds.
                self.sendControlSignal(type: .participantRemoved, targetIdentity: identity)
                interLogInfo(InterLog.room, "ModerationController: removed %{private}@", identity)
                self.completeOnMain { completion(true, nil) }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    // MARK: - End Meeting For All

    /// End the meeting for every participant. Host-only. The server deletes the
    /// LiveKit room, which disconnects all participants (including the host) with
    /// a `roomDeleted` reason.
    @objc(endMeetingForAll:)
    public func endMeetingForAll(completion: @escaping (Bool, NSError?) -> Void) {
        guard localRole == .host else {
            completion(false, makeError("Only the host can end the meeting for everyone"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
        ]

        performPOST(endpoint: "/room/end", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                interLogInfo(InterLog.room, "ModerationController: ended meeting for all")
                self.completeOnMain { completion(true, nil) }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    // MARK: - Ask to Unmute (9.2.4)

    /// Send a soft unmute request to a participant via DataChannel.
    @objc public func askToUnmute(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canAskToUnmute) else { return }
        sendControlSignal(type: .askToUnmute, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: asked %{private}@ to unmute", identity)
    }

    /// Ask a specific participant to turn their camera back on (DataChannel request).
    @objc public func askToUnmuteCamera(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canAskToUnmute) else { return }
        sendControlSignal(type: .askToUnmuteCamera, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: asked %{private}@ to unmute camera", identity)
    }

    // MARK: - Host Camera Mute / Lift

    /// Host forces a specific participant's camera off.
    @objc public func muteCameraOne(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .requestMuteCameraOne, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: muteCameraOne → %{private}@", identity)
    }

    /// Host forces ALL participants' cameras off.
    @objc public func muteCameraAll() {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .requestMuteCameraAll)
        completeOnMain { self.isAllCameraMuted = true }
        interLogInfo(InterLog.room, "ModerationController: muteCameraAll broadcast")
    }

    /// Host lifts the camera lock for a specific participant.
    @objc public func liftCameraLockOne(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .liftCameraLockOne, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: liftCameraLockOne → %{private}@", identity)
    }

    /// Host lifts the camera lock for ALL participants.
    @objc public func liftCameraLockAll() {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .liftCameraLockAll)
        completeOnMain { self.isAllCameraMuted = false }
        interLogInfo(InterLog.room, "ModerationController: liftCameraLockAll broadcast")
    }

    /// Sync `isAllCameraMuted` when THIS client observes a global camera mute/lift
    /// initiated by ANOTHER moderator (co-host scenario), so this client's menu
    /// label ("Turn Off All Cameras" vs "Allow All Cameras") reflects the room's
    /// true state. Mirrors `applyExternalGlobalMuteChanged` for microphones.
    @objc public func applyExternalGlobalCameraMuteChanged(_ newValue: Bool) {
        // See applyExternalGlobalMuteChanged: same ordering fix — synchronous on-main
        // so isAllCameraMuted is updated before the delegate notification that follows
        // it in _handleControlSignal (.requestMuteCameraAll / .liftCameraLockAll).
        completeOnMain { [weak self] in
            self?.isAllCameraMuted = newValue
        }
    }

    /// Locked participant sends a camera unlock request to the host.
    /// No permission guard — any participant can send this.
    @objc public func requestCameraUnlock() {
        sendControlSignal(type: .requestCameraUnlock)
        interLogInfo(InterLog.room, "ModerationController: requestCameraUnlock sent")
    }

    /// Host approves a specific participant's camera unlock request.
    /// The Redis lock is NOT removed — participant may turn camera on once.
    @objc public func approveCameraUnlock(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .approveCameraUnlock, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: approveCameraUnlock → %{private}@", identity)
    }

    /// Host/co-host denies a participant's camera unlock request.
    /// Sends a signal so the participant can clear its pending-request flag.
    @objc public func denyCameraUnlock(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .denyCameraUnlock, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: denyCameraUnlock → %{private}@", identity)
    }

    /// Participant requests host to grant a temporary mic unmute.
    @objc public func requestMicUnlock() {
        sendControlSignal(type: .requestMicUnlock)
        interLogInfo(InterLog.room, "ModerationController: requestMicUnlock sent")
    }

    /// Host approves a specific participant's mic unlock request.
    /// Participant may unmute once; muting again requires a new request.
    @objc public func approveMicUnlock(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .approveMicUnlock, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: approveMicUnlock → %{private}@", identity)
    }

    /// Host/co-host denies a participant's mic unlock request.
    /// Sends a signal so the participant can clear its pending-request flag.
    @objc public func denyMicUnlock(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .denyMicUnlock, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: denyMicUnlock → %{private}@", identity)
    }

    /// Host broadcasts a screen-share permission mode change to all native clients.
    /// The `mode` payload is encoded in the signal's `extraData["mode"]` field.
    @objc public func broadcastScreenShareMode(_ mode: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .screenshareModeChanged, extraData: ["mode": mode])
        interLogInfo(InterLog.room, "ModerationController: broadcastScreenShareMode=%{public}@", mode)
    }

    /// Apply the initial chat permissions at meeting start WITHOUT broadcasting a DataChannel signal.
    /// Called once after all controllers are wired, so that the local client reflects the
    /// host-configured state from the very beginning of the session.
    /// - Parameter permissions: "everyone" | "hostOnly" | "disabled"
    @objc public func applyInitialChatPermissions(_ permissions: String) {
        // "hostOnly" and "disabled" both map to isChatDisabled = true.
        // The AppDelegate delegate handler gates the input field:
        //   isModerator || !isDisabled — so moderators always retain chat regardless.
        let shouldDisable = (permissions == "disabled" || permissions == "hostOnly")
        isChatDisabled = shouldDisable
        if shouldDisable {
            delegate?.moderationController(self, chatDisabledStateChanged: true)
        }
        interLogInfo(InterLog.room, "ModerationController: applyInitialChatPermissions=%{public}@ → disabled=%d",
                     permissions, shouldDisable ? 1 : 0)
    }

    /// Set the local share-conflict policy without broadcasting (used at meeting start).
    @objc public func applyInitialShareConflictPolicy(_ policy: String) {
        let valid = ["oneattime", "hostCanPreempt", "anyCanPreempt"]
        guard valid.contains(policy) else { return }
        shareConflictPolicy = policy
    }

    /// Broadcast a change to the "who can share when someone is already sharing" policy.
    /// Host/co-host only. Also persists the new policy to the server so late joiners receive it.
    @objc public func broadcastShareConflictPolicy(_ policy: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        let valid = ["oneattime", "hostCanPreempt", "anyCanPreempt"]
        guard valid.contains(policy) else { return }
        shareConflictPolicy = policy
        sendControlSignal(type: .shareConflictPolicyChanged, extraData: ["policy": policy])
        // Persist to server so late joiners receive the updated policy in the join response
        let body: [String: Any] = ["roomCode": roomCode, "callerIdentity": localIdentity, "policy": policy]
        performPOST(endpoint: "/room/share-conflict-policy", body: body) { result in
            if case .failure(let err) = result {
                interLogError(InterLog.room,
                              "ModerationController: failed to persist shareConflictPolicy: %{public}@",
                              err.localizedDescription)
            }
        }
        interLogInfo(InterLog.room, "ModerationController: broadcastShareConflictPolicy=%{public}@", policy)
    }

    /// Send a targeted signal to a specific participant asking them to stop their screen share.
    /// The sender's authority is validated by the receiver according to the current policy.
    /// - Parameter identity: The identity of the participant who is currently sharing.
    @objc public func sendStopScreenShare(toIdentity identity: String) {
        // Enforce that only participants with the required authority send this signal.
        // Policy validation at the receiver side is the authoritative check; this is a
        // defence-in-depth gate so unauthorised senders don't even produce the signal.
        let canStop: Bool
        switch shareConflictPolicy {
        case "anyCanPreempt":
            canStop = true
        case "hostCanPreempt":
            canStop = InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers)
        default:
            canStop = false
        }
        guard canStop else {
            interLogInfo(InterLog.room, "ModerationController: sendStopScreenShare blocked by policy=%{public}@",
                         shareConflictPolicy)
            return
        }
        sendControlSignal(type: .stopScreenShare, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: sent stopScreenShare → %{private}@", identity)
    }

    /// Stop ALL active screen shares at once. Host/co-host only. Broadcasts a
    /// `stopScreenShareAll` signal; every sharing client stops locally. One-shot —
    /// subsequent shares are still governed by `shareConflictPolicy`.
    @objc public func stopAllScreenShares() {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else {
            interLogInfo(InterLog.room, "ModerationController: stopAllScreenShares blocked — insufficient role")
            return
        }
        sendControlSignal(type: .stopScreenShareAll)
        interLogInfo(InterLog.room, "ModerationController: stopAllScreenShares broadcast")
    }

    // MARK: - Request to Speak / Allow to Speak

    /// Send a request-to-speak signal from a participant to the host.
    @objc public func requestToSpeak() {
        sendControlSignal(type: .requestToSpeak)
        interLogInfo(InterLog.room, "ModerationController: sent requestToSpeak")
    }

    /// Allow a participant to speak (unmute). Sent by host/cohost to a specific participant.
    @objc public func allowToSpeak(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .allowToSpeak, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: allowed %{private}@ to speak", identity)
    }

    /// Fully lift the per-participant mic mute for a specific participant.
    /// Sends a targeted DataChannel signal; the participant's client force-unmutes
    /// their track and clears the host-mute restriction so they can freely toggle
    /// their mic without the raise-hand prompt afterward.
    @objc public func unmuteParticipant(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .requestUnmuteOne, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: sent requestUnmuteOne to %{private}@", identity)
    }

    // MARK: - Screen Share Permission Signals

    /// Request permission to share screen. Persists the request to the server
    /// (Redis ZSET) for reconnect resilience, then broadcasts the DataChannel signal.
    @objc public func requestScreenShare() {
        let body: [String: Any] = [
            "roomCode": roomCode,
            "requesterIdentity": localIdentity,
        ]
        performPOST(endpoint: "/room/request-screen-share", body: body) { [weak self] _ in
            // Best-effort persistence — always send DataChannel signal regardless of server result
            self?.sendControlSignal(type: .requestScreenShare)
            interLogInfo(InterLog.room, "ModerationController: sent requestScreenShare (persisted)")
        }
    }

    /// Approve a participant's screen share request (host only).
    @objc public func approveScreenShare(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .approveScreenShare, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: approved screen share for %{private}@", identity)
    }

    /// Deny a participant's screen share request (host only).
    @objc public func denyScreenShare(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) else { return }
        sendControlSignal(type: .denyScreenShare, targetIdentity: identity)
        interLogInfo(InterLog.room, "ModerationController: denied screen share for %{private}@", identity)
    }

    // MARK: - Candidate Mode (interviewer-controlled toggle)

    /// Whether the server currently reports `identity` as being in "normal" mode.
    @objc public func isCandidateInNormalMode(_ identity: String) -> Bool {
        return candidateNormalModeIdentities.contains(identity)
    }

    /// Set a candidate's interview mode. Server-authoritative + DataChannel signal.
    ///
    /// Client guard (UI only, strictly host — co-hosts are excluded per FR2, unlike
    /// most moderation actions): the server re-checks this authoritatively
    /// (design.md §4.4 step 4), so this only fails fast with a clear message.
    @objc public func setCandidateMode(identity: String, normal: Bool,
                                       completion: @escaping (Bool, NSError?) -> Void) {
        guard localRole == .host, roomController?.roomType == "interview" else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let requestedMode = normal ? InterCandidateMode.normal : InterCandidateMode.secure
        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
            "targetIdentity": identity,
            "mode": requestedMode,
        ]

        performPOST(endpoint: "/room/candidate-mode", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let data):
                // Update from the RESPONSE's mode, not the request — the server is
                // authoritative even over what this client just asked for.
                let responseMode = InterCandidateMode.normalized(self.parseJSON(data)?["mode"])
                self.completeOnMain {
                    if responseMode == InterCandidateMode.normal {
                        self.candidateNormalModeIdentities.insert(identity)
                    } else {
                        self.candidateNormalModeIdentities.remove(identity)
                    }
                    self.sendControlSignal(type: .candidateModeChanged, targetIdentity: identity,
                                          extraData: ["mode": responseMode])
                    self.delegate?.moderationControllerCandidateModesDidChange?(self)
                    completion(true, nil)
                }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    /// GET the room's candidate-mode snapshot and replace the set. Any moderator may
    /// call this (co-hosts included, so a co-host's badge stays correct too).
    @objc public func refreshCandidateModes() {
        let query = ["roomCode": roomCode, "callerIdentity": localIdentity]
        performGET(endpoint: "/room/candidate-mode", query: query) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let data):
                let modes = self.parseJSON(data)?["modes"] as? [String: String] ?? [:]
                let normalIdentities = Set(modes.filter { $0.value == InterCandidateMode.normal }.keys)
                self.completeOnMain {
                    self.candidateNormalModeIdentities = normalIdentities
                    self.delegate?.moderationControllerCandidateModesDidChange?(self)
                }
            case .failure(let error):
                interLogError(InterLog.room, "ModerationController: refreshCandidateModes failed: %{public}@",
                             error.localizedDescription)
            }
        }
    }

    /// Whether a `.candidateModeChanged` signal should be treated as a reason to ask
    /// the server — never as a reason to apply its payload. Factored out of the
    /// receive-path gate so AC12 can test it directly, without a live room: when the
    /// signal targets the local identity (the candidate asking about itself), it is
    /// always worth asking, because the generic `hostOnlySignalTypes` gate has already
    /// verified the sender is a moderator before this case runs. When the signal
    /// targets someone else, only a local participant who can itself moderate
    /// (`.canMuteOthers`) — a fellow co-host refreshing its own badge snapshot — has
    /// any use for the moderator-only snapshot; a bystander candidate must not call it.
    static func shouldRefetchCandidateMode(targetIsLocal: Bool, localRole: InterParticipantRole) -> Bool {
        if targetIsLocal {
            return true
        }
        return InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers)
    }

    // MARK: - Lock Meeting (9.2.6)

    /// Lock the meeting (prevent new joins). Server-authoritative + DataChannel broadcast.
    @objc public func lockMeeting(completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canLockMeeting) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
        ]

        performPOST(endpoint: "/room/lock", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                self.sendControlSignal(type: .meetingLocked)
                self.completeOnMain {
                    self.isMeetingLocked = true
                    self.delegate?.moderationController(self, meetingLockStateChanged: true)
                    completion(true, nil)
                }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    /// Unlock the meeting. Server-authoritative + DataChannel broadcast.
    @objc public func unlockMeeting(completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canLockMeeting) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
        ]

        performPOST(endpoint: "/room/unlock", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                self.sendControlSignal(type: .meetingUnlocked)
                self.completeOnMain {
                    self.isMeetingLocked = false
                    self.delegate?.moderationController(self, meetingLockStateChanged: false)
                    completion(true, nil)
                }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    // MARK: - Suspend (9.2.7)

    /// Suspend a participant. Server-authoritative + DataChannel notification.
    @objc public func suspendParticipant(identity: String,
                                         completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canSuspendParticipant) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
            "targetIdentity": identity,
        ]

        performPOST(endpoint: "/room/suspend", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                self.sendControlSignal(type: .suspended, targetIdentity: identity)
                interLogInfo(InterLog.room, "ModerationController: suspended %{private}@", identity)
                self.completeOnMain {
                    self.delegate?.moderationController(self, participantSuspendStateChanged: identity,
                                                       isSuspended: true)
                    completion(true, nil)
                }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    /// Unsuspend a participant. Server-authoritative + DataChannel notification.
    @objc public func unsuspendParticipant(identity: String,
                                           completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canSuspendParticipant) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
            "targetIdentity": identity,
        ]

        performPOST(endpoint: "/room/unsuspend", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                self.sendControlSignal(type: .unsuspended, targetIdentity: identity)
                interLogInfo(InterLog.room, "ModerationController: unsuspended %{private}@", identity)
                self.completeOnMain {
                    self.delegate?.moderationController(self, participantSuspendStateChanged: identity,
                                                       isSuspended: false)
                    completion(true, nil)
                }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    // MARK: - Force Spotlight (9.2.8)

    /// Add a participant to the host-pinned spotlight list (up to 5 simultaneously).
    /// If the identity is already pinned, or 5 are already pinned, this is a no-op.
    @objc public func addPinnedParticipant(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canForceSpotlight) else { return }
        var list = forceSpotlightIdentities
        guard !list.contains(identity) else { return }   // already pinned — no-op
        guard list.count < 5 else { return }             // cap at 5
        list.append(identity)
        let pinnedList = list.joined(separator: "|")
        sendControlSignal(type: .forceSpotlight, extraData: ["pinnedList": pinnedList])
        completeOnMain {
            self.forceSpotlightIdentities = list
            self.forceSpotlightIdentity = list.first ?? ""
            self.delegate?.moderationController(self, forceSpotlightOnParticipants: list)
        }
    }

    /// Remove a participant from the host-pinned spotlight list.
    /// If the identity is not pinned this is a no-op. If the list becomes empty,
    /// fires `moderationControllerDidClearForceSpotlight` instead.
    @objc public func removePinnedParticipant(identity: String) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canForceSpotlight) else { return }
        var list = forceSpotlightIdentities
        guard let idx = list.firstIndex(of: identity) else { return }   // not pinned — no-op
        list.remove(at: idx)
        if list.isEmpty {
            sendControlSignal(type: .clearForceSpotlight)
            completeOnMain {
                self.forceSpotlightIdentities = []
                self.forceSpotlightIdentity = ""
                self.delegate?.moderationControllerDidClearForceSpotlight(self)
            }
        } else {
            let pinnedList = list.joined(separator: "|")
            sendControlSignal(type: .forceSpotlight, extraData: ["pinnedList": pinnedList])
            completeOnMain {
                self.forceSpotlightIdentities = list
                self.forceSpotlightIdentity = list.first ?? ""
                self.delegate?.moderationController(self, forceSpotlightOnParticipants: list)
            }
        }
    }

    /// Clear all forced spotlights. DataChannel-based.
    @objc public func clearForceSpotlight() {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canForceSpotlight) else { return }
        sendControlSignal(type: .clearForceSpotlight)
        completeOnMain {
            self.forceSpotlightIdentities = []
            self.forceSpotlightIdentity = ""
            self.delegate?.moderationControllerDidClearForceSpotlight(self)
        }
    }

    /// Broadcast an authoritative forced-spotlight list to all remote clients.
    /// Use when the list has already been updated locally (e.g. a pinned participant
    /// left the meeting) and only the DataChannel signal needs to be re-sent.
    /// Requires host permission; no-op otherwise.
    @objc public func broadcastForcedSpotlightList(_ identities: [String]) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canForceSpotlight) else { return }
        if identities.isEmpty {
            clearForceSpotlight()
        } else {
            let pinnedList = identities.joined(separator: "|")
            sendControlSignal(type: .forceSpotlight, extraData: ["pinnedList": pinnedList])
            completeOnMain {
                self.forceSpotlightIdentities = identities
                self.forceSpotlightIdentity = identities.first ?? ""
                // No delegate call here — the layout manager already updated locally.
            }
        }
    }

    // MARK: - Lobby Management (9.3)

    /// Poll the server for the current list of lobby waiting participants.
    /// Calls `GET /room/lobby/list/:code?callerIdentity=...` and updates
    /// `lobbyWaitingParticipants`. Notifies the delegate for each newly-seen identity.
    @objc public func pollLobbyList(completion: @escaping (Bool) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canAdmitFromLobby) else {
            completion(false)
            return
        }

        guard !roomCode.isEmpty, !localIdentity.isEmpty else {
            completion(false)
            return
        }

        let encodedIdentity = localIdentity.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? localIdentity
        let encodedRoomCode = roomCode.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? roomCode
        let urlString = "\(serverURL)/room/lobby/list/\(encodedRoomCode)?callerIdentity=\(encodedIdentity)"
        guard let url = URL(string: urlString) else {
            completion(false)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        if let token = roomController?.tokenService.currentAccessToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        var taskRef: URLSessionDataTask?
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            if let t = taskRef {
                self?.inflightLock.lock()
                self?.inflightTasks.remove(t)
                self?.inflightLock.unlock()
            }

            guard let self = self else { return }

            if error != nil || data == nil {
                self.completeOnMain { completion(false) }
                return
            }

            guard let httpResp = response as? HTTPURLResponse,
                  (200..<300).contains(httpResp.statusCode),
                  let json = self.parseJSON(data!) else {
                self.completeOnMain { completion(false) }
                return
            }

            guard let participantsArr = json["participants"] as? [[String: Any]] else {
                self.completeOnMain { completion(false) }
                return
            }

            self.completeOnMain {
                let knownIdentities = Set(self.lobbyWaitingParticipants.compactMap { $0["identity"] })
                var updated: [[String: String]] = []

                for dict in participantsArr {
                    guard let ident = dict["identity"] as? String else { continue }
                    let name = dict["displayName"] as? String ?? ident
                    updated.append(["identity": ident, "displayName": name])

                    if !knownIdentities.contains(ident) {
                        // New participant — notify delegate
                        self.delegate?.moderationController?(self, lobbyParticipantJoined: ident, displayName: name)
                    }
                }

                // Remove departed participants from the delegate
                let serverIdentities = Set(updated.compactMap { $0["identity"] })
                for known in self.lobbyWaitingParticipants {
                    if let ident = known["identity"], !serverIdentities.contains(ident) {
                        // No longer in the server's lobby — they left, or were admitted/denied
                        // out-of-band. Tell the host UI to drop the row so it converges.
                        self.delegate?.moderationController?(self, lobbyParticipantLeft: ident)
                    }
                }

                self.lobbyWaitingParticipants = updated
                completion(true)
            }
        }
        taskRef = task
        inflightLock.lock()
        inflightTasks.insert(task)
        inflightLock.unlock()
        task.resume()
    }

    /// Admit a participant from the lobby. Server-authoritative.
    @objc public func admitFromLobby(identity: String,
                                     displayName: String,
                                     completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canAdmitFromLobby) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
            "targetIdentity": identity,
            "targetDisplayName": displayName,
        ]

        performPOST(endpoint: "/room/admit", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                self.completeOnMain {
                    self.lobbyWaitingParticipants.removeAll { $0["identity"] == identity }
                    interLogInfo(InterLog.room, "ModerationController: admitted %{private}@ from lobby", identity)
                    completion(true, nil)
                }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    /// Admit all participants from the lobby. Server-authoritative.
    @objc public func admitAllFromLobby(completion: @escaping (Bool, Int, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canAdmitFromLobby) else {
            completion(false, 0, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
        ]

        performPOST(endpoint: "/room/admit-all", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let data):
                let json = self.parseJSON(data)
                let count = json?["admittedCount"] as? Int ?? 0
                self.completeOnMain {
                    self.lobbyWaitingParticipants.removeAll()
                    interLogInfo(InterLog.room, "ModerationController: admitted all (%d) from lobby", count)
                    completion(true, count, nil)
                }
            case .failure(let error):
                self.completeOnMain { completion(false, 0, error) }
            }
        }
    }

    /// Deny a participant from the lobby. Server-authoritative.
    @objc public func denyFromLobby(identity: String,
                                    completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canAdmitFromLobby) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
            "targetIdentity": identity,
        ]

        performPOST(endpoint: "/room/deny", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                self.completeOnMain {
                    self.lobbyWaitingParticipants.removeAll { $0["identity"] == identity }
                    interLogInfo(InterLog.room, "ModerationController: denied %{private}@ from lobby", identity)
                    completion(true, nil)
                }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    /// Enable the lobby/waiting room. Server-authoritative.
    @objc public func enableLobby(completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canAdmitFromLobby) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
        ]

        performPOST(endpoint: "/room/lobby/enable", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                // Broadcast so other moderators' in-call lobby toggles converge.
                self.sendControlSignal(type: .lobbyStateChanged, extraData: ["enabled": "1"])
                self.completeOnMain { completion(true, nil) }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    /// Disable the lobby/waiting room. Server-authoritative.
    @objc public func disableLobby(completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canAdmitFromLobby) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
        ]

        performPOST(endpoint: "/room/lobby/disable", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                // Broadcast so other moderators' in-call lobby toggles converge.
                self.sendControlSignal(type: .lobbyStateChanged, extraData: ["enabled": "0"])
                self.completeOnMain { completion(true, nil) }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    // MARK: - Password Management (9.4)

    /// Set or change the meeting password. Server-authoritative.
    @objc public func setPassword(_ password: String,
                                  completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canManagePassword) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
            "password": password,
        ]

        performPOST(endpoint: "/room/password", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                interLogInfo(InterLog.room, "ModerationController: password set")
                self.completeOnMain { completion(true, nil) }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    /// Remove the meeting password. Server-authoritative.
    @objc public func removePassword(completion: @escaping (Bool, NSError?) -> Void) {
        guard InterPermissionMatrix.role(localRole, hasPermission: .canManagePassword) else {
            completion(false, makeError("Insufficient permissions"))
            return
        }

        let body: [String: Any] = [
            "roomCode": roomCode,
            "callerIdentity": localIdentity,
            "password": NSNull(),
        ]

        performPOST(endpoint: "/room/password", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                interLogInfo(InterLog.room, "ModerationController: password removed")
                self.completeOnMain { completion(true, nil) }
            case .failure(let error):
                self.completeOnMain { completion(false, error) }
            }
        }
    }

    // MARK: - Receive Control Signals

    /// Process an incoming control signal from the DataChannel.
    /// Called by the chat controller when it receives a Phase 9 signal type.
    /// Host-only control-signal types: these drive moderation state or UI that only a
    /// host/co-host may legitimately initiate. The receive path verifies the (attested)
    /// sender holds a moderator role before acting (in_call.md C10). Participant→host
    /// REQUEST signals (raiseHand, requestToSpeak, requestScreenShare, request*Unlock,
    /// lobbyJoin) are deliberately excluded — anyone may send those. Types that already
    /// carry their own per-case sender-role check (approve/deny/rename/sharePolicy/
    /// stopScreenShare*) are also excluded to leave their existing logic untouched.
    private static let hostOnlySignalTypes: Set<InterControlSignalType> = [
        .disableChat, .enableChat,
        .askToUnmute, .askToUnmuteCamera,
        .meetingLocked, .meetingUnlocked,
        .suspended, .unsuspended,
        .forceSpotlight, .clearForceSpotlight,
        .participantRemoved, .roleChanged,
        .requestUnmuteAll, .requestMuteAll,
        .requestMuteOne, .requestUnmuteOne,
        .allowToSpeak,
        .approveScreenShare, .denyScreenShare,
        .requestMuteCameraOne, .requestMuteCameraAll,
        .liftCameraLockOne, .liftCameraLockAll,
        .screenshareModeChanged,
        .lobbyStateChanged,
        .candidateModeChanged,
    ]

    public func handleControlSignal(_ signal: InterControlSignal) {
        // DataChannel callbacks arrive off-main; dispatch all state mutations
        // and delegate invocations to the main queue.
        completeOnMain { [weak self] in
            guard let self = self else { return }
            self._handleControlSignal(signal)
        }
    }

    /// Internal handler executed on the main queue.
    private func _handleControlSignal(_ signal: InterControlSignal) {
        let targetIsLocal = signal.targetIdentity == localIdentity
        let senderIsLocal = signal.senderIdentity == localIdentity

        // SECURITY (in_call.md C10): host-only signals must originate from a moderator.
        // `signal.senderIdentity` is the LiveKit-attested identity (reconciled in
        // InterChatController before forwarding) and the role is read from the sender's
        // server-stamped metadata (tokens do not grant canUpdateOwnMetadata), so this is
        // authoritative. The server remains the source of truth for permanent state
        // (remove/mute/lock via validateModerator); this blocks spoofed client-side
        // state/UI changes. Own broadcasts (senderIsLocal) are trusted at send time.
        if !senderIsLocal && Self.hostOnlySignalTypes.contains(signal.type) {
            let senderRole = roomController?.role(forParticipantIdentity: signal.senderIdentity) ?? .participant
            guard InterPermissionMatrix.role(senderRole, hasPermission: .canMuteOthers) else {
                interLogInfo(InterLog.room,
                    "ModerationController: discarded host-only signal type=%d from unprivileged sender %{private}@",
                    signal.type.rawValue, signal.senderIdentity)
                return
            }
        }

        switch signal.type {
        case .disableChat:
            isChatDisabled = true
            // Moderators keep their chat input — only participants are blocked.
            let isModerator = InterPermissionMatrix.role(localRole, hasPermission: .canDisableChat)
            delegate?.moderationController(self, chatDisabledStateChanged: !isModerator)

        case .enableChat:
            isChatDisabled = false
            delegate?.moderationController(self, chatDisabledStateChanged: false)

        case .askToUnmute:
            if targetIsLocal {
                delegate?.moderationController(self, receivedUnmuteRequest: signal.senderIdentity,
                                               displayName: signal.senderName)
            }

        case .askToUnmuteCamera:
            if targetIsLocal {
                delegate?.moderationController?(self, receivedCameraUnmuteRequest: signal.senderIdentity,
                                                displayName: signal.senderName)
            }

        case .meetingLocked:
            isMeetingLocked = true
            delegate?.moderationController(self, meetingLockStateChanged: true)

        case .meetingUnlocked:
            isMeetingLocked = false
            delegate?.moderationController(self, meetingLockStateChanged: false)

        case .suspended:
            if targetIsLocal {
                isLocalSuspended = true
                delegate?.moderationController(self, participantSuspendStateChanged: localIdentity,
                                               isSuspended: true)
            } else if let target = signal.targetIdentity {
                delegate?.moderationController(self, participantSuspendStateChanged: target,
                                               isSuspended: true)
            }

        case .unsuspended:
            if targetIsLocal {
                isLocalSuspended = false
                delegate?.moderationController(self, participantSuspendStateChanged: localIdentity,
                                               isSuspended: false)
            } else if let target = signal.targetIdentity {
                delegate?.moderationController(self, participantSuspendStateChanged: target,
                                               isSuspended: false)
            }

        case .forceSpotlight:
            // Extract the full pinned list from extraData (new format).
            // Fall back to targetIdentity for signals from older clients.
            let pinnedList: [String]
            if let raw = signal.extraData?["pinnedList"], !raw.isEmpty {
                pinnedList = raw.split(separator: "|").map(String.init)
            } else if let target = signal.targetIdentity, !target.isEmpty {
                pinnedList = [target]
            } else {
                pinnedList = []
            }
            forceSpotlightIdentities = pinnedList
            forceSpotlightIdentity = pinnedList.first ?? ""
            if pinnedList.isEmpty {
                delegate?.moderationControllerDidClearForceSpotlight(self)
            } else {
                delegate?.moderationController(self, forceSpotlightOnParticipants: pinnedList)
            }

        case .clearForceSpotlight:
            forceSpotlightIdentities = []
            forceSpotlightIdentity = ""
            delegate?.moderationControllerDidClearForceSpotlight(self)

        case .participantRemoved:
            if targetIsLocal {
                delegate?.moderationControllerLocalParticipantWasRemoved(self)
            }

        case .roleChanged:
            if let target = signal.targetIdentity, let newRole = signal.extraData?["newRole"] {
                let role = InterParticipantRole.from(string: newRole)
                if target == localIdentity {
                    localRole = role
                }
                delegate?.moderationController(self, participantRoleChanged: target, newRole: newRole)
            }

        case .lobbyJoin:
            if let target = signal.targetIdentity {
                // Track the participant so the panel can be populated on first open
                if !lobbyWaitingParticipants.contains(where: { $0["identity"] == target }) {
                    lobbyWaitingParticipants.append(["identity": target, "displayName": signal.senderName])
                }
                delegate?.moderationController?(self, lobbyParticipantJoined: target,
                                                displayName: signal.senderName)
            }

        case .requestUnmuteAll:
            interLogInfo(InterLog.room, "ModerationController: received requestUnmuteAll from %{public}@", signal.senderName)
            // Keep THIS client's authoritative global-mute flag in sync for ALL clients
            // (co-hosts included), mirroring the camera lift-all path. Without this a
            // co-host's isAllMuted stayed stale, so a co-host promoted during / present
            // for a mute-all session saw the wrong cause-derived menu label.
            applyExternalGlobalMuteChanged(false)
            delegate?.moderationControllerReceivedUnmuteAllRequest?(self)

        case .requestMuteAll:
            interLogInfo(InterLog.room, "ModerationController: received requestMuteAll from %{public}@", signal.senderName)
            applyExternalGlobalMuteChanged(true)
            delegate?.moderationControllerReceivedMuteAllRequest?(self)

        case .requestMuteOne:
            if targetIsLocal {
                interLogInfo(InterLog.room, "ModerationController: received requestMuteOne from %{public}@", signal.senderName)
                delegate?.moderationControllerReceivedMuteOneRequest?(self)
            }

        case .requestUnmuteOne:
            if targetIsLocal {
                interLogInfo(InterLog.room, "ModerationController: received requestUnmuteOne from %{public}@", signal.senderName)
                delegate?.moderationControllerReceivedUnmuteOneRequest?(self)
            }

        case .requestToSpeak:
            interLogInfo(InterLog.room, "ModerationController: %{public}@ requests to speak", signal.senderName)
            delegate?.moderationController?(self, receivedSpeakRequest: signal.senderIdentity,
                                            displayName: signal.senderName)

        case .allowToSpeak:
            if targetIsLocal {
                interLogInfo(InterLog.room, "ModerationController: host allowed us to speak")
                delegate?.moderationControllerReceivedAllowToSpeak?(self)
            }

        case .requestScreenShare:
            interLogInfo(InterLog.room, "ModerationController: %{public}@ requests screen share", signal.senderName)
            delegate?.moderationController?(self, receivedScreenShareRequest: signal.senderIdentity,
                                            displayName: signal.senderName)

        case .approveScreenShare:
            if targetIsLocal {
                interLogInfo(InterLog.room, "ModerationController: host approved our screen share")
                delegate?.moderationControllerScreenShareRequestApproved?(self)
            }

        case .denyScreenShare:
            if targetIsLocal {
                interLogInfo(InterLog.room, "ModerationController: host denied our screen share")
                delegate?.moderationControllerScreenShareRequestDenied?(self)
            }

        case .requestMuteCameraOne:
            if targetIsLocal {
                interLogInfo(InterLog.room, "ModerationController: received requestMuteCameraOne")
                delegate?.moderationControllerReceivedCameraMuteOne?(self)
            } else if senderIsLocal {
                // Host sent it — notify delegate to update the remote tile badge.
                // Guard non-empty: an empty identity would corrupt tile state.
                if let target = signal.targetIdentity, !target.isEmpty {
                    delegate?.moderationController?(self, shouldApplyCameraMuteForParticipant: target)
                }
            }

        case .requestMuteCameraAll:
            if senderIsLocal {
                interLogInfo(InterLog.room, "ModerationController: broadcast requestMuteCameraAll")
            } else {
                interLogInfo(InterLog.room, "ModerationController: received requestMuteCameraAll from %{public}@", signal.senderName)
                // Keep this client's host-side toggle label in sync when a co-host
                // initiated the global camera mute.
                applyExternalGlobalCameraMuteChanged(true)
                delegate?.moderationControllerReceivedCameraMuteAll?(self)
            }

        case .liftCameraLockOne:
            if targetIsLocal {
                interLogInfo(InterLog.room, "ModerationController: received liftCameraLockOne")
                delegate?.moderationControllerReceivedCameraLiftOne?(self)
            } else if senderIsLocal {
                if let target = signal.targetIdentity, !target.isEmpty {
                    delegate?.moderationController?(self, shouldLiftCameraLockForParticipant: target)
                }
            }

        case .liftCameraLockAll:
            if senderIsLocal {
                interLogInfo(InterLog.room, "ModerationController: broadcast liftCameraLockAll")
            } else {
                interLogInfo(InterLog.room, "ModerationController: received liftCameraLockAll from %{public}@", signal.senderName)
                // Keep this client's host-side toggle label in sync when a co-host
                // initiated the global camera lift.
                applyExternalGlobalCameraMuteChanged(false)
                delegate?.moderationControllerReceivedCameraLiftAll?(self)
            }

        case .screenshareModeChanged:
            // Non-sender participants (including co-hosts) sync their UI to the new mode.
            if !senderIsLocal, let mode = signal.extraData?["mode"] {
                interLogInfo(InterLog.room, "ModerationController: received screenshareModeChanged mode=%{public}@", mode)
                delegate?.moderationController?(self, receivedScreenShareModeChange: mode)
            }

        case .requestCameraUnlock:
            // A locked participant is asking the host to unlock their camera.
            // Only local moderators (host/co-host) handle this; participants ignore it.
            if !senderIsLocal && InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) {
                let senderIdentity = signal.senderIdentity
                let senderName = signal.senderName
                interLogInfo(InterLog.room, "ModerationController: received requestCameraUnlock from %{private}@", senderName)
                delegate?.moderationController?(self, receivedCameraUnlockRequest: senderIdentity, displayName: senderName)
            }

        case .approveCameraUnlock:
            // Host approved our camera unlock request — apply only if the signal
            // targets us AND the sender holds a privileged role (canMuteOthers).
            // Role is read from the sender's live LiveKit participant metadata so
            // it is correct from the moment they join — no bootstrap race.
            // This is defense-in-depth: the proper fix is server-authoritative
            // delivery (see TODO: route approveCameraUnlock via server).
            if targetIsLocal {
                let senderIdentity = signal.senderIdentity
                let senderRole = roomController?.role(forParticipantIdentity: senderIdentity) ?? .participant
                guard InterPermissionMatrix.role(senderRole, hasPermission: .canMuteOthers) else {
                    interLogInfo(InterLog.room,
                        "ModerationController: discarded approveCameraUnlock from unprivileged sender %{private}@",
                        senderIdentity)
                    break
                }
                interLogInfo(InterLog.room, "ModerationController: camera unlock approved by host")
                delegate?.moderationControllerCameraUnlockApproved?(self)
            }

        case .requestMicUnlock:
            // A mic-locked participant is asking the host for a temporary unmute.
            // Only local moderators (host/co-host) handle this; participants ignore it.
            if !senderIsLocal && InterPermissionMatrix.role(localRole, hasPermission: .canMuteOthers) {
                let senderIdentity = signal.senderIdentity
                let senderName = signal.senderName
                interLogInfo(InterLog.room,
                    "ModerationController: received requestMicUnlock from %{private}@", senderName)
                delegate?.moderationController?(self,
                                               receivedMicUnlockRequest: senderIdentity,
                                               displayName: senderName)
            }

        case .approveMicUnlock:
            // Host approved our mic unlock — apply only if targeted at us and sender is privileged.
            if targetIsLocal {
                let senderIdentity = signal.senderIdentity
                let senderRole = roomController?.role(forParticipantIdentity: senderIdentity) ?? .participant
                guard InterPermissionMatrix.role(senderRole, hasPermission: .canMuteOthers) else {
                    interLogInfo(InterLog.room,
                        "ModerationController: discarded approveMicUnlock from unprivileged sender %{private}@",
                        senderIdentity)
                    break
                }
                interLogInfo(InterLog.room, "ModerationController: mic unlock approved by host")
                delegate?.moderationControllerMicUnlockApproved?(self)
            }

        case .denyCameraUnlock:
            // Host/co-host denied our camera unlock request — clear the pending flag.
            if targetIsLocal {
                let senderIdentity = signal.senderIdentity
                let senderRole = roomController?.role(forParticipantIdentity: senderIdentity) ?? .participant
                guard InterPermissionMatrix.role(senderRole, hasPermission: .canMuteOthers) else {
                    interLogInfo(InterLog.room,
                        "ModerationController: discarded denyCameraUnlock from unprivileged sender %{private}@",
                        senderIdentity)
                    break
                }
                interLogInfo(InterLog.room, "ModerationController: camera unlock denied by host")
                delegate?.moderationControllerCameraUnlockDenied?(self)
            }

        case .denyMicUnlock:
            // Host/co-host denied our mic unlock request — clear the pending flag.
            if targetIsLocal {
                let senderIdentity = signal.senderIdentity
                let senderRole = roomController?.role(forParticipantIdentity: senderIdentity) ?? .participant
                guard InterPermissionMatrix.role(senderRole, hasPermission: .canMuteOthers) else {
                    interLogInfo(InterLog.room,
                        "ModerationController: discarded denyMicUnlock from unprivileged sender %{private}@",
                        senderIdentity)
                    break
                }
                interLogInfo(InterLog.room, "ModerationController: mic unlock denied by host")
                delegate?.moderationControllerMicUnlockDenied?(self)
            }

        case .renameParticipant:
            // Accept a rename when the sender is a moderator (host/co-host renaming anyone)
            // OR it is a self-rename in a non-interview room. Blocks: an interviewee
            // renaming themselves, and any non-moderator renaming someone else. The sender
            // identity is the LiveKit-attested one (reconciled in InterChatController) and
            // the role is read from server-stamped metadata, so this cannot be spoofed.
            let senderIdentity = signal.senderIdentity
            let senderRole = roomController?.role(forParticipantIdentity: senderIdentity) ?? .participant
            let isModerator = InterPermissionMatrix.role(senderRole, hasPermission: .canMuteOthers)
            let isSelfRename = (signal.targetIdentity == senderIdentity)
            let isInterview = (roomController?.roomType == "interview")
            guard isModerator || (isSelfRename && !isInterview) else {
                interLogInfo(InterLog.room,
                    "ModerationController: discarded renameParticipant from unauthorised sender %{private}@",
                    senderIdentity)
                break
            }
            if let target = signal.targetIdentity,
               let rawName = signal.extraData?["newDisplayName"],
               let newName = Self.sanitizedDisplayName(rawName) {
                delegate?.moderationController?(self, participantRenamed: target, newDisplayName: newName)
            }

        case .allowCoHostLocalRecording:
            let senderIdentity = signal.senderIdentity
            let senderRole = roomController?.role(forParticipantIdentity: senderIdentity) ?? .participant
            guard senderRole == .host else {
                interLogInfo(InterLog.room,
                    "ModerationController: discarded allowCoHostLocalRecording from non-host sender %{private}@",
                    senderIdentity)
                break
            }
            let allowed = signal.extraData?["allowed"] == "1"
            coHostLocalRecordingAllowed = allowed
            delegate?.moderationControllerAllowCoHostLocalRecordingChanged?(self, allowed: allowed)

        case .shareConflictPolicyChanged:
            // Policy updates are broadcast by the host — accept only from privileged senders.
            if !senderIsLocal {
                let senderIdentity = signal.senderIdentity
                let senderRole = roomController?.role(forParticipantIdentity: senderIdentity) ?? .participant
                guard InterPermissionMatrix.role(senderRole, hasPermission: .canMuteOthers) else {
                    interLogInfo(InterLog.room,
                        "ModerationController: discarded shareConflictPolicyChanged from unprivileged sender %{private}@",
                        senderIdentity)
                    break
                }
                if let policy = signal.extraData?["policy"] {
                    let valid = ["oneattime", "hostCanPreempt", "anyCanPreempt"]
                    guard valid.contains(policy) else { break }
                    shareConflictPolicy = policy
                    interLogInfo(InterLog.room,
                        "ModerationController: shareConflictPolicy changed to %{public}@ by %{private}@",
                        policy, senderIdentity)
                    delegate?.moderationController?(self, receivedShareConflictPolicyChange: policy)
                }
            }

        case .lobbyStateChanged:
            // A moderator enabled/disabled the waiting room. The generic hostOnlySignalTypes
            // gate above already discarded unprivileged senders, so we can apply directly.
            if !senderIsLocal, let raw = signal.extraData?["enabled"] {
                let enabled = (raw == "1")
                interLogInfo(InterLog.room,
                    "ModerationController: lobby %{public}@ by %{private}@",
                    enabled ? "enabled" : "disabled", signal.senderIdentity)
                delegate?.moderationController?(self, receivedLobbyStateChange: enabled)
            }

        case .candidateModeChanged:
            // The signal only means "ask the server"; extraData["mode"] is untrusted
            // and never applied. The generic hostOnlySignalTypes gate above already
            // discarded an unprivileged non-local sender; this per-case gate is
            // factored out as `shouldRefetchCandidateMode` so it is directly testable.
            // It checks the LOCAL participant's own role for the "targets someone
            // else" branch — not the sender's, which the outer gate already verified —
            // so a bystander candidate doesn't call the moderator-only snapshot on
            // every other candidate's toggle.
            if Self.shouldRefetchCandidateMode(targetIsLocal: targetIsLocal, localRole: localRole) {
                if targetIsLocal {
                    delegate?.moderationControllerLocalCandidateModeSignalled?(self)
                } else {
                    refreshCandidateModes()
                }
            }

        case .stopScreenShare:
            // A targeted signal asking the local participant to stop their active screen share.
            // Validate:
            //   1. The signal is targeted at us specifically.
            //   2. The sender has the authority to preempt us under the current policy.
            if targetIsLocal && !senderIsLocal {
                let senderIdentity = signal.senderIdentity
                let senderRole = roomController?.role(forParticipantIdentity: senderIdentity) ?? .participant
                let authorised: Bool
                switch shareConflictPolicy {
                case "anyCanPreempt":
                    authorised = true
                case "hostCanPreempt":
                    authorised = InterPermissionMatrix.role(senderRole, hasPermission: .canMuteOthers)
                default:
                    // "oneattime" — nobody should be sending this unless the policy changed
                    // in transit; discard to prevent spoofed preemption.
                    authorised = false
                }
                if authorised {
                    interLogInfo(InterLog.room,
                        "ModerationController: received stopScreenShare from %{private}@ (policy=%{public}@)",
                        senderIdentity, shareConflictPolicy)
                    delegate?.moderationControllerReceivedStopScreenShare?(self,
                        requestedByIdentity: senderIdentity)
                } else {
                    interLogInfo(InterLog.room,
                        "ModerationController: discarded stopScreenShare from %{private}@ — unauthorised under policy=%{public}@",
                        senderIdentity, shareConflictPolicy)
                }
            }

        case .stopScreenShareAll:
            // Broadcast from a moderator to stop everyone's screen share. Validate the
            // sender actually has moderator authority before acting (defence in depth);
            // ignore our own broadcast (we stop our share locally at send time).
            if !senderIsLocal {
                let senderIdentity = signal.senderIdentity
                let senderRole = roomController?.role(forParticipantIdentity: senderIdentity) ?? .participant
                if InterPermissionMatrix.role(senderRole, hasPermission: .canMuteOthers) {
                    interLogInfo(InterLog.room,
                        "ModerationController: received stopScreenShareAll from %{private}@", senderIdentity)
                    delegate?.moderationControllerReceivedStopScreenShareAll?(self,
                        requestedByIdentity: senderIdentity)
                } else {
                    interLogInfo(InterLog.room,
                        "ModerationController: discarded stopScreenShareAll from %{private}@ — unauthorised",
                        senderIdentity)
                }
            }

        default:
            break
        }
    }

    // MARK: - Private: Send Control Signal

    private func sendControlSignal(type: InterControlSignalType,
                                   targetIdentity: String? = nil,
                                   extraData: [String: String]? = nil) {
        guard let rc = roomController, rc.connectionState == .connected else { return }

        let signal = InterControlSignal(
            type: type,
            senderIdentity: localIdentity,
            senderName: localDisplayName,
            targetIdentity: targetIdentity,
            extraData: extraData
        )

        guard let data = signal.toJSONData() else {
            interLogError(InterLog.room, "ModerationController: failed to encode control signal")
            return
        }

        Task {
            do {
                let localParticipant = rc.publisher.localParticipant
                try await localParticipant?.publish(data: data, options: DataPublishOptions(
                    topic: "control",
                    reliable: true
                ))
                interLogDebug(InterLog.room, "ModerationController: sent control signal type=%d", type.rawValue)
            } catch {
                interLogError(InterLog.room, "ModerationController: control signal publish failed: %{public}@",
                              error.localizedDescription)
            }
        }
    }

    // MARK: - Private: HTTP

    private func performPOST(endpoint: String,
                              body: [String: Any],
                              completion: @escaping (Result<Data, NSError>) -> Void) {
        let urlString = "\(serverURL)\(endpoint)"
        guard let url = URL(string: urlString) else {
            completion(.failure(makeError("Invalid URL: \(urlString)")))
            return
        }

        guard let tokenService = roomController?.tokenService else {
            completion(.failure(makeError("No active session for moderation request")))
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } catch {
            completion(.failure(makeError("Failed to serialize request body")))
            return
        }

        // Route through the token service's authenticated path so a 401
        // TOKEN_EXPIRED triggers a silent refresh-and-retry. The host's access
        // token can expire mid-call; without this, EVERY moderation HTTP action
        // (promote / mute / camera-lock) 401s and fails silently until the host
        // rejoins — the root cause of "block mic / stop video stopped working"
        // after a failed co-host promote. performAuthenticatedRequest sets the
        // Authorization header itself.
        tokenService.performAuthenticatedRequest(request) { [weak self] data, response, error in
            if let error = error {
                completion(.failure(error as NSError))
                return
            }

            guard let httpResponse = response as? HTTPURLResponse,
                  let data = data else {
                completion(.failure(self?.makeError("No response from server") ?? NSError(domain: "InterModeration", code: -1)))
                return
            }

            if (200..<300).contains(httpResponse.statusCode) {
                completion(.success(data))
            } else {
                let errorMsg = self?.parseJSON(data)?["error"] as? String ?? "Server error \(httpResponse.statusCode)"
                completion(.failure(self?.makeError(errorMsg) ?? NSError(domain: "InterModeration", code: -1)))
            }
        }
    }

    private func performGET(endpoint: String,
                            query: [String: String],
                            completion: @escaping (Result<Data, NSError>) -> Void) {
        var components = URLComponents(string: "\(serverURL)\(endpoint)")
        components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components?.url else {
            completion(.failure(makeError("Invalid URL: \(serverURL)\(endpoint)")))
            return
        }

        guard let tokenService = roomController?.tokenService else {
            completion(.failure(makeError("No active session for moderation request")))
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        // Route through the token service's authenticated path for the same reason
        // performPOST does: a silent refresh-and-retry on an expired access token.
        tokenService.performAuthenticatedRequest(request) { [weak self] data, response, error in
            if let error = error {
                completion(.failure(error as NSError))
                return
            }

            guard let httpResponse = response as? HTTPURLResponse,
                  let data = data else {
                completion(.failure(self?.makeError("No response from server") ?? NSError(domain: "InterModeration", code: -1)))
                return
            }

            if (200..<300).contains(httpResponse.statusCode) {
                completion(.success(data))
            } else {
                let errorMsg = self?.parseJSON(data)?["error"] as? String ?? "Server error \(httpResponse.statusCode)"
                completion(.failure(self?.makeError(errorMsg) ?? NSError(domain: "InterModeration", code: -1)))
            }
        }
    }

    private func parseJSON(_ data: Data) -> [String: Any]? {
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func makeError(_ message: String) -> NSError {
        return NSError(domain: "InterModeration", code: -1,
                       userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func completeOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}
