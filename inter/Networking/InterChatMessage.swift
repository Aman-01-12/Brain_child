// ============================================================================
// InterChatMessage.swift
// inter
//
// Phase 8.1.1 — Chat message model for in-meeting communication.
//
// Codable struct sent over LiveKit DataChannel (topic "chat").
// Supports public messages, direct messages, system announcements,
// and control signals (raise hand, lower hand).
//
// ISOLATION INVARIANT [G8]:
// This file defines pure data types only. No side effects, no UI,
// no room references. Safe to use from any thread.
// ============================================================================

import Foundation

// MARK: - Message Type

/// The kind of chat message. Determines routing and UI presentation.
@objc public enum InterChatMessageType: Int, Codable {
    /// Visible to all participants in the room.
    case publicMessage = 0
    /// Visible only to the sender and a specific recipient (Pro tier).
    case directMessage = 1
    /// System-generated announcement (e.g. "Alice joined the room").
    case system = 2
    /// A file shared in the chat — carries fileId, fileName, fileSizeBytes, mimeType.
    case fileMessage = 3
}

// MARK: - Control Signal Type

/// Control signals sent on the "control" DataChannel topic.
@objc public enum InterControlSignalType: Int, Codable {
    /// Participant raised their hand to speak.
    case raiseHand = 0
    /// Participant (or host) lowered a raised hand.
    case lowerHand = 1

    // Phase 9.2 — Advanced moderation signals
    /// Host disabled chat for all participants.
    case disableChat = 10
    /// Host re-enabled chat.
    case enableChat = 11
    /// Host is asking a participant to unmute their microphone.
    case askToUnmute = 12
    /// Meeting has been locked by host.
    case meetingLocked = 13
    /// Meeting has been unlocked.
    case meetingUnlocked = 14
    /// A participant has been suspended (all tracks muted + chat disabled).
    case suspended = 15
    /// A participant has been unsuspended.
    case unsuspended = 16
    /// Host-forced spotlight — all clients should spotlight this participant.
    case forceSpotlight = 17
    /// Clear host-forced spotlight — return to local control.
    case clearForceSpotlight = 18
    /// Participant was removed (notification before disconnect).
    case participantRemoved = 19
    /// Role change notification broadcast.
    case roleChanged = 20
    /// Lobby join notification (sent to host).
    case lobbyJoin = 21
    /// Host requests all participants to unmute their microphones.
    case requestUnmuteAll = 22
    /// Host has muted all participants' microphones (server-side mute + notification).
    case requestMuteAll = 23
    /// Participant requests permission to speak (when host-muted).
    case requestToSpeak = 24
    /// Host allows a participant to unmute and speak.
    case allowToSpeak = 25

    // Phase 10 — Recording consent notification signals
    /// A host/co-host has started recording. All participants receive this to show the REC indicator.
    case recordingStarted = 26
    /// Recording has been paused by the host/co-host.
    case recordingPaused = 27
    /// Recording has been resumed after a pause.
    case recordingResumed = 28
    /// Recording has been stopped. Participants should hide the REC indicator.
    case recordingStopped = 29

    // Phase 9.x — Per-participant targeted mute/unmute notifications
    /// Host has muted a specific participant's microphone (server-side).
    /// Only the participant whose identity matches `targetIdentity` acts on this.
    case requestMuteOne = 30

    /// Host has fully lifted the per-participant mic mute.
    /// The targeted participant unmutes locally and clears the host-mute restriction
    /// so they can freely toggle their mic without the raise-hand prompt.
    case requestUnmuteOne = 31

    // Screen sharing permission signals
    /// Participant requests permission to share their screen (broadcast to host).
    case requestScreenShare = 32
    /// Host approves a participant's screen share request (targeted to the requester).
    case approveScreenShare = 33
    /// Host denies a participant's screen share request (targeted to the requester).
    case denyScreenShare = 34

    /// Host is asking a specific participant to turn their camera back on.
    /// Only the participant whose identity matches `targetIdentity` acts on this.
    case askToUnmuteCamera = 35

    /// Host forces a specific participant's camera off (targeted).
    case requestMuteCameraOne = 36

    /// Host forces ALL participants' cameras off.
    case requestMuteCameraAll = 37

    /// Host lifts the camera lock for a specific participant (targeted).
    case liftCameraLockOne = 38

    /// Host lifts the camera lock for ALL participants.
    case liftCameraLockAll = 39

    /// Host changed the screen-share permission mode mid-meeting.
    /// Payload carries `mode` ("everyone" | "request" | "hostOnly") in `extraData["mode"]`.
    /// Broadcast to all — native co-hosts use this to sync their segmented control.
    case screenshareModeChanged = 40

    /// Participant requests that the host unlock their camera.
    /// Sent by the locked participant; received and handled by the host.
    case requestCameraUnlock = 41

    /// Host approves a participant's camera unlock request.
    /// The lock remains in Redis — participant may turn camera on once;
    /// turning it back off reverts to the "Ask to Unlock" state.
    case approveCameraUnlock = 42

