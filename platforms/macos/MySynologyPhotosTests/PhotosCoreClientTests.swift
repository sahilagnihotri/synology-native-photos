import Foundation
import Testing
import PhotosCore
@testable import MySynologyPhotos

struct PhotosCoreClientTests {
    @Test func clientForwardsLogin() async throws {
        let fake = FakePhotosCore()
        fake.loginResult = .success(Session(sid: "S", synoToken: "T", username: "photo", deviceDid: nil))
        let client = PhotosCoreClient(core: fake)
        let conn = Connection(host: "https://h:5001", verifyTls: true, pinnedCertDer: nil, allowUntrustedTls: false)
        let s = try await client.login(connection: conn, username: "photo", password: "pw", otpCode: "123456", deviceToken: nil)
        #expect(s.synoToken == "T")
        #expect(fake.lastOtpCode == .some(.some("123456")))
    }

    /// An edit that was still being rendered during another sign in would
    /// otherwise go to that account.
    @Test func anEditIsNotUploadedAfterAnotherSignIn() async throws {
        let fake = FakePhotosCore()
        let client = PhotosCoreClient(core: fake)
        let epoch = client.sessionWatch.epoch
        try await client.saveEditedPhoto(filename: "a.jpg", jpeg: Data([1]), epoch: epoch)
        #expect(fake.saveEditedPhotoCallCount == 1)
        client.sessionWatch.advance()
        await #expect(throws: SessionChanged.self) {
            try await client.saveEditedPhoto(filename: "b.jpg", jpeg: Data([1]), epoch: epoch)
        }
        #expect(fake.saveEditedPhotoCallCount == 1)
    }

    // MARK: - IndexWatch

    private static let connection = Connection(
        host: "https://h:5001", verifyTls: true, pinnedCertDer: nil, allowUntrustedTls: false)
    private static let session = Session(sid: "S", synoToken: nil, username: "u", deviceDid: nil)
    private final class Observer: FfiCrawlObserver { func onProgress(progress: CrawlProgress) {} }

    /// Every call in which the core writes or clears the index.
    private static let indexWrites: [(name: String, call: (PhotosCoreClient) async throws -> Void)] = [
        ("login", { _ = try await $0.login(
            connection: connection, username: "u", password: "p", otpCode: nil, deviceToken: nil) }),
        ("restoreSession", { _ = try await $0.restoreSession(connection: connection, session: session) }),
        ("signOut", { try await $0.signOut() }),
        ("crawlSpace", { _ = try await $0.crawlSpace(space: .personal, observer: Observer()) }),
        ("reconcileDelta", { _ = try await $0.reconcileDelta(space: .personal) }),
        ("deleteAssets", { try await $0.deleteAssets(space: .personal, assetIds: [1]) }),
        ("restoreRecentlyDeleted", { try await $0.restoreRecentlyDeleted(recyclePaths: ["a"]) }),
    ]

    @Test(arguments: [true, false])
    func aWriteOfTheIndexIsSeenDuringAndAfterIt(fails: Bool) async throws {
        let fake = FakePhotosCore(), client = PhotosCoreClient(core: fake)
        if fails {
            let error = CoreError.Network(message: "offline")
            fake.loginResult = .failure(error)
            fake.restoreResult = .failure(error)
            fake.signOutResult = .failure(error)
            fake.crawlSpaceResult = .failure(error)
            fake.reconcileResult = .failure(error)
            fake.deleteAssetsResult = .failure(error)
            fake.restoreRecentlyDeletedResult = .failure(error)
        }
        for (name, call) in Self.indexWrites {
            let before = try #require(client.indexWatch.mark)
            var during: [Int?] = []
            fake.onCall = { _ in during.append(client.indexWatch.mark) }
            do { try await call(client); #expect(!fails, "\(name)") } catch { #expect(fails, "\(name)") }
            #expect(during == [nil], "\(name)")
            #expect(client.indexWatch.mark == before + 1, "\(name)")
        }
    }

    /// Else a Select All would be refused for no reason.
    @Test func whatDoesNotWriteTheIndexLeavesTheMarkAlone() async throws {
        let fake = FakePhotosCore(), client = PhotosCoreClient(core: fake)
        var during: [Int?] = []
        fake.onCall = { _ in during.append(client.indexWatch.mark) }
        _ = try await client.fetchAssets(space: .personal, offset: 0, limit: 10)
        _ = try await client.assetCount(space: .personal)
        _ = try await client.fetchRecentlyDeleted(offset: 0, limit: 10)
        try await client.saveEditedPhoto(filename: "a.jpg", jpeg: Data([1]), epoch: client.sessionWatch.epoch)
        try await client.emptyRecentlyDeleted(recyclePaths: ["a"])
        try await client.setFavorite(assetIds: [1], favorite: true)
        #expect(during == [0])
        #expect(client.indexWatch.mark == 0)
    }

    @Test func twoWritesAtOnceBothHaveToEnd() {
        let watch = IndexWatch()
        watch.begin()
        watch.begin()
        watch.end()
        #expect(watch.mark == nil)
        watch.end()
        #expect(watch.mark == 2)
    }

    @Test func otpRequiredMapsToPrompt() {
        #expect(CoreError.OtpRequired.userMessage.localizedCaseInsensitiveContains("code"))
        #expect(CoreError.OtpRequired.isRetryable == false)
    }

    @Test func networkErrorIsRetryable() {
        let e = CoreError.Network(message: "timeout")
        #expect(e.isRetryable == true)
        #expect(e.userMessage.localizedCaseInsensitiveContains("network"))
    }

    @Test func writeRefusedHasSafeMessage() {
        #expect(CoreError.WriteRefused.userMessage.localizedCaseInsensitiveContains("read-only"))
    }
}
