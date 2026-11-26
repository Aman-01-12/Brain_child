// ============================================================================
// InterNetworkTypes.swift
// inter
//
// Phase 1.1 — Foundation types for the networking layer.
//
// ISOLATION INVARIANT [G8]:
// Every type in the Networking/ directory is side-effect-free and
// failure-tolerant. If the entire networking layer is removed or
// _roomController is nil, the app MUST function identically to its
// current local-only state. No type here may call into local media
// controllers, recording, or UI directly. All communication flows
// outward via KVO, delegation, or completion blocks.
// ============================================================================

import Foundation

// MARK: - Room Connection State

/// Observable connection state for the LiveKit room.
/// KVO-compatible for UI binding from Objective-C.
@objc public enum InterRoomConnectionState: Int {
    /// Not connected to any room.
    case disconnected = 0
    /// Connection attempt in progress.
    case connecting = 1
    /// Successfully connected and signaling active.
    case connected = 2
    /// Temporarily lost connection; SDK is attempting automatic reconnect.
    case reconnecting = 3
    /// Disconnected due to an error (check associated NSError).
    case disconnectedWithError = 4
}

// MARK: - Track Kind

/// Identifies the type of media track being published or subscribed.
@objc public enum InterTrackKind: Int {
    case camera = 0
    case microphone = 1
    case screenShare = 2
}

// MARK: - Participant Presence [G6]

/// Observable participant presence state.
/// Uses a 3-second grace period before surfacing `.participantLeft`
/// to avoid UI flicker during transient reconnections.
@objc public enum InterParticipantPresenceState: Int {
    /// Connected to room but no remote participants present.
    case alone = 0
    /// At least one remote participant is in the room.
    case participantJoined = 1
    /// All remote participants have left (after 3s grace period).
    case participantLeft = 2
}

// MARK: - Camera Network State (Swift-only) [G2]

/// Internal state machine for two-phase camera mute/unmute.
///
/// Valid transitions:
///   active → muting → muted → enabling → active
///
/// - `active`:    Camera is publishing and LiveKit track is unmuted.
/// - `muting`:    LiveKit track muted; waiting for capture device to stop.
/// - `muted`:     Both LiveKit track and capture device are stopped.
/// - `enabling`:  Capture device started; waiting for first real frame before unmuting track.
enum InterCameraNetworkState {
    case active
    case muting
    case muted
    case enabling

    /// Returns the valid next state, or nil if the transition is invalid.
    func nextState(for action: InterCameraNetworkAction) -> InterCameraNetworkState? {
        switch (self, action) {
        case (.active, .beginMute):     return .muting
        case (.muting, .deviceStopped): return .muted
        case (.muted, .beginEnable):    return .enabling
        case (.enabling, .firstFrame):  return .active
        default:                        return nil
        }
    }
}

/// Actions that drive camera network state transitions.
enum InterCameraNetworkAction {
    /// User requested mute — mute LiveKit track first.
    case beginMute
    /// Capture device has stopped after mute.
    case deviceStopped
    /// User requested unmute — start capture device first.
    case beginEnable
    /// First real frame received after re-enabling capture.
    case firstFrame
}

// MARK: - Microphone Network State (Swift-only) [G2]

/// Internal state machine for two-phase microphone mute/unmute.
/// Same transition pattern as camera.
enum InterMicrophoneNetworkState {
    case active
    case muting
    case muted
    case enabling

    func nextState(for action: InterMicrophoneNetworkAction) -> InterMicrophoneNetworkState? {
        switch (self, action) {
        case (.active, .beginMute):      return .muting
        case (.muting, .deviceStopped):  return .muted
        case (.muted, .beginEnable):     return .enabling
        case (.enabling, .firstSample):  return .active
        default:                         return nil
        }
    }
}

enum InterMicrophoneNetworkAction {
    case beginMute
    case deviceStopped
    case beginEnable
    /// First audio sample buffer received after re-enabling capture.
    case firstSample
}

// MARK: - Room Configuration [G7]

/// Configuration required to connect to a LiveKit room.
/// Passed from ObjC (AppDelegate / SecureWindowController) into the Swift networking layer.
@objc public class InterRoomConfiguration: NSObject, NSCopying {

    /// WebSocket URL of the LiveKit server (e.g. "ws://localhost:7880" or "wss://live.example.com").
    @objc public var serverURL: String

    /// Base URL of the token server (e.g. "http://localhost:3000").
    @objc public var tokenServerURL: String

