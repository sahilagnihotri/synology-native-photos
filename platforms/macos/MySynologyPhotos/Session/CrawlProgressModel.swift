import Foundation
import PhotosCore

/// Observes the initial crawl and surfaces "Importing N of M". Only reports
/// ready when the core flips the initial_crawl_complete barrier
/// (complete=true); the grid must not treat a partial crawl as the full
/// library.
///
/// Everything it says belongs to `space`, the one on screen, and to the
/// account that is signed in. The core lends its index to one sync at a time
/// and refuses a second one, so syncs take turns here.
@MainActor
@Observable
final class CrawlProgressModel {
    private let client: PhotosCoreClient
    var done: UInt64 = 0
    var total: UInt64 = 0
    var isComplete: Bool = false
    private(set) var space: Space?
    /// Goes up when a sync ends: the index may have changed.
    private(set) var syncs = 0

    /// Set when the most recent `startCrawl`/`reconcile`/`refresh` call failed.
    /// Orthogonal to `isComplete`: a failure never flips the barrier, it only
    /// gives the UI something to show instead of spinning forever on a dead
    /// crawl.
    var failure: String?
    /// A failed sync of a library that is imported and stays on screen.
    var refreshFailure: String? { isComplete ? failure : nil }

    private final class Crawl {
        let epoch: Int
        var task: Task<Void, Never>?
        init(epoch: Int) { self.epoch = epoch }
    }

    @ObservationIgnored private var epoch = 0
    /// The imports that run or wait, one per space.
    @ObservationIgnored private var crawls: [Space: Crawl] = [:]
    @ObservationIgnored private var isTurnTaken = false
    @ObservationIgnored private var queue: [CheckedContinuation<Void, Never>] = []
    private var waiting: Set<Space> = []

    init(client: PhotosCoreClient) { self.client = client }

    /// User-facing status text. Never claims readiness unless `isComplete`
    /// is actually true, since that is the only signal the grid is allowed
    /// to treat as "the full library is here".
    var statusText: String {
        if isComplete { return "Ready. \(done) items." }
        if let space, waiting.contains(space) { return "Waiting for another sync..." }
        if total == 0 { return "Importing..." }
        return "Importing \(done) of \(total)"
    }

    /// Applies a single progress tick (or a final result) from the core.
    /// Safe to call from `startCrawl`'s observer bridge or directly in tests.
    func apply(_ progress: CrawlProgress) {
        done = progress.done
        total = progress.total
        isComplete = progress.complete
    }

    /// Callback bridge from Rust: the FFI layer calls `onProgress` off the
    /// main actor, so each tick is forwarded onto the main actor before
    /// touching `apply`.
    final class Observer: FfiCrawlObserver, @unchecked Sendable {
        private let sink: @Sendable (CrawlProgress) -> Void
        init(sink: @escaping @Sendable (CrawlProgress) -> Void) { self.sink = sink }
        func onProgress(progress: CrawlProgress) { sink(progress) }
    }

    /// Runs the initial crawl for `space`, applying every progress tick as
    /// it arrives and the final result once the crawl finishes. A failed
    /// crawl records a user-facing `failure` message instead: the barrier only
    /// ever flips to true when the core itself reports completion, never on
    /// the client side. Joins an import of this space that is on its way.
    func startCrawl(space: Space) async {
        await show(space)
        // An imported library has nothing to import, and keeps the failure of
        // its last refresh.
        guard isShown(space, epoch), !isComplete else { return }
        failure = nil
        if let crawl = crawls[space], crawl.epoch == epoch {
            await crawl.task?.value
            return
        }
        let crawl = Crawl(epoch: epoch)
        crawls[space] = crawl
        let task = Task { await run(crawl, space: space) }
        crawl.task = task
        await task.value
    }

    private func run(_ crawl: Crawl, space: Space) async {
        await takeTurn(for: space)
        defer { giveTurn() }
        // Left again while it waited. Coming back starts it.
        guard isShown(space, crawl.epoch) else {
            if crawls[space] === crawl { crawls[space] = nil }
            return
        }
        let observer = Observer { [weak self] progress in
            Task { @MainActor in
                // A tick can arrive after the end, and would take "Ready" back.
                guard let self, self.crawls[space] === crawl, self.isShown(space, crawl.epoch) else { return }
                self.apply(progress)
            }
        }
        let result: Result<CrawlProgress, Error>
        do { result = .success(try await client.crawlSpace(space: space, observer: observer)) } catch { result = .failure(error) }
        if crawls[space] === crawl { crawls[space] = nil }
        finish(result, space: space, epoch: crawl.epoch)
    }

