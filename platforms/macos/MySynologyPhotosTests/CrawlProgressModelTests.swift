import Testing
import PhotosCore
@testable import MySynologyPhotos

@MainActor
struct CrawlProgressModelTests {
    @Test func emitsImportingTextThenCompletes() async {
        let fake = FakePhotosCore()
        fake.crawlProgressToEmit = [
            CrawlProgress(space: .personal, done: 100, total: 1000, complete: false),
            CrawlProgress(space: .personal, done: 500, total: 1000, complete: false),
        ]
        fake.crawlFinal[.personal] = CrawlProgress(space: .personal, done: 1000, total: 1000, complete: true)
        let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
        await model.startCrawl(space: .personal)
        #expect(model.isComplete == true)
        #expect(model.done == 1000)
        #expect(model.total == 1000)
        #expect(model.statusText.contains("1000"))
    }

    @Test func importingTextFormat() {
        let model = CrawlProgressModel(client: PhotosCoreClient(core: FakePhotosCore()))
        model.apply(CrawlProgress(space: .personal, done: 42, total: 900, complete: false))
        #expect(model.statusText == "Importing 42 of 900")
        #expect(model.isComplete == false)
    }

    @Test func completeShowsReadyText() {
        let model = CrawlProgressModel(client: PhotosCoreClient(core: FakePhotosCore()))
        model.apply(CrawlProgress(space: .personal, done: 900, total: 900, complete: true))
        #expect(model.isComplete == true)
        #expect(model.statusText.localizedCaseInsensitiveContains("ready") ||
                model.statusText.localizedCaseInsensitiveContains("900"))
    }

    /// A failed crawl must not leave `isComplete` true: the barrier only
    /// ever flips on an explicit `complete=true` from the core, never as a
    /// side effect of the request finishing (successfully or not).
    @Test func failedCrawlLeavesNotComplete() async {
        let fake = FakePhotosCore()
        fake.crawlSpaceResult = .failure(.Network(message: "offline"))
        let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
        await model.startCrawl(space: .personal)
        #expect(model.isComplete == false)
    }

    /// The failure message shown to the user comes from `CoreError.userMessage`
    /// (already scrubbed of anything sensitive), never a raw internal error,
    /// so the UI can surface it directly.
    @Test func failedCrawlRecordsUserFacingMessage() async {
        let fake = FakePhotosCore()
        fake.crawlSpaceResult = .failure(.Network(message: "offline"))
        let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
        await model.startCrawl(space: .personal)
        #expect(model.failure == CoreError.Network(message: "offline").userMessage)
    }

    /// A retry (another `startCrawl`) that succeeds must clear the previous
    /// failure: the failed state is never sticky once the crawl recovers.
    @Test func successfulRetryClearsPriorFailure() async {
        let fake = FakePhotosCore()
        fake.crawlSpaceResult = .failure(.Network(message: "offline"))
        let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
        await model.startCrawl(space: .personal)
        #expect(model.failure != nil)

        fake.crawlSpaceResult = nil
        fake.crawlFinal[.personal] = CrawlProgress(space: .personal, done: 10, total: 10, complete: true)
        await model.startCrawl(space: .personal)
        #expect(model.failure == nil)
        #expect(model.isComplete == true)
    }

    /// `refresh` picks up the core's current barrier state (e.g. a crawl
    /// that already finished in an earlier session) without needing to
    /// re-run `startCrawl`.
    @Test func refreshReadsCurrentBarrierState() async {
        let fake = FakePhotosCore()
        fake.progressBySpace[.personal] = CrawlProgress(space: .personal, done: 250, total: 250, complete: true)
        let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
        await model.refresh(space: .personal)
        #expect(model.isComplete == true)
        #expect(model.done == 250)
        #expect(model.total == 250)
    }

    // MARK: - Spaces, accounts and turns

    private func progress(_ space: Space, _ done: UInt64, of total: UInt64 = 900, complete: Bool = false) -> CrawlProgress {
        CrawlProgress(space: space, done: done, total: total, complete: complete)
    }

    /// Lets the ticks that were sent to the main actor arrive.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func anImportOfOneSpaceSaysNothingAboutTheOther() async {
        let fake = FakePhotosCore(), gate = Gate()
        fake.crawlFinal = [.personal: progress(.personal, 900, complete: true), .shared: progress(.shared, 7, of: 7, complete: true)]
        fake.onSync = { if $0 == .personal { await gate.pass() } }
        let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
        let personal = Task { await model.startCrawl(space: .personal) }
        await waitUntil { gate.isWaiting }
        let observer = fake.lastCrawlObserver
        observer?.onProgress(progress: progress(.personal, 42))
        await waitUntil { model.done == 42 }

        let shared = Task { await model.startCrawl(space: .shared) }
        await waitUntil { model.statusText == "Waiting for another sync..." }
        observer?.onProgress(progress: progress(.personal, 43))
        await settle()
        #expect(model.done == 0)
        // The core refuses a second sync while one runs.
        #expect(fake.crawlSpaceCallCount == 1)

        gate.open()
        await personal.value
        await shared.value
        #expect(model.space == .shared && model.isComplete && model.done == 7)
    }

    @Test func comingBackJoinsTheImportThatRuns() async {
        let fake = FakePhotosCore(), gate = Gate()
        fake.crawlFinal[.personal] = progress(.personal, 900, complete: true)
        fake.onSync = { if $0 == .personal { await gate.pass() } }
        let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
        let first = Task { await model.startCrawl(space: .personal) }
        await waitUntil { gate.isWaiting }
        let shared = Task { await model.startCrawl(space: .shared) }
        await waitUntil { model.space == .shared }
        let again = Task { await model.startCrawl(space: .personal) }
        await waitUntil { model.space == .personal }
        await settle()
        fake.lastCrawlObserver?.onProgress(progress: progress(.personal, 50))
        await waitUntil { model.done == 50 }
        gate.open()
        for task in [first, shared, again] { await task.value }
        #expect(model.isComplete && model.done == 900)
        #expect(fake.crawlSpaceCallCount == 1, "the shared space was left before its turn")
    }

    @Test func anImportedSpaceDoesNotWaitForTheOther() async {
        let fake = FakePhotosCore(), gate = Gate()
        fake.progressBySpace[.shared] = progress(.shared, 7, of: 7, complete: true)
        fake.onSync = { _ in await gate.pass() }
        let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
        let personal = Task { await model.startCrawl(space: .personal) }
        await waitUntil { gate.isWaiting }
        let shared = Task { await model.startCrawl(space: .shared) }
        await waitUntil { model.isComplete }
        #expect(model.done == 7 && !gate.isOpen)
        gate.open()
        await personal.value
        await shared.value
    }

    @Test func aTickAfterTheEndDoesNotTakeReadyBack() async {
        let fake = FakePhotosCore()
        fake.crawlFinal[.personal] = progress(.personal, 900, complete: true)
        let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
        await model.startCrawl(space: .personal)
        fake.lastCrawlObserver?.onProgress(progress: progress(.personal, 800))
        await settle()
        #expect(model.isComplete && model.done == 900)
    }

    @Test func anImportOfTheLastAccountSaysNothingToTheNext() async {
        let fake = FakePhotosCore(), client = PhotosCoreClient(core: fake)
        fake.crawlFinal[.personal] = progress(.personal, 900, complete: true)
        let model = CrawlProgressModel(client: client)
        await model.startCrawl(space: .personal)
        #expect(model.isComplete)
        let gate = Gate()
        fake.onSync = { _ in await gate.pass() }
        client.sessionWatch.advance()
        let next = Task { await model.startCrawl(space: .personal) }
        await waitUntil { gate.isWaiting }
        #expect(!model.isComplete && model.done == 0)
        client.sessionWatch.advance()
        gate.open()
        await next.value
        #expect(!model.isComplete && model.done == 0)
    }

    @Test func aFailedRefreshIsToldAndTheLibraryStays() async {
        let fake = FakePhotosCore()
        fake.crawlFinal[.personal] = progress(.personal, 900, complete: true)
        let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
        await model.startCrawl(space: .personal)
        #expect(model.refreshFailure == nil)
        fake.reconcileResult = .failure(.Network(message: "offline"))
        await model.reconcile(space: .personal)
        #expect(model.isComplete)
        #expect(model.refreshFailure == CoreError.Network(message: "offline").userMessage)
        await model.startCrawl(space: .personal)
        #expect(model.refreshFailure != nil, "coming back to the library is no refresh")
        fake.reconcileResult = nil
        await model.reconcile(space: .personal)
        #expect(model.refreshFailure == nil)
        #expect(model.syncs == 3, "the map reads again after each")
    }

    @Test func aRefreshWaitsForTheImportOfTheOtherSpace() async {
        let fake = FakePhotosCore(), gate = Gate()
        fake.progressBySpace[.shared] = progress(.shared, 7, of: 7, complete: true)
        fake.onSync = { if $0 == .personal { await gate.pass() } }
        let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
        let personal = Task { await model.startCrawl(space: .personal) }
        await waitUntil { gate.isWaiting }
        let refresh = Task { await model.reconcile(space: .shared) }
        await waitUntil { model.space == .shared }
        await settle()
        #expect(fake.reconcileDeltaCallCount == 0)
        gate.open()
        await personal.value
        await refresh.value
        #expect(fake.reconcileDeltaCallCount == 1)
        #expect(model.failure == nil)
    }

    @Test func aSharedSpaceThatIsOffSaysSo() async {
        for (space, text, isOff) in [
            (Space.shared, "browse failed with error code 801", true),
            (.shared, "browse failed with error code 105", false),
            (.personal, "browse failed with error code 801", false),
        ] {
            let fake = FakePhotosCore()
            fake.crawlFinal[space] = progress(space, 9, complete: true)
            let model = CrawlProgressModel(client: PhotosCoreClient(core: fake))
            await model.startCrawl(space: space)
            fake.reconcileResult = .failure(.UnexpectedResponse(message: text))
            await model.reconcile(space: space)
            #expect(model.refreshFailure?.hasPrefix("Shared Space is turned off on your NAS") == isOff)
        }
    }
}
