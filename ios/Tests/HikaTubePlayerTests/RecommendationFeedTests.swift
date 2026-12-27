import XCTest
import Foundation
import HikaTubeCore
@testable import HikaTube

final class RecommendationFeedTests: XCTestCase {
    @MainActor
    func testSignedOutForYouReadsLocalActivityWithoutTVOrConsent() async throws {
        let fixture = RecommendationFixture()
        defer { fixture.session.invalidateAndCancel() }
        let load = Task { try await FeedLoader.load(api: fixture.api, source: .recommendations) }
        let pending = try await fixture.nextRequest()
        XCTAssertEqual(pending.request.httpMethod, "POST")
        XCTAssertEqual(pending.request.url?.path, "/api/v1/recommendations")
        XCTAssertNil(pending.request.value(forHTTPHeaderField: "X-YouTube-Access-Token"))
        XCTAssertEqual(try pending.body(), [:])
        try pending.respond()
        let result = try await load.value
        XCTAssertEqual(result.source, .recommendations)
        XCTAssertEqual(result.page.items.map(\.id), ["second", "first"])
        XCTAssertEqual(result.recommendations?.basis, ["watch_activity"])
        XCTAssertNil(result.fallbackReason)
        XCTAssertEqual(fixture.consentRequests, 0)
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testContinuationUsesOptionalAccountAndOpaqueSnapshotWithoutChangingProvider() async throws {
        let fixture = RecommendationFixture()
        fixture.token = "existing-account-token"
        defer { fixture.session.invalidateAndCancel() }
        let cursor = "opaque+snapshot/=="
        let load = Task { try await FeedLoader.load(api: fixture.api, source: .recommendations, pageToken: cursor) }
        let pending = try await fixture.nextRequest()
        XCTAssertEqual(pending.request.url?.path, "/api/v1/recommendations")
        XCTAssertEqual(pending.request.value(forHTTPHeaderField: "X-YouTube-Access-Token"), "existing-account-token")
        XCTAssertEqual(try pending.body(), ["page_token": cursor])
        try pending.respond()
        let result = try await load.value
        XCTAssertEqual(result.page.nextPageToken, "next+snapshot/==")
        XCTAssertEqual(result.source, .recommendations)
        XCTAssertEqual(fixture.consentRequests, 0)
    }

    @MainActor
    func testUnavailableRecommendationsNeverFallBackToPopularOrTV() async throws {
        let fixture = RecommendationFixture()
        defer { fixture.session.invalidateAndCancel() }
        let load = Task { try await FeedLoader.load(api: fixture.api, source: .recommendations) }
        try await fixture.nextRequest().respond(status: 503, json: #"{"detail":"Recommendation sources unavailable"}"#)
        do { _ = try await load.value; XCTFail("The source error must remain actionable.") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 503) }
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 1, "The loader must not silently substitute another feed.")
    }