    /// Sent by the mic-locked participant to request a temporary unmute.
    /// Received and enqueued by the host.
    case requestMicUnlock    = 43

    /// Host approves a participant's mic unlock request.
    /// Participant may unmute once; muting again reverts to "Ask to Unmute".
    case approveMicUnlock    = 44

    /// Host/co-host renamed a participant's session display name.
    /// targetIdentity = the renamed participant. extraData["newDisplayName"] = new name.
    /// Session-only — not persisted.
    case renameParticipant = 45

    /// Host broadcast whether co-hosts may record locally to their own machine.
    /// extraData["allowed"] = "1" (permitted) or "0" (denied). Default: denied.
    case allowCoHostLocalRecording = 46

    /// Host/co-host denied a participant's camera unlock request.
    /// targetIdentity = the requester. Participant should clear its pending-request flag.
    case denyCameraUnlock = 47

    /// Host/co-host denied a participant's mic unlock request.
    /// targetIdentity = the requester. Participant should clear its pending-request flag.
    case denyMicUnlock = 48

    /// Host/co-host (or any permitted participant) forcibly stops a specific participant's
    /// active screen share. targetIdentity = the current sharer.
    /// Used when the shareConflictPolicy allows preemption.
    case stopScreenShare = 49

    /// Host/co-host changed the "who can share when someone is already sharing" policy.
    /// Payload carries the new policy string in extraData["policy"]:
    ///   "oneattime"      — nobody can start until the current sharer stops
    ///   "hostCanPreempt" — only host/co-host can preempt the current sharer
    ///   "anyCanPreempt"  — anyone with share permission can preempt the current sharer
    case shareConflictPolicyChanged = 50

    /// Host/co-host stops ALL active screen shares at once (broadcast, no target).
    /// Every participant that is currently sharing stops locally. One-shot — new
    /// shares afterwards are still governed by shareConflictPolicy.
    case stopScreenShareAll = 51

    /// Host/co-host enabled or disabled the waiting room mid-meeting.
    /// extraData["enabled"] = "1" (lobby on) or "0" (lobby off). Broadcast to all —
    /// other moderators sync their in-call lobby toggle so two moderators stay in agreement.
    case lobbyStateChanged = 52

    /// Interviewer changed a candidate's interview mode. `targetIdentity` names the
    /// candidate; `extraData["mode"]` is untrusted and never applied — the receiver
    /// only treats this as a reason to ask the server for the real answer.
    case candidateModeChanged = 53
}

// MARK: - Chat Message

/// A single chat message exchanged via LiveKit DataChannel.
///
/// JSON-encoded for transport. The `id` is a UUID generated by the sender,
/// used for deduplication if the same message arrives twice during reconnect.
public struct InterChatMessage: Codable, Identifiable, Equatable {

    /// Unique message ID (UUID string, generated by sender).
    public let id: String

    /// LiveKit participant identity of the sender.
    public let senderIdentity: String

    /// Human-readable display name of the sender.
    public let senderName: String

    /// Message body text.
    public let text: String

    /// Unix timestamp (seconds since epoch) when the message was created.
    public let timestamp: TimeInterval

    /// Message type (public, DM, system, file).
    public let type: InterChatMessageType

    /// For DMs: the recipient's participant identity. Empty for public/system/file.
    public let recipientIdentity: String

    // MARK: - File message fields (type == .fileMessage)

    /// Server-assigned file ID (UUID string). Empty for non-file messages.
    public let fileId: String

    /// Original sanitised filename (e.g. "report.pdf"). Empty for non-file messages.
    public let fileName: String

    /// File size in bytes. 0 for non-file messages.
    public let fileSizeBytes: Int64

    /// Detected MIME type (e.g. "application/pdf"). Empty for non-file messages.
    public let mimeType: String

    // MARK: - Init

    public init(
        id: String = UUID().uuidString,
        senderIdentity: String,
        senderName: String,
        text: String,
        timestamp: TimeInterval = Date().timeIntervalSince1970,
        type: InterChatMessageType = .publicMessage,
        recipientIdentity: String = "",
        fileId: String = "",
        fileName: String = "",
        fileSizeBytes: Int64 = 0,
        mimeType: String = ""
    ) {
        self.id = id
        self.senderIdentity = senderIdentity
        self.senderName = senderName
        self.text = text
        self.timestamp = timestamp
        self.type = type
        self.recipientIdentity = recipientIdentity
        self.fileId = fileId
        self.fileName = fileName
        self.fileSizeBytes = fileSizeBytes
        self.mimeType = mimeType
    }

    // MARK: - Serialization

    /// Encode this message to JSON Data for DataChannel transport.
    public func toJSONData() -> Data? {
        try? JSONEncoder().encode(self)
    }

    /// Decode a message from JSON Data received via DataChannel.
    public static func fromJSONData(_ data: Data) -> InterChatMessage? {
        try? JSONDecoder().decode(InterChatMessage.self, from: data)
    }

