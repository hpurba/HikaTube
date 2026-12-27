import XCTest
import Foundation
import HikaTubeCore
@testable import HikaTube

final class CommentsTests: XCTestCase {
    @MainActor
    func testPublicCommentsBypassBrokenOptionalOAuthAndPreserveLongOpaqueCursor() async throws {
        let fixture = CommentsFixture()
        defer { fixture.close() }
        fixture.tokenError = APIError(message: "Expired account", statusCode: 401)
        let cursor = String(repeating: "opaque+/-_=", count: 80)
        let load = Task { try await fixture.model.api.comments("abcdefghijk", pageToken: cursor, order: "time") }
        let pending = try await fixture.nextRequest()
        XCTAssertEqual(pending.query("page_token"), cursor)
        XCTAssertEqual(pending.query("order"), "time")
        XCTAssertNil(pending.request.value(forHTTPHeaderField: "X-YouTube-Access-Token"))
        try pending.respond(items: ["public"], next: "next")
        let page = try await load.value
        XCTAssertEqual(page.items.map(\.id), ["public"])
        XCTAssertEqual(page.items.first?.authorThumbnailUrl, "https://images.example/avatar.jpg")
        XCTAssertEqual(fixture.tokenRequests, 0)
    }

    @MainActor
    func testOnlyExplicitKeylessResponseRetriesWithExistingOAuth() async throws {
        let fixture = CommentsFixture()
        fixture.token = "current-token"
        defer { fixture.close() }
        let load = Task { try await fixture.model.api.comments("abcdefghijk") }
        try await fixture.nextRequest().respondMissingPublicKey()
        let authenticated = try await fixture.nextRequest()
        XCTAssertEqual(authenticated.request.value(forHTTPHeaderField: "X-YouTube-Access-Token"), "current-token")
        try authenticated.respond(items: ["account"])
        let page = try await load.value
        XCTAssertEqual(page.items.map(\.id), ["account"])
        XCTAssertEqual(fixture.tokenRequests, 1)
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 2)
    }

    @MainActor
    func testKeylessSignedOutResponseOffersSignInWithoutDuplicateRequest() async throws {
        let fixture = CommentsFixture()
        defer { fixture.close() }
        let load = Task { try await fixture.model.api.comments("abcdefghijk") }
        try await fixture.nextRequest().respondMissingPublicKey()
        do { _ = try await load.value; XCTFail("A keyless backend requires sign-in.") }
        catch { XCTAssertEqual((error as? APIError)?.code, "youtube_auth_required") }
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testDisabledQuotaAndTransportResponsesNeverTriggerOAuthRetry() async throws {
        let fixture = CommentsFixture()
        fixture.token = "current-token"
        defer { fixture.close() }
        for status in [403, 429, 502, 503] {
            let load = Task { try await fixture.model.api.comments("abcdefghijk") }
            try await fixture.nextRequest().respond(status: status, object: ["detail": "Unavailable"])
            do { _ = try await load.value; XCTFail("Preserve the actual comments error.") }
            catch { XCTAssertEqual((error as? APIError)?.statusCode, status) }
        }
        XCTAssertEqual(fixture.tokenRequests, 0)
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 4)
    }

    @MainActor
    func testAccountChangeDuringFallbackTokenRefreshPreventsAuthenticatedRequest() async throws {
        let fixture = CommentsFixture()
        fixture.holdToken = true
        defer { fixture.close() }
        let load = Task { try await fixture.model.api.comments("abcdefghijk") }
        try await fixture.nextRequest().respondMissingPublicKey()
        try await fixture.waitUntil { fixture.tokenContinuation != nil }
        fixture.model.account.signOut()
        fixture.tokenContinuation?.resume(returning: "previous-account-token")
        fixture.tokenContinuation = nil
        do { _ = try await load.value; XCTFail("Account changes must invalidate the fallback request.") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 409) }
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testOpeningAndPagingDeduplicateRequestsAndStopContinuationCycles() async throws {
        let fixture = CommentsFixture()
        defer { fixture.close() }
        let comments = CommentsCoordinator()
        defer { comments.stop() }
        comments.load(videoID: "abcdefghijk", model: fixture.model)
        comments.load(videoID: "abcdefghijk", model: fixture.model)
        try await fixture.nextRequest().respond(items: ["one", "one"], next: "a")
        try await fixture.waitUntil { comments.hasLoaded }
        comments.load(videoID: "abcdefghijk", model: fixture.model)
        comments.loadMore(videoID: "abcdefghijk", model: fixture.model)
        comments.loadMore(videoID: "abcdefghijk", model: fixture.model)
        let second = try await fixture.nextRequest()
        XCTAssertEqual(second.query("page_token"), "a")
        try second.respond(items: ["one", "two"], next: "b")
        try await fixture.waitUntil { comments.pages.items.count == 2 }
        comments.loadMore(videoID: "abcdefghijk", model: fixture.model)
        let third = try await fixture.nextRequest()
        XCTAssertEqual(third.query("page_token"), "b")
        try third.respond(items: ["three"], next: "a")
        try await fixture.waitUntil { comments.pages.items.count == 3 }
        XCTAssertEqual(comments.pages.items.map(\.id), ["one", "two", "three"])
        XCTAssertNil(comments.pages.nextPageToken)
        XCTAssertTrue(comments.pages.repeatedTokenDetected)
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 3)
    }

    @MainActor
    func testFailedPageKeepsCommentsAndRetriesSameCursor() async throws {
        let fixture = CommentsFixture()
        defer { fixture.close() }
        let comments = CommentsCoordinator()
        defer { comments.stop() }
        comments.load(videoID: "abcdefghijk", model: fixture.model)
        try await fixture.nextRequest().respond(items: ["one"], next: "opaque+next==")
        try await fixture.waitUntil { comments.hasLoaded }
        comments.loadMore(videoID: "abcdefghijk", model: fixture.model)
        try await fixture.nextRequest().respond(status: 503, object: ["detail": "Unavailable"])
        try await fixture.waitUntil { comments.moreError != nil }
        XCTAssertEqual(comments.pages.items.map(\.id), ["one"])
        comments.loadMore(videoID: "abcdefghijk", model: fixture.model)
        let retry = try await fixture.nextRequest()
        XCTAssertEqual(retry.query("page_token"), "opaque+next==")
        try retry.respond(items: ["two"])
        try await fixture.waitUntil { comments.pages.items.count == 2 }
        XCTAssertNil(comments.moreError)
    }

    @MainActor
    func testClosingDuringFirstLoadCanReopenWithoutStalePage() async throws {
        let fixture = CommentsFixture()
        defer { fixture.close() }
        let comments = CommentsCoordinator()
        defer { comments.stop() }
        comments.load(videoID: "abcdefghijk", model: fixture.model)
        let stale = try await fixture.nextRequest()
        comments.stop()
        XCTAssertFalse(comments.hasLoaded)
        comments.load(videoID: "abcdefghijk", model: fixture.model)
        try await fixture.nextRequest().respond(items: ["returned"])
        try await fixture.waitUntil { comments.hasLoaded }
        try stale.respond(items: ["stale"])
        await Task.yield()
        XCTAssertEqual(comments.pages.items.map(\.id), ["returned"])
    }

    @MainActor
    func testClosingDuringContinuationKeepsFirstPageAndResumesSameCursorOnReopen() async throws {
        let fixture = CommentsFixture()
        defer { fixture.close() }
        let comments = CommentsCoordinator()
        defer { comments.stop() }
        comments.load(videoID: "abcdefghijk", model: fixture.model)
        try await fixture.nextRequest().respond(items: ["one"], next: "resume+cursor==")
        try await fixture.waitUntil { comments.hasLoaded }
        comments.loadMore(videoID: "abcdefghijk", model: fixture.model)
        let canceled = try await fixture.nextRequest()
        comments.stop()
        XCTAssertTrue(comments.hasLoaded)
        XCTAssertFalse(comments.isLoadingMore)
        XCTAssertEqual(comments.pages.items.map(\.id), ["one"])
        XCTAssertEqual(comments.pages.nextPageToken, "resume+cursor==")

        comments.load(videoID: "abcdefghijk", model: fixture.model)
        comments.loadMore(videoID: "abcdefghijk", model: fixture.model)
        let resumed = try await fixture.nextRequest()
        XCTAssertEqual(resumed.query("page_token"), "resume+cursor==")
        try resumed.respond(items: ["two"])
        try await fixture.waitUntil { comments.pages.items.count == 2 }
        try canceled.respond(items: ["stale"], next: "wrong-cursor")
        await Task.yield()
        XCTAssertEqual(comments.pages.items.map(\.id), ["one", "two"])
        XCTAssertNil(comments.pages.nextPageToken)
        XCTAssertNil(comments.moreError)
        let count = await fixture.requestCount()
        XCTAssertEqual(count, 3, "Reopening preserves the first page instead of fetching it again.")
    }

    @MainActor
    func testNewVideoDiscardsPendingPageAndResetsSort() async throws {
        let fixture = CommentsFixture()
        defer { fixture.close() }
        let comments = CommentsCoordinator()
        defer { comments.stop() }
        comments.setOrder(.newest, videoID: "abcdefghijk", model: fixture.model)
        let stale = try await fixture.nextRequest()
        XCTAssertEqual(stale.query("order"), "time")
        comments.load(videoID: "other-video", model: fixture.model)
        let current = try await fixture.nextRequest()
        XCTAssertEqual(current.query("order"), "relevance")
        try current.respond(items: ["current"])
        try await fixture.waitUntil { comments.hasLoaded }
        try stale.respond(items: ["previous-video"], next: "stale-cursor")
        await Task.yield()
        XCTAssertEqual(comments.pages.items.map(\.id), ["current"])
        XCTAssertNil(comments.pages.nextPageToken)
        XCTAssertEqual(comments.order, .top)
    }

    @MainActor
    func testAccountChangeDiscardsOldPageAndLoadsUnderNewScope() async throws {
        let fixture = CommentsFixture()
        defer { fixture.close() }
        let comments = CommentsCoordinator()
        defer { comments.stop() }
        comments.load(videoID: "abcdefghijk", model: fixture.model)
        let stale = try await fixture.nextRequest()
        fixture.model.account.signOut()
        comments.load(videoID: "abcdefghijk", model: fixture.model)
        try await fixture.nextRequest().respond(items: ["new-scope"])
        try await fixture.waitUntil { comments.hasLoaded }
        try stale.respond(items: ["old-scope"])
        await Task.yield()
        XCTAssertEqual(comments.pages.items.map(\.id), ["new-scope"])
        XCTAssertNil(comments.error)
    }
}