    @MainActor
    func testExpiredSnapshotRetains410ForRefreshInsteadOfProviderFallback() async throws {
        let fixture = RecommendationFixture()
        defer { fixture.session.invalidateAndCancel() }
        let load = Task { try await FeedLoader.load(api: fixture.api, source: .recommendations, pageToken: "expired") }
        try await fixture.nextRequest().respond(status: 410, json: #"{"detail":"Snapshot expired"}"#)
        do { _ = try await load.value; XCTFail("An expired cursor needs a new first page.") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 410) }
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testWrongSourceCannotAppearUnderForYouLabel() async throws {
        let fixture = RecommendationFixture()
        defer { fixture.session.invalidateAndCancel() }
        let load = Task { try await fixture.api.recommendations() }
        try await fixture.nextRequest().respond(json: #"{"items":[],"source":"popular","personalized":false}"#)
        do { _ = try await load.value; XCTFail("Public charts must not be labeled recommendations.") }
        catch { XCTAssertTrue(error is APIError) }
    }

    @MainActor
    func testFailedAccountRefreshCannotSilentlyBecomeAnonymousRecommendations() async throws {
        let fixture = RecommendationFixture()
        fixture.tokenError = APIError(message: "Sign in again", statusCode: 401)
        defer { fixture.session.invalidateAndCancel() }
        do { _ = try await FeedLoader.load(api: fixture.api, source: .recommendations); XCTFail("Keep account recovery actionable.") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 401) }
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(fixture.consentRequests, 0)
    }

    @MainActor
    func testAccountChangeWhileRefreshingTokenPreventsRecommendationsRequest() async throws {
        try await assertTokenRefreshScopeChange(account: true)
    }

    @MainActor
    func testBackendChangeWhileRefreshingTokenPreventsRecommendationsRequest() async throws {
        try await assertTokenRefreshScopeChange(account: false)
    }

    @MainActor
    private func assertTokenRefreshScopeChange(account: Bool) async throws {
        let fixture = RecommendationFixture()
        fixture.holdToken = true
        defer { fixture.session.invalidateAndCancel() }
        let load = Task { try await fixture.api.recommendations() }
        try await fixture.waitForTokenRequest()
        fixture.scope = APIClient.RequestScope(
            settingsRevision: account ? fixture.scope.settingsRevision : UUID(),
            accountRevision: account ? UUID() : fixture.scope.accountRevision)
        fixture.finishTokenRefresh()
        do { _ = try await load.value; XCTFail("The previous account/backend request must be rejected.") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 409) }
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 0)
    }

    @MainActor
    func testAccountChangeDuringResponseCannotReturnOldRecommendations() async throws {
        let fixture = RecommendationFixture()
        defer { fixture.session.invalidateAndCancel() }
        let load = Task { try await fixture.api.recommendations() }
        let pending = try await fixture.nextRequest()
        fixture.scope = APIClient.RequestScope(settingsRevision: fixture.scope.settingsRevision, accountRevision: UUID())
        try pending.respond()
        do { _ = try await load.value; XCTFail("Account changes invalidate the in-flight result.") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 409) }
    }

    @MainActor
    func testCancellationDuringTokenRefreshCannotStartNetworkRequest() async throws {
        let fixture = RecommendationFixture()
        fixture.holdToken = true
        defer { fixture.session.invalidateAndCancel() }
        let load = Task { try await fixture.api.recommendations() }
        try await fixture.waitForTokenRequest()
        load.cancel()
        fixture.finishTokenRefresh()
        do { _ = try await load.value; XCTFail("Canceled loads cannot reach the backend.") }
        catch { XCTAssertTrue(error is CancellationError) }
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 0)
    }
}

@MainActor private final class RecommendationFixture {
    let id = UUID().uuidString
    let session: URLSession
    var scope = APIClient.RequestScope(settingsRevision: UUID(), accountRevision: UUID())
    var token: String?
    var tokenError: APIError?
    var holdToken = false
    var consentRequests = 0
    private var tokenContinuation: CheckedContinuation<String?, Never>?
    lazy var api = APIClient(settings: SettingsStore(), account: GoogleAccount(), session: session,
                            credential: { [unowned self] in id }, accessToken: { [unowned self] in
                                if let tokenError { throw tokenError }
                                if holdToken { return await withCheckedContinuation { tokenContinuation = $0 } }
                                return token
                            }, authorizePlaylistWrite: { [unowned self] in consentRequests += 1 },
                            authorizeSubscriptionWrite: { [unowned self] in consentRequests += 1 },
                            requestScope: { [unowned self] in scope })

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecommendationProtocol.self]
        session = URLSession(configuration: configuration)
    }

    func nextRequest() async throws -> RecommendationProtocol {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let request = await RecommendationProtocol.requests.take(id: id) { return request }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }

    func requestCount() async -> Int { await RecommendationProtocol.requests.count(id: id) }

    func waitForTokenRequest() async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while tokenContinuation == nil {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func finishTokenRefresh() { tokenContinuation?.resume(returning: token); tokenContinuation = nil }
}

private actor RecommendationRequests {
    private var pending: [RecommendationProtocol] = []
    private var counts: [String: Int] = [:]
    func append(_ request: RecommendationProtocol) {
        pending.append(request)
        counts[request.request.value(forHTTPHeaderField: "Authorization") ?? "", default: 0] += 1
    }
    func count(id: String) -> Int { counts["Bearer \(id)", default: 0] }
    func take(id: String) -> RecommendationProtocol? {
        guard let index = pending.firstIndex(where: { $0.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(id)" }) else { return nil }
        return pending.remove(at: index)
    }
}

private final class RecommendationProtocol: URLProtocol, @unchecked Sendable {
    static let requests = RecommendationRequests()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Task { await Self.requests.append(self) } }
    override func stopLoading() { }

    func body() throws -> [String: String] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                data.append(contentsOf: buffer.prefix(read))
            }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
    }

    func respond(status: Int = 200, json: String = #"""
        {"items":[{"id":"second","title":"Topic match","channel":"B"},{"id":"first","title":"Related","channel":"A"}],
         "next_page_token":"next+snapshot/==","source":"hikatube_recommendations","personalized":true,
         "basis":["watch_activity"],"partial":false,"notice":"From recent HikaTube playback."}
        """#) throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]))
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