    /// 6-character room code. Set by host after creation, or by joiner before joining.
    @objc public var roomCode: String

    /// Unique identity for this participant (persists across reconnects).
    @objc public var participantIdentity: String

    /// Display name shown to other participants.
    @objc public var participantName: String

    /// Whether this participant is the room host (creator).
    @objc public var isHost: Bool

    /// Room type: "call" or "interview". Set by host before creating; populated from
    /// server response on join. Empty string means unspecified (defaults to "call").
    @objc public var roomType: String

    /// Maximum number of participants allowed in the room. [Phase 7]
    /// Set from the token server response. Defaults to InterMaxParticipantsPerRoom.
    @objc public var maxParticipants: Int

    /// Scheduled meeting ID. When non-empty, InterRoomController calls
    /// POST /meetings/:id/start instead of /room/create or /room/join.
    @objc public var scheduledMeetingId: String
    /// Host-edited meeting-settings override for a scheduled start (green room
    /// "Meeting Settings" sheet). nil → the server applies the snapshot stored
    /// at schedule time. Keys mirror the /room/create settings body.
    @objc public var scheduledSettingsOverride: [String: Any]?

    // -----------------------------------------------------------------------
    // MARK: - Meeting settings (host-configured, broadcast to all participants)
    // -----------------------------------------------------------------------

    /// Human-readable display name for the meeting (e.g. "Alice's Meeting").
    /// Broadcast to participants via room metadata. Defaults to empty string.
    @objc public var meetingDisplayName: String

    /// Whether all participants start with their microphone muted. Default false.
    @objc public var muteOnJoin: Bool

    /// Whether all participants start with their camera off. Default false.
    @objc public var cameraOffOnJoin: Bool

    /// Whether participants can enter before the host arrives. Default false.
    @objc public var joinBeforeHost: Bool

    /// Whether participants can unmute themselves (true = yes, false = must raise hand). Default true.
    @objc public var allowUnmuting: Bool

    /// Chat permission level: "everyone" | "hostOnly" | "disabled". Default "everyone".
    @objc public var chatPermissions: String

    /// Screen sharing permission: "hostOnly" | "everyone" | "request". Default "hostOnly".
    @objc public var sharingPermissions: String

    /// Whether cloud recording auto-starts when the host joins (pro/hiring only). Default false.
    @objc public var autoRecord: Bool

    /// Whether AI transcription auto-starts when the host joins (pro/hiring only). Default false.
    @objc public var autoTranscript: Bool

    /// Whether the waiting room / lobby is enabled. Default false.
    @objc public var lobbyEnabled: Bool

    /// Optional meeting password sent to the server where it is bcrypt-hashed before storage.
    /// Empty string means no password.
    @objc public var meetingPassword: String

    /// Policy for handling a new share request while another participant is already sharing.
    ///   "oneattime"      — nobody can start until the current sharer stops (default)
    ///   "hostCanPreempt" — only host/co-host can preempt the current sharer
    ///   "anyCanPreempt"  — anyone with share permission can preempt the current sharer
    @objc public var shareConflictPolicy: String

    // -----------------------------------------------------------------------
    // PRESENCE MONITORING (provisional, server flag default OFF)
    // -----------------------------------------------------------------------
    // Interview-room only. The server is authoritative: it refuses to arm
    // monitoring unless PRESENCE_MONITORING_ENABLED is on, the room is an
    // interview, the host tier allows it, and the candidate is neither
    // EU-resident nor under 18. These three fields are the interviewer's
    // *request*, nothing more. Delete this block to remove the feature from
    // room creation. See .agents/tasks/presence-monitoring/REMOVAL.md.

    /// Interviewer asked for presence monitoring in this room. Default false.
    @objc public var presenceMonitoring: Bool

    /// Interviewer declared the candidate as EU-resident — the server then
    /// forces monitoring off (research memo §7.9 item 7). Default false.
    @objc public var candidateRegionEU: Bool

    /// Interviewer declared the candidate as under 18 — the server then forces
    /// monitoring off (research memo §7.9 item 8). Default false.
    @objc public var candidateUnder18: Bool

    // -----------------------------------------------------------------------
    // CANDIDATE MODE (interviewer-controlled toggle)
    // -----------------------------------------------------------------------

    /// The server's candidate-mode answer for the lobby-admitted path, filled in by
    /// `InterRoomController.prepareLobbyAdmission(_:configuration:)` before
    /// `connect(withToken:…)` copies it. Empty on every other path — those read the
    /// server's answer directly from the create/join/scheduled-start response.
    @objc public var serverCandidateMode: String