    /// Runs a delta reconcile for `space` (a lighter incremental sync than a
    /// full crawl) so NAS-side changes made elsewhere, and this app's own
    /// deletes, show up. Drives the visible Refresh action. Unlike
    /// `startCrawl` this does not clear `failure` first: an offline library
    /// that syncs every few minutes would flash its message each time.
    func reconcile(space: Space) async {
        await show(space)
        let epoch = self.epoch
        await takeTurn(for: space)
        defer { giveTurn() }
        guard epoch == client.sessionWatch.epoch else { return }
        let result: Result<CrawlProgress, Error>
        do { result = .success(try await client.reconcileDelta(space: space)) } catch { result = .failure(error) }
        finish(result, space: space, epoch: epoch)
    }

    private func finish(_ result: Result<CrawlProgress, Error>, space: Space, epoch: Int) {
        guard epoch == client.sessionWatch.epoch else { return }
        // Also after a failure: part of it may be stored.
        syncs += 1
        guard isShown(space, epoch) else { return }
        switch result {
        case .success(let progress):
            apply(progress)
            failure = nil
        case .failure(let error):
            failure = Self.message(for: error, space: space)
        }
    }

    /// Refreshes `done`/`total`/`isComplete` from the core's current
    /// snapshot without starting a new crawl. Used to pick up the barrier's
    /// state on launch (e.g. a previous session already finished crawling,
    /// or a background reconcile is updating counts) without re-running the
    /// full crawl.
    func refresh(space: Space) async {
        await show(space)
        do {
            let progress = try await client.crawlProgress(space: space)
            guard isShown(space, epoch) else { return }
            apply(progress)
            failure = nil
        } catch {
            guard isShown(space, epoch) else { return }
            isComplete = false
            failure = Self.message(for: error, space: space)
        }
    }

    // MARK: - What is on screen

    private func isShown(_ space: Space, _ epoch: Int) -> Bool {
        self.space == space && self.epoch == epoch && epoch == client.sessionWatch.epoch
    }

    /// Forgets what was said about another space or account.
    private func show(_ space: Space) async {
        let now = client.sessionWatch.epoch
        guard self.space != space || epoch != now else { return }
        let isSwitch = self.space != nil && epoch == now
        (self.space, epoch, done, total, failure) = (space, now, 0, 0, nil)
        // Between two imported spaces the grid stays on screen.
        guard isSwitch else { isComplete = false; return }
        let known = try? await client.crawlProgress(space: space)
        guard isShown(space, now) else { return }
        if let known { apply(known) } else { isComplete = false }
    }

    // MARK: - Turns

    private func takeTurn(for space: Space) async {
        guard isTurnTaken else { isTurnTaken = true; return }
        waiting.insert(space)
        await withCheckedContinuation { queue.append($0) }
        waiting.remove(space)
    }

    /// Hands the turn to the next one without letting it go in between.
    private func giveTurn() {
        if queue.isEmpty { isTurnTaken = false } else { queue.removeFirst().resume() }
    }

    /// User-facing message for a thrown error. Uses `CoreError.userMessage`
    /// when the error crossed the FFI boundary as one (already scrubbed of
    /// anything sensitive, see `CoreError+Swift.swift`); falls back to a
    /// generic message for anything else so nothing internal ever reaches
    /// the screen.
    ///
    /// Synology Photos answers 801 to every Shared Space call while that space
    /// is off or closed to this user. Same text as on Windows.
    private static func message(for error: Error, space: Space) -> String {
        if space == .shared, case CoreError.UnexpectedResponse(let message) = error, message.hasSuffix(" 801") {
            return "Shared Space is turned off on your NAS, or your account has no access to it. "
                + "An administrator can turn it on in Synology Photos, under Settings, Shared Space."
        }
        if let coreError = error as? CoreError { return coreError.userMessage }
        return "Could not load your library."
    }
}