    /// Returns a copy with the sender identity and display name replaced. The receive path
    /// uses this to reconcile the self-declared sender in the JSON payload against the
    /// LiveKit-attested participant identity and name, preventing chat impersonation.
    public func withSender(identity: String, name: String) -> InterChatMessage {
        InterChatMessage(
            id: id,
            senderIdentity: identity,
            senderName: name,
            text: text,
            timestamp: timestamp,
            type: type,
            recipientIdentity: recipientIdentity,
            fileId: fileId,
            fileName: fileName,
            fileSizeBytes: fileSizeBytes,
            mimeType: mimeType
        )
    }
}

// MARK: - Control Signal

/// A control signal exchanged via LiveKit DataChannel (topic "control").
///
/// Used for raise hand, lower hand, and Phase 9 moderation signals
/// (disable chat, ask to unmute, suspend, force spotlight, etc.).
public struct InterControlSignal: Codable {

    /// Signal type.
    public let type: InterControlSignalType

    /// LiveKit participant identity of the sender.
    public let senderIdentity: String

    /// Human-readable display name of the sender.
    public let senderName: String

    /// The participant this signal is directed at (for host-initiated actions like dismiss).
    /// nil for self-originated signals (raise/lower own hand).
    public let targetIdentity: String?

    /// Unix timestamp (seconds since epoch).
    public let timestamp: TimeInterval

    /// Additional data payload for Phase 9 signals.
    /// Used for: role name in roleChanged, target identities list in forceSpotlight, etc.
    public let extraData: [String: String]?

    // MARK: - Init

    public init(
        type: InterControlSignalType,
        senderIdentity: String,
        senderName: String,
        targetIdentity: String? = nil,
        timestamp: TimeInterval = Date().timeIntervalSince1970,
        extraData: [String: String]? = nil
    ) {
        self.type = type
        self.senderIdentity = senderIdentity
        self.senderName = senderName
        self.targetIdentity = targetIdentity
        self.timestamp = timestamp
        self.extraData = extraData
    }

    // MARK: - Serialization

    public func toJSONData() -> Data? {
        try? JSONEncoder().encode(self)
    }

    public static func fromJSONData(_ data: Data) -> InterControlSignal? {
        try? JSONDecoder().decode(InterControlSignal.self, from: data)
    }

    /// Returns a copy of this signal with the sender identity and display name replaced.
    /// The receive path uses this to reconcile the self-declared sender in the JSON
    /// payload against the LiveKit-attested participant identity and name (the SFU stamps
    /// both and a participant cannot forge another's), neutralising spoofed control
    /// signals and impersonated display names.
    public func withSender(identity: String, name: String) -> InterControlSignal {
        InterControlSignal(
            type: type,
            senderIdentity: identity,
            senderName: name,
            targetIdentity: targetIdentity,
            timestamp: timestamp,
            extraData: extraData
        )
    }
}

// MARK: - ObjC-Friendly Wrapper

/// Objective-C accessible wrapper for chat message properties.
/// Used by the ObjC UI layer (InterChatPanel) to display messages.
@objc public class InterChatMessageInfo: NSObject {

    @objc public let messageId: String
    @objc public let senderIdentity: String
    @objc public let senderName: String
    @objc public let text: String
    @objc public let timestamp: TimeInterval
    @objc public let messageType: InterChatMessageType
    @objc public let recipientIdentity: String

    // File message fields (only populated when messageType == .fileMessage)
    @objc public let fileId: String
    @objc public let fileName: String
    @objc public let fileSizeBytes: Int64
    @objc public let mimeType: String

    /// Whether this is a message sent by the local participant.
    @objc public var isFromLocalUser: Bool = false

    public init(from message: InterChatMessage, isLocal: Bool = false) {
        self.messageId = message.id
        self.senderIdentity = message.senderIdentity
        self.senderName = message.senderName
        self.text = message.text
        self.timestamp = message.timestamp
        self.messageType = message.type
        self.recipientIdentity = message.recipientIdentity
        self.fileId = message.fileId
        self.fileName = message.fileName
        self.fileSizeBytes = message.fileSizeBytes
        self.mimeType = message.mimeType
        self.isFromLocalUser = isLocal
        super.init()
    }

    /// Formatted timestamp string (HH:mm).
    @objc public var formattedTime: String {
        let date = Date(timeIntervalSince1970: timestamp)
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    /// Human-readable file size string (e.g. "2.4 MB").
    @objc public var formattedFileSize: String {
        let bytes = fileSizeBytes
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    /// Convenience initializer for system messages (used by moderation UI).
    @objc public convenience init(systemText: String) {
        let msg = InterChatMessage(
            id: UUID().uuidString,
            senderIdentity: "system",
            senderName: "System",
            text: systemText,
            timestamp: Date().timeIntervalSince1970,
            type: .system,
            recipientIdentity: ""
        )
        self.init(from: msg, isLocal: false)
    }
}