    @objc public init(serverURL: String,
                      tokenServerURL: String,
                      roomCode: String = "",
                      participantIdentity: String,
                      participantName: String,
                      isHost: Bool = false,
                      roomType: String = "",
                      maxParticipants: Int = InterMaxParticipantsPerRoom) {
        self.serverURL = serverURL
        self.tokenServerURL = tokenServerURL
        self.roomCode = roomCode
        self.participantIdentity = participantIdentity
        self.participantName = participantName
        self.isHost = isHost
        self.roomType = roomType
        self.maxParticipants = maxParticipants
        self.scheduledMeetingId = ""
        self.meetingDisplayName = ""
        self.muteOnJoin = false
        self.cameraOffOnJoin = false
        self.joinBeforeHost = false
        self.allowUnmuting = true
        self.chatPermissions = "everyone"
        self.sharingPermissions = "hostOnly"
        self.autoRecord = false
        self.autoTranscript = false
        self.lobbyEnabled = false
        self.meetingPassword = ""
        self.shareConflictPolicy = "oneattime"
        self.presenceMonitoring = false
        self.candidateRegionEU = false
        self.candidateUnder18 = false
        self.serverCandidateMode = ""
        super.init()
    }

    public func copy(with zone: NSZone? = nil) -> Any {
        let copy = InterRoomConfiguration(
            serverURL: serverURL,
            tokenServerURL: tokenServerURL,
            roomCode: roomCode,
            participantIdentity: participantIdentity,
            participantName: participantName,
            isHost: isHost,
            roomType: roomType,
            maxParticipants: maxParticipants
        )
        copy.scheduledMeetingId   = scheduledMeetingId
        copy.scheduledSettingsOverride = scheduledSettingsOverride
        copy.meetingDisplayName   = meetingDisplayName
        copy.muteOnJoin           = muteOnJoin
        copy.cameraOffOnJoin      = cameraOffOnJoin
        copy.joinBeforeHost       = joinBeforeHost
        copy.allowUnmuting        = allowUnmuting
        copy.chatPermissions      = chatPermissions
        copy.sharingPermissions   = sharingPermissions
        copy.autoRecord           = autoRecord
        copy.autoTranscript       = autoTranscript
        copy.lobbyEnabled         = lobbyEnabled
        copy.meetingPassword      = meetingPassword
        copy.shareConflictPolicy  = shareConflictPolicy
        copy.presenceMonitoring   = presenceMonitoring
        copy.candidateRegionEU    = candidateRegionEU
        copy.candidateUnder18     = candidateUnder18
        copy.serverCandidateMode  = serverCandidateMode
        return copy
    }

    /// Returns the meeting settings as a dictionary suitable for the `createRoom` token-server body.
    var meetingSettingsDict: [String: Any] {
        return [
            "meetingDisplayName": meetingDisplayName,
            "muteOnJoin":         muteOnJoin,
            "cameraOffOnJoin":    cameraOffOnJoin,
            "joinBeforeHost":     joinBeforeHost,
            "allowUnmuting":      allowUnmuting,
            "chatPermissions":    chatPermissions,
            "sharingPermissions":   sharingPermissions,
            "autoRecord":           autoRecord,
            "autoTranscript":       autoTranscript,
            "lobbyEnabled":         lobbyEnabled,
            "password":             meetingPassword,
            "shareConflictPolicy":  shareConflictPolicy,
            // PRESENCE MONITORING (provisional). A request only — the server
            // decides, and ignores all three when the master flag is off.
            "presenceMonitoring":   presenceMonitoring,
            "candidateRegionEU":    candidateRegionEU,
            "candidateUnder18":     candidateUnder18
        ]
    }

    public override var description: String {
        // Never log tokens or secrets. Room code is semi-sensitive but useful for debugging.
        return "<InterRoomConfiguration server=\(serverURL) identity=\(participantIdentity) isHost=\(isHost) maxParticipants=\(maxParticipants) roomCode=\(roomCode.isEmpty ? "(none)" : "***")>"
    }
}

// MARK: - Disconnect Reason

