// interTests/InterCandidateModeSyncTests.swift
//
// Interviewer-controlled candidate mode toggle — AC11 coverage for
// InterCandidateModeSync. Drives the class entirely through its injected
// `fetch` and `schedule` seams: no live room, no real timers.
//
// What each test pins down:
//
//   1. testOverlappingRefresh_producesOneFetchPlusOneFollowUp
//      — two extra refresh() calls that arrive while a fetch is already in
//        flight coalesce into a single follow-up fetch, never a third.
//   2. testThreeConsecutiveFailures_fallsBackToSecure
//      — exactly 3 attempts total (the initial try plus the two retries at
//        the documented 1s/2s delays), then a fail-safe "secure".
//   3. testNormalAnswer_armsRevalidation_secureAnswerCancelsIt
//      — a "normal" answer schedules the 30s revalidation; firing it issues a
//        fresh fetch; a "secure" answer cancels any pending revalidation.
//   4. testIdempotentDoubleRefresh_withSameAnswer_invokesApplyOnlyOnce
//      — a second, independent refresh that comes back with the SAME answer
//        does not re-invoke `apply` — the caller is not bothered twice about
//        a fact that has not changed.
// ============================================================================

import XCTest
@testable import inter

// MARK: - Fakes

/// Records fetch calls and lets the test complete them on demand, in the
/// order they were made (FIFO — these tests never have more than one truly
/// pending fetch at a time).
private final class InterCandidateModeFakeFetch {
    private(set) var callCount = 0
    private var pendingCompletions: [(Result<String, Error>) -> Void] = []

    func fetch(_ done: @escaping (Result<String, Error>) -> Void) {
        callCount += 1
        pendingCompletions.append(done)
    }

    func completeOldest(_ result: Result<String, Error>) {
        guard !pendingCompletions.isEmpty else {
            XCTFail("completeOldest called with no pending fetch")
            return
        }
        pendingCompletions.removeFirst()(result)
    }
}

/// A `Schedule` that records work items instead of dispatching them, so a test can
/// fire a retry or the 30s revalidation on demand and assert on what is pending.
private final class InterCandidateModeManualScheduler {
    private struct Entry {
        let delay: TimeInterval
        let work: () -> Void
        let item: DispatchWorkItem
    }
    private var entries: [Entry] = []

    func schedule(_ delay: TimeInterval, _ work: @escaping () -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem(block: work)
        entries.append(Entry(delay: delay, work: work, item: item))
        return item
    }

    /// Runs and removes the most recently scheduled, not-yet-cancelled entry with
    /// this delay — mirroring what a real `DispatchQueue.main.asyncAfter` would
    /// eventually do, minus the wait.
    func fire(delay: TimeInterval) {
        guard let idx = entries.lastIndex(where: { $0.delay == delay && !$0.item.isCancelled }) else {
            XCTFail("no pending (non-cancelled) scheduled item with delay \(delay)")
            return
        }
        entries.remove(at: idx).work()
    }

    /// Number of scheduled items this sync has not already cancelled.
    var pendingCount: Int { entries.filter { !$0.item.isCancelled }.count }
}

// MARK: - Tests

final class InterCandidateModeSyncTests: XCTestCase {

    private var fetchFake: InterCandidateModeFakeFetch!
    private var scheduler: InterCandidateModeManualScheduler!
    private var appliedModes: [String] = []
    private var sync: InterCandidateModeSync!

    override func setUp() {
        super.setUp()
        fetchFake = InterCandidateModeFakeFetch()
        scheduler = InterCandidateModeManualScheduler()
        appliedModes = []
        let fake = fetchFake
        let sched = scheduler
        sync = InterCandidateModeSync(
            fetch: { done in fake?.fetch(done) },
            apply: { [weak self] mode in self?.appliedModes.append(mode) },
            schedule: { delay, work in sched?.schedule(delay, work) ?? DispatchWorkItem(block: work) }
        )
    }