@MainActor private final class CommentsFixture {
    let id = UUID().uuidString
    let model = AppModel()
    let session: URLSession
    var token: String?
    var tokenError: APIError?
    var tokenRequests = 0
    var holdToken = false
    var tokenContinuation: CheckedContinuation<String?, Never>?

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CommentsProtocol.self]
        session = URLSession(configuration: configuration)
        model.api = APIClient(settings: model.settings, account: model.account, session: session,
                              credential: { [unowned self] in id }, accessToken: { [unowned self] in
                                  tokenRequests += 1
                                  if let tokenError { throw tokenError }
                                  if holdToken { return await withCheckedContinuation { tokenContinuation = $0 } }
                                  return token
                              })
    }

    func nextRequest() async throws -> CommentsProtocol {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let pending = await CommentsProtocol.requests.take(id: id) { return pending }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }

    func requestCount() async -> Int { await CommentsProtocol.requests.count(id: id) }
    func close() { session.invalidateAndCancel() }
    func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor CommentsRequests {
    private var pending: [CommentsProtocol] = []
    private var counts: [String: Int] = [:]
    func append(_ request: CommentsProtocol) {
        pending.append(request)
        counts[request.request.value(forHTTPHeaderField: "Authorization") ?? "", default: 0] += 1
    }
    func count(id: String) -> Int { counts["Bearer \(id)", default: 0] }
    func take(id: String) -> CommentsProtocol? {
        guard let index = pending.firstIndex(where: { $0.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(id)" }) else { return nil }
        return pending.remove(at: index)
    }
}

private final class CommentsProtocol: URLProtocol, @unchecked Sendable {
    static let requests = CommentsRequests()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Task { await Self.requests.append(self) } }
    override func stopLoading() { }
    func query(_ name: String) -> String? {
        request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value }
    }
    func respond(items: [String], next: String? = nil) throws {
        var object: [String: Any] = ["items": items.map {
            ["id": $0, "author": "Viewer", "text": "Comment " + $0, "author_thumbnail_url": "https://images.example/avatar.jpg"]
        }]
        if let next { object["next_page_token"] = next }
        try respond(status: 200, object: object)
    }
    func respondMissingPublicKey() throws {
        try respond(status: 503, object: ["detail": ["code": "youtube_public_key_unavailable", "message": "Sign in to load comments."]])
    }
    func respond(status: Int, object: [String: Any]) throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]))
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: object))
        client?.urlProtocolDidFinishLoading(self)
    }
}