/// Why the room transitioned to a disconnected state. Lets the UI distinguish a
/// genuine connection failure (show "Connection Lost" / retry) from an
/// intentional, host-driven removal or meeting end (show a specific message and
/// auto-close) and from a clean user-initiated leave.
@objc public enum InterRoomDisconnectReason: Int {
    /// No disconnect has occurred, or a fresh connect attempt is in progress.
    case none = 0
    /// Disconnected due to a connection error (network loss, server drop, etc.).
    case error = 1
    /// The local participant was removed from the meeting by the host.
    case removedByHost = 2
    /// The host ended the meeting for everyone (the room was deleted).
    case roomEnded = 3
    /// The local participant left the call (clean, user-initiated disconnect).
    case clientInitiated = 4
}

// MARK: - Multi-Participant Constants

/// Maximum number of participants allowed per room.
/// Phase 7: scaled from 4 to 50. The token server enforces this on /room/join.
public let InterMaxParticipantsPerRoom: Int = 50

// MARK: - Error Domain [G7]

/// Error domain for all networking-layer errors.
/// Accessible from ObjC as `InterNetworkErrorDomain` (global NSString constant).
public let InterNetworkErrorDomain = "com.secure.inter.network"

/// Error codes within `InterNetworkErrorDomain`.
@objc public enum InterNetworkErrorCode: Int {
    /// Token server did not return a valid token.
    case tokenFetchFailed = 1000
    /// Could not connect to the LiveKit server.
    case connectionFailed = 1001
    /// Failed to publish a local track.
    case publishFailed = 1002
    /// Failed to subscribe to a remote track.
    case subscribeFailed = 1003
    /// Token has expired (auto-refresh should handle this).
    case tokenExpired = 1004
    /// Token server or LiveKit server is unreachable.
    case serverUnreachable = 1005
    /// Room code is invalid (404 from token server).
    case roomCodeInvalid = 1006
    /// Room code has expired (410 from token server).
    case roomCodeExpired = 1007
    /// Room is full — participant cap reached (403 from token server).
    case roomFull = 1008
    /// Meeting is locked — no new participants can join (423 from token server).
    case meetingLocked = 1009
    /// Lobby/waiting room active — participant must wait for host admission.
    case lobbyWaiting = 1010
    /// Meeting requires a password (401 from token server).
    case passwordRequired = 1011
    /// Authentication failed (invalid credentials, malformed response, etc.).
    case authFailed = 1012
    /// Auth session expired — user must re-login.
    case sessionExpired = 1013
    /// Auth session compromised — theft detected, forced re-login.
    case sessionCompromised = 1014
    /// Wrong password supplied for a password-protected meeting (401 from token server).
    case passwordIncorrect = 1015
    /// Joiner has been removed/banned from this meeting (403 from token server).
    case roomBanned = 1016
    /// Host has not started the meeting yet and join-before-host is disabled (403).
    case hostNotPresent = 1017
    /// Call (LiveKit) server is temporarily unavailable (503 from token server).
    case callServerUnavailable = 1018
    /// Too many password attempts — brute-force lockout (429 from token server).
    case tooManyAttempts = 1019

    /// The user declined the pre-connect consent gate (e.g. an interviewee who cancelled
    /// the secure-interview confirmation). A clean, expected rejection — the client never
    /// connected to the room, so it must NOT surface the mid-call "Connection Lost" alert.
    case consentDeclined = 1020
}

// MARK: - Error Helpers

extension InterNetworkErrorCode {
    /// Create an NSError with this code and a human-readable message.
    func error(message: String, underlyingError: Error? = nil) -> NSError {
        var userInfo: [String: Any] = [NSLocalizedDescriptionKey: message]
        if let underlying = underlyingError {
            userInfo[NSUnderlyingErrorKey] = underlying
        }
        return NSError(domain: InterNetworkErrorDomain, code: self.rawValue, userInfo: userInfo)
    }

    /// Whether this code represents an expected, benign join rejection (bad/expired
    /// code, password required/incorrect, lobby waiting, locked, full, banned, or
    /// host-not-present) rather than a genuine connection failure.
    ///
    /// These outcomes are surfaced inline by the setup panel and must NOT drive the
    /// room into `.disconnectedWithError`, which would otherwise trigger the mid-call
    /// "Connection Lost" reconnection alert during the initial join.
    var isExpectedJoinRejection: Bool {
        switch self {
        case .roomCodeInvalid, .roomCodeExpired, .roomFull, .meetingLocked,
             .lobbyWaiting, .passwordRequired, .passwordIncorrect,
             .roomBanned, .hostNotPresent, .consentDeclined:
            return true
        default:
            return false
        }
    }
}