    override func tearDown() {
        sync.cancel()
        sync = nil
        fetchFake = nil
        scheduler = nil
        super.tearDown()
    }

    // MARK: - 1. Coalescing

    func testOverlappingRefresh_producesOneFetchPlusOneFollowUp() {
        sync.refresh()
        XCTAssertEqual(fetchFake.callCount, 1)

        // Two more calls arrive while the first is still in flight (including its
        // retries, if any — this one has none yet).
        sync.refresh()
        sync.refresh()
        XCTAssertEqual(fetchFake.callCount, 1, "overlapping calls must not start a second fetch")

        fetchFake.completeOldest(.success(InterCandidateMode.secure))
        // The coalesced follow-up fires exactly once, as the second fetch.
        XCTAssertEqual(fetchFake.callCount, 2)

        fetchFake.completeOldest(.success(InterCandidateMode.secure))
        XCTAssertEqual(fetchFake.callCount, 2, "no third fetch — only one follow-up was owed")
    }

    // MARK: - 2. Retry / fallback

    func testThreeConsecutiveFailures_fallsBackToSecure() {
        sync.refresh()
        XCTAssertEqual(fetchFake.callCount, 1)

        fetchFake.completeOldest(.failure(NSError(domain: "test", code: 1)))
        scheduler.fire(delay: InterCandidateModeSync.attemptDelays[0])
        XCTAssertEqual(fetchFake.callCount, 2, "attempt 2 fires after the first delay")

        fetchFake.completeOldest(.failure(NSError(domain: "test", code: 1)))
        scheduler.fire(delay: InterCandidateModeSync.attemptDelays[1])
        XCTAssertEqual(fetchFake.callCount, 3, "attempt 3 fires after the second delay")

        fetchFake.completeOldest(.failure(NSError(domain: "test", code: 1)))

        XCTAssertEqual(appliedModes, [InterCandidateMode.secure],
                       "the third failure falls back to secure with no further attempt")
    }

    // MARK: - 3. Revalidation arm / cancel

    func testNormalAnswer_armsRevalidation_secureAnswerCancelsIt() {
        sync.refresh()
        fetchFake.completeOldest(.success(InterCandidateMode.normal))
        XCTAssertEqual(appliedModes, [InterCandidateMode.normal])
        XCTAssertEqual(scheduler.pendingCount, 1, "a normal answer arms the 30s revalidation")

        // Firing the revalidation issues a fresh fetch.
        scheduler.fire(delay: InterCandidateModeSync.revalidateInterval)
        XCTAssertEqual(fetchFake.callCount, 2)

        fetchFake.completeOldest(.success(InterCandidateMode.secure))
        XCTAssertEqual(appliedModes, [InterCandidateMode.normal, InterCandidateMode.secure])
        XCTAssertEqual(scheduler.pendingCount, 0, "a secure answer must cancel any pending revalidation")
    }

    // MARK: - 4. Idempotent repeat

    func testIdempotentDoubleRefresh_withSameAnswer_invokesApplyOnlyOnce() {
        sync.refresh()
        fetchFake.completeOldest(.success(InterCandidateMode.normal))
        XCTAssertEqual(appliedModes, [InterCandidateMode.normal])

        // A second, independent (non-overlapping) refresh that gets the SAME answer.
        sync.refresh()
        XCTAssertEqual(fetchFake.callCount, 2)
        fetchFake.completeOldest(.success(InterCandidateMode.normal))

        XCTAssertEqual(appliedModes, [InterCandidateMode.normal],
                       "a repeat of the same answer must not re-invoke apply")
    }

    // MARK: - cancel()

    func testCancel_dropsAnInFlightCompletion() {
        sync.refresh()
        sync.cancel()
        fetchFake.completeOldest(.success(InterCandidateMode.normal))
        XCTAssertTrue(appliedModes.isEmpty, "a completion belonging to a cancelled epoch must be dropped")
    }
}
