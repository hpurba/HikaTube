import XCTest
import Foundation
import Combine
import HikaTubeCore
@testable import HikaTube

/// Gate actual APIClient responses to reproduce polling/reorder races without
/// network access, backend credentials, or writes to the credential store.
final class QueueModelTests: XCTestCase {
    @MainActor
    func testQuickAddStartsDownloadWithoutOpeningPlaybackAndIgnoresDuplicateTap() async throws {
        let fixture = try QueueModelFixture()
        defer { fixture.remove() }
        let add = Task { await fixture.model.addDownloadWithoutPlaying("https://youtu.be/fixture") }
        let request = try await nextRequest(method: "POST")
        XCTAssertEqual(request.request.url?.path, "/api/v1/queue")
        XCTAssertTrue(fixture.model.isAddingDownload)
        await fixture.model.addDownloadWithoutPlaying("https://youtu.be/fixture")
        let duplicate = await QueueStubProtocol.requests.take(method: "POST")
        XCTAssertNil(duplicate)
        try request.respond(ids: ["new"])
        await add.value
        XCTAssertEqual(fixture.model.queue.map(\.id), ["new"])
        XCTAssertNil(fixture.model.playbackPresentation.watch)
        XCTAssertFalse(fixture.model.showAddQueue)
        XCTAssertFalse(fixture.model.isAddingDownload)
        XCTAssertTrue(fixture.model.downloadNotice?.contains("Added to queue") == true)
    }

    @MainActor
    func testQuickAddFailureShowsFeedbackWithoutOpeningPlayer() async throws {
        let fixture = try QueueModelFixture()
        defer { fixture.remove() }
        let add = Task { await fixture.model.addDownloadWithoutPlaying("https://youtu.be/fixture") }
        try await nextRequest(method: "POST").respond(ids: [], status: 503)
        await add.value
        XCTAssertTrue(fixture.model.queue.isEmpty)
        XCTAssertNil(fixture.model.playbackPresentation.watch)
        XCTAssertNotNil(fixture.model.downloadNotice)
        XCTAssertFalse(fixture.model.isAddingDownload)
    }

    @MainActor
    func testChangedCredentialsAtSameOriginDiscardStalePollError() async throws {
        let fixture = try QueueModelFixture()
        defer { fixture.remove() }
        try await seed(fixture.model)
        let poll = Task { await fixture.model.refreshQueue() }
        let response = try await nextRequest(method: "GET")
        try fixture.model.settings.save(server: fixture.origin, token: "new-fixture-token")
        try response.respond(ids: [], status: 401)
        await poll.value
        XCTAssertNil(fixture.model.queueError)
        XCTAssertEqual(fixture.model.queue.map(\.id), ["a", "b", "c"])
    }

    @MainActor
    func testUnchangedPollDoesNotRepublishQueueOrInvalidateMenus() async throws {
        let fixture = try QueueModelFixture()
        defer { fixture.remove() }
        try await seed(fixture.model)
        var changes = 0
        let observation = fixture.model.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        let poll = Task { await fixture.model.refreshQueue() }
        try await nextRequest(method: "GET").respond(ids: ["a", "b", "c"])
        await poll.value
        XCTAssertEqual(changes, 0, "A no-op background poll must leave the presented UI alone.")
    }

    @MainActor
    func testEarlierPollCannotOverwriteNewerRefreshOrSurfaceItsError() async throws {
        for oldStatus in [200, 503] {
            let fixture = try QueueModelFixture()
            defer { fixture.remove() }
            try await seed(fixture.model)
            let older = Task { await fixture.model.refreshQueue() }
            let oldResponse = try await nextRequest(method: "GET")
            let newer = Task { await fixture.model.refreshQueue() }
            try await nextRequest(method: "GET").respond(ids: ["c", "a"])
            await newer.value
            try oldResponse.respond(ids: ["a", "b", "c"], status: oldStatus)
            await older.value
            XCTAssertEqual(fixture.model.queue.map(\.id), ["c", "a"])
            XCTAssertNil(fixture.model.queueError)
        }
    }

    @MainActor
    func testSuccessfulDeletionCannotBeUndoneByEarlierQueuePoll() async throws {
        let fixture = try QueueModelFixture()
        defer { fixture.remove() }
        try await seed(fixture.model)
        let poll = Task { await fixture.model.refreshQueue() }
        let stalePoll = try await nextRequest(method: "GET")
        let deletion = Task { try await fixture.model.removeQueueItem("b", expectedOrigin: fixture.origin) }
        let request = try await nextRequest(method: "DELETE")
        XCTAssertEqual(request.request.url?.path, "/api/v1/queue/b")
        XCTAssertEqual(fixture.model.queue.map(\.id), ["a", "b", "c"],
                       "Keep the row until the Mac confirms deletion.")
        try request.respond(ids: [])
        try await deletion.value
        XCTAssertEqual(fixture.model.queue.map(\.id), ["a", "c"])

        try stalePoll.respond(ids: ["a", "b", "c"])
        await poll.value
        XCTAssertEqual(fixture.model.queue.map(\.id), ["a", "c"],
                       "A poll already in flight must not restore the deleted row.")
    }

