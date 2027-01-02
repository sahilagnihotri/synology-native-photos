import Testing
import PhotosCore
@testable import MySynologyPhotos

/// Waits until something became true, so no test depends on a fixed time. It
/// stops at once: `for ... where` would ask all 2000 times, and a condition
/// that draws a window then takes minutes.
@MainActor
func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<2000 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
    #expect(condition())
}

/// Holds a step until the test opens it.
@MainActor
final class Gate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var isOpen = false
    var isWaiting: Bool { !waiting.isEmpty }
    func pass() async {
        if !isOpen { await withCheckedContinuation { waiting.append($0) } }
    }
    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

func testPhoto(_ id: Int64, _ name: String = "a.jpg", space: Space = .personal, kind: MediaKind = .photo) -> Asset {
    Asset(id: id, unitId: id + 10_000, cacheKey: "v\(id)", filename: name, mediaKind: kind,
          takenAt: nil, addedAt: nil, width: nil, height: nil, fileSize: nil, space: space, serverVersion: nil)
}

@MainActor
struct ActionStatusTests {
    @Test func aSecondActionIsRefusedAndTheUserIsTold() {
        let status = ActionStatus(account: { 1 })
        #expect(status.begin())
        #expect(!status.begin())
        #expect(status.notice == ActionStatus.busyMessage)
        status.finish()
        #expect(status.notice == nil, "nothing is running any more")
        #expect(status.begin())
        status.notice = "done"
        status.finish()
        #expect(status.notice == "done")
    }

    @Test func aSlowLoadIsShownAndCanBeCancelled() async {
        let status = ActionStatus(account: { 1 }, loadDelay: .zero), gate = Gate()
        #expect(status.begin())
        let load = Task { await status.load { await gate.pass(); return [testPhoto(1)] } }
        await waitUntil { status.working == ActionStatus.loadingText && status.canCancel }
        status.cancel()
        // The gate is still closed: a cancel does not wait for the NAS.
        #expect(await load.value == nil)
        #expect(status.working == nil && !status.canCancel)
        #expect(status.errorMessage == nil)
        gate.open()
    }

    /// MAC-14: the request goes on, which is said without taking the turn.
    @Test func aCancelledStepCountsUntilTheNASAnswered() async {
        let status = ActionStatus(account: { 1 }, loadDelay: .zero), gate = Gate()
        #expect(status.begin())
        let load = Task { await status.load { await gate.pass(); return nil } }
        await waitUntil { gate.isWaiting && status.canCancel }
        #expect(status.finishing == 0)
        status.cancel()
        status.cancel()
        #expect(await load.value == nil)
        status.finish()
        #expect(status.finishing == 1 && !status.isBusy)
        #expect(status.begin(), "the next action can start")
        status.finish()
        gate.open()
        await waitUntil { status.finishing == 0 }
        #expect(status.notice == nil && status.errorMessage == nil, "the late answer changes nothing")
    }

    @Test func aStepThatAnsweredBeforeTheCancelDoesNotCount() async {
        let status = ActionStatus(account: { 1 })
        #expect(status.begin())
        // Runs after the answer and before `run` goes on with it.
        let result = await status.run("Working...") {
            Task { status.cancel() }
            return 7
        }
        #expect(result == 7)
        await Task.yield()
        #expect(status.finishing == 0)
    }

    @Test func aQuickLoadIsNotShown() async {
        let status = ActionStatus(account: { 1 }, loadDelay: .seconds(20))
        _ = status.begin()
        var seen: String?
        let photos = await status.load { await Task.yield(); seen = status.working; return [testPhoto(1)] }
        #expect(photos?.count == 1)
        #expect(seen == nil)
    }

    @Test func aListThatChangedIsSaid() async {
        let status = ActionStatus(account: { 1 })
        _ = status.begin()
        #expect(await status.load { nil } == nil)
        #expect(status.errorMessage == ActionStatus.listChangedMessage)
    }

    @Test func nothingIsSaidAfterTheAccountChanged() async {
        var account = 1
        let status = ActionStatus(account: { account })
        _ = status.begin()
        #expect(await status.load { account = 2; return nil } == nil)
        #expect(status.errorMessage == nil)
    }

    @Test func aSignOutEndsTheStepAndRefusesNewActions() async {
        let status = ActionStatus(account: { 1 }), gate = Gate()
        _ = status.begin()
        let load = Task { await status.load { await gate.pass(); return [testPhoto(1)] } }
        await waitUntil { gate.isWaiting }
        status.signedOut()
        #expect(await load.value == nil)
        #expect(!status.begin())
        #expect(status.notice == nil && status.errorMessage == nil && status.working == nil)
        #expect(status.finishing == 0)
        gate.open()
    }

    /// Cancelled first: its late answer does not count below zero either.
    @Test func aSignOutForgetsACancelledStep() async {
        let status = ActionStatus(account: { 1 }), gate = Gate()
        _ = status.begin()
        var hasAnswered = false
        let load = Task { await status.load { await gate.pass(); hasAnswered = true; return [testPhoto(1)] } }
        await waitUntil { gate.isWaiting }
        status.cancel()
        #expect(await load.value == nil)
        #expect(status.finishing == 1)
        status.signedOut()
        #expect(status.finishing == 0)
        gate.open()
        await waitUntil { hasAnswered }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(status.finishing == 0)
    }
}
