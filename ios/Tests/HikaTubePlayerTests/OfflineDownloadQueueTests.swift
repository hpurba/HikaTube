import XCTest
import Foundation
import HikaTubeCore
@testable import HikaTube

final class OfflineDownloadQueueTests: XCTestCase {
    @MainActor
    func testAppQueueDefersMetadataAndTicketsUntilHeadAndRejectsChangedMacBeforeSaving() async throws {
        let fixture = try OfflineQueueFixture()
        defer { fixture.close() }
        let model = fixture.model
        let origin = try model.api.backendOrigin
        let first = try fixture.item("first")
        let second = try fixture.item("second")
        await model.saveToIPhone(first, expectedOrigin: origin)
        let firstMetadata = try await fixture.nextRequest()
        XCTAssertEqual(firstMetadata.request.url?.path, "/api/v1/queue/first")
        await model.saveToIPhone(second, expectedOrigin: origin)
        XCTAssertEqual(model.offline.transfer(origin: origin, queueID: second.id)?.phase, .queued)
        let initialCount = await fixture.requestCount()
        XCTAssertEqual(initialCount, 1, "Waiting rows cannot request metadata or stream tickets.")

        try firstMetadata.respond(OfflineQueueFixture.itemJSON("first"))
        let firstTicket = try await fixture.nextRequest()
        XCTAssertEqual(firstTicket.request.url?.path, "/api/v1/queue/first/stream-url")
        XCTAssertEqual(firstTicket.request.httpMethod, "POST")
        XCTAssertEqual(model.offline.transfer(origin: origin, queueID: second.id)?.phase, .queued)
        let preparingCount = await fixture.requestCount()
        XCTAssertEqual(preparingCount, 2)

        model.offline.cancel(OfflineVideo.key(origin: origin, queueID: first.id))
        let secondMetadata = try await fixture.nextRequest()
        XCTAssertEqual(secondMetadata.request.url?.path, "/api/v1/queue/second")
        XCTAssertEqual(model.offline.transfer(origin: origin, queueID: second.id)?.phase, .preparing)

        // The original request remains held while the app selects another Mac.
        // Swap the real APIClient connection without writing Keychain credentials.
        model.api = fixture.apiForAnotherMac()
        XCTAssertNotEqual(try model.api.backendOrigin, origin)
        try secondMetadata.respond(OfflineQueueFixture.itemJSON("second"))
        try await fixture.waitUntil { model.offline.transfer(origin: origin, queueID: second.id)?.phase == .failed }
        try firstTicket.respond([
            "url": origin + "/api/v1/queue/first/stream?expires=4070908800&signature=test-only",
            "expires_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))
        ])
        await Task.yield()
        XCTAssertEqual(model.offline.transfer(origin: origin, queueID: first.id)?.phase, .cancelled)
        XCTAssertNotNil(model.offline.transfer(origin: origin, queueID: second.id)?.error)
        XCTAssertTrue(model.offline.availableEntries.isEmpty)
        let finalCount = await fixture.requestCount()
        XCTAssertEqual(finalCount, 3, "Neither the canceled ticket nor the previous Mac's metadata can start another ticket or media request.")
    }
}

@MainActor private final class OfflineQueueFixture {
    let id = UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("offline-app-queue-" + UUID().uuidString)
    let model: AppModel
    let session: URLSession
    let defaults: UserDefaults
    let suite = "OfflineDownloadQueueTests-" + UUID().uuidString

    init() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineQueueProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Offline-Queue-Fixture": id]
        session = URLSession(configuration: configuration)
        model = AppModel(offline: OfflineLibrary(rootURL: root, sessionConfiguration: configuration), playbackDefaults: defaults)
        model.api = APIClient(settings: model.settings, account: model.account, session: session, credential: { "test-only" })
    }

    func apiForAnotherMac() -> APIClient {
        let previous = UserDefaults.standard.string(forKey: "backendURL")
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: "backendURL") }
            else { UserDefaults.standard.removeObject(forKey: "backendURL") }
        }
        UserDefaults.standard.set("https://other-mac.example", forKey: "backendURL")
        return APIClient(settings: SettingsStore(), account: model.account, session: session, credential: { "test-only" })
    }

    static func itemJSON(_ id: String) -> [String: Any] {
        ["id": id, "video_id": "local_" + id, "title": "Queued " + id, "status": "ready", "progress": 1,
         "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z"]
    }

    func item(_ id: String) throws -> QueueItem {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(QueueItem.self, from: JSONSerialization.data(withJSONObject: Self.itemJSON(id)))
    }

    func nextRequest() async throws -> OfflineQueueProtocol {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let pending = await OfflineQueueProtocol.requests.take(id: id) { return pending }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }

    func requestCount() async -> Int { await OfflineQueueProtocol.requests.count(id: id) }
    func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func close() {
        for transfer in model.offline.transfers { model.offline.cancel(transfer.id) }
        session.invalidateAndCancel()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

private actor OfflineQueueRequests {
    private var pending: [OfflineQueueProtocol] = []
    private var counts: [String: Int] = [:]
    func append(_ request: OfflineQueueProtocol) {
        pending.append(request)
        counts[request.request.value(forHTTPHeaderField: "X-Offline-Queue-Fixture") ?? "", default: 0] += 1
    }
    func count(id: String) -> Int { counts[id, default: 0] }
    func take(id: String) -> OfflineQueueProtocol? {
        guard let index = pending.firstIndex(where: { $0.request.value(forHTTPHeaderField: "X-Offline-Queue-Fixture") == id }) else { return nil }
        return pending.remove(at: index)
    }
}

private final class OfflineQueueProtocol: URLProtocol, @unchecked Sendable {
    static let requests = OfflineQueueRequests()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Task { await Self.requests.append(self) } }
    override func stopLoading() { }
    func respond(_ object: [String: Any]) throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]))
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: object))
        client?.urlProtocolDidFinishLoading(self)
    }
}