    @MainActor
    func testDeletionConfirmedForAnotherMacDoesNotSendARequest() async throws {
        let fixture = try QueueModelFixture()
        defer { fixture.remove() }
        try await seed(fixture.model)
        do {
            try await fixture.model.removeQueueItem("b", expectedOrigin: "https://previous-mac.example")
            XCTFail("Confirmation must remain bound to the Mac that showed the row.")
        } catch { XCTAssertEqual((error as? APIError)?.statusCode, 409) }
        let unexpected = await QueueStubProtocol.requests.take(method: "DELETE")
        XCTAssertNil(unexpected)
        XCTAssertEqual(fixture.model.queue.map(\.id), ["a", "b", "c"])
    }

    @MainActor
    func testPollStartedBeforeReorderCannotRestoreTheOldOrder() async throws {
        let fixture = try QueueModelFixture()
        defer { fixture.remove() }
        try await seed(fixture.model)
        let poll = Task { await fixture.model.refreshQueue() }
        let stalePoll = try await nextRequest(method: "GET")
        let move = Task { try await fixture.model.reorderQueue(["b", "a", "c"], expectedOrigin: fixture.origin) }
        let save = try await nextRequest(method: "PUT")
        XCTAssertEqual(fixture.model.queue.map(\.id), ["b", "a", "c"])

        try stalePoll.respond(ids: ["a", "b", "c"])
        await poll.value
        XCTAssertEqual(fixture.model.queue.map(\.id), ["b", "a", "c"], "An older poll must not undo the visible drag.")
        try save.respond(ids: ["b", "a", "c"])
        try await move.value
        XCTAssertEqual(fixture.model.queue.map(\.id), ["b", "a", "c"])
    }

    @MainActor
    func testPollStartedDuringReorderCannotOverwriteTheSavedOrder() async throws {
        let fixture = try QueueModelFixture()
        defer { fixture.remove() }
        try await seed(fixture.model)
        let move = Task { try await fixture.model.reorderQueue(["c", "a", "b"], expectedOrigin: fixture.origin) }
        let save = try await nextRequest(method: "PUT")
        let poll = Task { await fixture.model.refreshQueue() }
        let stalePoll = try await nextRequest(method: "GET")

        try save.respond(ids: ["c", "a", "b"])
        try await move.value
        try stalePoll.respond(ids: ["a", "b", "c"])
        await poll.value
        XCTAssertEqual(fixture.model.queue.map(\.id), ["c", "a", "b"], "A poll started during saving stays stale after saving completes.")
    }

    @MainActor
    func testFailedReorderRestoresServerOrderAndCanBeRetried() async throws {
        let fixture = try QueueModelFixture()
        defer { fixture.remove() }
        try await seed(fixture.model)
        let move = Task { try await fixture.model.reorderQueue(["b", "a", "c"], expectedOrigin: fixture.origin) }
        let save = try await nextRequest(method: "PUT")
        try save.respond(ids: [], status: 503)
        let refresh = try await nextRequest(method: "GET")
        XCTAssertEqual(fixture.model.queue.map(\.id), ["a", "b", "c"])
        try refresh.respond(ids: ["a", "b", "c"])
        do { try await move.value; XCTFail("A failed save must surface an error.") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 503) }

        let retry = Task { try await fixture.model.reorderQueue(["b", "a", "c"], expectedOrigin: fixture.origin) }
        try await nextRequest(method: "PUT").respond(ids: ["b", "a", "c"])
        try await retry.value
        XCTAssertEqual(fixture.model.queue.map(\.id), ["b", "a", "c"])
    }

    @MainActor
    private func seed(_ model: AppModel) async throws {
        let load = Task { await model.refreshQueue() }
        try await nextRequest(method: "GET").respond(ids: ["a", "b", "c"])
        await load.value
        XCTAssertEqual(model.queue.map(\.id), ["a", "b", "c"])
    }

    private func nextRequest(method: String) async throws -> QueueStubProtocol {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let request = await QueueStubProtocol.requests.take(method: method) { return request }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for mocked queue \(method).")
        throw URLError(.timedOut)
    }
}

@MainActor private final class QueueModelFixture {
    let model: AppModel
    let origin: String
    let root: URL
    let defaults: UserDefaults
    let suite: String
    let session: URLSession

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("queue-race-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "QueueModelTests-" + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults, configuredServer: "https://queue-fixture.example",
                                     readCredential: { "" }, saveCredential: { _ in })
        model = AppModel(settings: settings, offline: OfflineLibrary(rootURL: root), playbackDefaults: defaults)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QueueStubProtocol.self]
        session = URLSession(configuration: configuration)
        model.api = APIClient(settings: model.settings, account: model.account, session: session, credential: { "test-only" })
        origin = try model.api.backendOrigin
    }

    func remove() {
        session.invalidateAndCancel()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

private actor QueueStubRequests {
    private var pending: [QueueStubProtocol] = []
    func append(_ request: QueueStubProtocol) { pending.append(request) }
    func take(method: String) -> QueueStubProtocol? {
        guard let index = pending.firstIndex(where: { $0.request.httpMethod == method }) else { return nil }
        return pending.remove(at: index)
    }
}

private final class QueueStubProtocol: URLProtocol, @unchecked Sendable {
    static let requests = QueueStubRequests()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Task { await Self.requests.append(self) } }
    override func stopLoading() { }

    func respond(ids: [String], status: Int = 200) throws {
        let items = ids.map { id in
            ["id": id, "title": "Video " + id, "status": "queued", "progress": 0,
             "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z"] as [String: Any]
        }
        let responseObject: [String: Any]
        if request.httpMethod == "POST" && status == 200 { responseObject = items.first ?? [:] }
        else { responseObject = ["items": items] }
        let body = try JSONSerialization.data(withJSONObject: responseObject)
        let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                                                   httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]))
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
