// ============================================================================
// InterCandidateModeSync.swift
// inter
//
// Interviewer-controlled candidate mode toggle — client sync helper.
//
// The backend owns a candidate's mode (design.md §2.1c); the client only ever
// asks and displays the answer. This file holds that "ask, retry, revalidate"
// policy in one small, fake-driven type so InterRoomController's connect-path
// plumbing (§5.1) stays thin and this logic stays testable without a live room
// (interTests/InterCandidateModeSyncTests.swift, AC11).
// ============================================================================

import Foundation

/// The candidate's interview mode, as the server last answered. Public: used as a
/// default argument value in the `@objc public` response-model initializers in
/// InterTokenService.swift, which requires at least the same visibility as those.
public enum InterCandidateMode {
    public static let secure = "secure"
    public static let normal = "normal"

    /// "normal" iff `raw` is exactly the string "normal"; nil, NSNull, any other
    /// string and any non-string value all normalize to "secure". A missing,
    /// expired or unrecognized answer must never unlock a candidate.
    public static func normalized(_ raw: Any?) -> String {
        return (raw as? String) == normal ? normal : secure
    }
}

/// Retries a candidate-mode fetch up to 3 attempts total, falling back to
/// `secure` on the third failure, and revalidates a `normal` answer every 30s
/// so a lost `.candidateModeChanged` signal cannot leave a candidate unlocked
/// indefinitely (FR18). Main-queue only: callers must invoke `refresh()` /
/// `cancel()` on main, and the injected `fetch` must complete on main.
final class InterCandidateModeSync {
    typealias Fetch = (@escaping (Result<String, Error>) -> Void) -> Void
    typealias Schedule = (TimeInterval, @escaping () -> Void) -> DispatchWorkItem

    /// Delays before attempts 2 and 3 — 3 attempts total before falling back to "secure".
    static let attemptDelays: [TimeInterval] = [1, 2]
    /// How often an active "normal" answer is re-confirmed with the server.
    static let revalidateInterval: TimeInterval = 30

    private let fetch: Fetch
    private let apply: (String) -> Void
    private let schedule: Schedule

    /// Bumped by `cancel()` so a completion or scheduled work item that belongs to a
    /// connection already torn down can never fire into the next one.
    private var epoch: UInt64 = 0
    private var inFlight = false
    private var followUpRequested = false
    private var retryWorkItem: DispatchWorkItem?
    private var revalidateWorkItem: DispatchWorkItem?
    /// The last mode actually delivered to `apply`. Skipping a repeat delivery keeps a
    /// follow-up fetch or a revalidation that merely reconfirms the server's answer from
    /// re-triggering the caller's downstream work (AC11 idempotent double-refresh).
    private var lastDelivered: String?

    init(fetch: @escaping Fetch,
         apply: @escaping (String) -> Void,
         schedule: @escaping Schedule = InterCandidateModeSync.mainQueueSchedule) {
        self.fetch = fetch
        self.apply = apply
        self.schedule = schedule
    }

    /// Default `Schedule`: a real `DispatchQueue.main.asyncAfter`. Tests inject a manual
    /// scheduler instead, so retries and the 30s revalidation can be driven on demand.
    static func mainQueueSchedule(_ delay: TimeInterval, _ work: @escaping () -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem(block: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }

    /// Ask the server. A refresh already in flight coalesces a second (or third, …)
    /// call into a single follow-up fetch once the in-flight one settles — overlapping
    /// callers never produce more than one fetch in flight plus one follow-up.
    func refresh() {
        if inFlight {
            followUpRequested = true
            return
        }
        start(attempt: 0)
    }

    /// Bump the epoch and drop all in-flight and scheduled work. Called from
    /// `InterRoomController.resetCandidateModeForNewConnection()`, so a reply or a
    /// revalidation that belongs to the previous room can never land on this one.
    func cancel() {
        epoch &+= 1
        inFlight = false
        followUpRequested = false
        retryWorkItem?.cancel()
        retryWorkItem = nil
        revalidateWorkItem?.cancel()
        revalidateWorkItem = nil
        lastDelivered = nil
    }

    private func start(attempt: Int) {
        inFlight = true
        revalidateWorkItem?.cancel()
        revalidateWorkItem = nil
        let startEpoch = epoch
        fetch { [weak self] result in
            guard let self = self, startEpoch == self.epoch else { return }
            self.handle(result, attempt: attempt)
        }
    }

    private func handle(_ result: Result<String, Error>, attempt: Int) {
        switch result {
        case .success(let mode):
            inFlight = false
            deliver(InterCandidateMode.normalized(mode))
            drainFollowUp()
        case .failure:
            if attempt < Self.attemptDelays.count {
                let delay = Self.attemptDelays[attempt]
                let startEpoch = epoch
                retryWorkItem = schedule(delay) { [weak self] in
                    guard let self = self, startEpoch == self.epoch else { return }
                    self.start(attempt: attempt + 1)
                }
            } else {
                inFlight = false
                deliver(InterCandidateMode.secure)
                drainFollowUp()
            }
        }
    }

    private func drainFollowUp() {
        guard followUpRequested else { return }
        followUpRequested = false
        start(attempt: 0)
    }

    private func deliver(_ mode: String) {
        if lastDelivered != mode {
            lastDelivered = mode
            apply(mode)
        }
        if mode == InterCandidateMode.normal {
            armRevalidate()
        } else {
            revalidateWorkItem?.cancel()
            revalidateWorkItem = nil
        }
    }

    private func armRevalidate() {
        revalidateWorkItem?.cancel()
        let startEpoch = epoch
        revalidateWorkItem = schedule(Self.revalidateInterval) { [weak self] in
            guard let self = self, startEpoch == self.epoch else { return }
            self.refresh()
        }
    }
}
