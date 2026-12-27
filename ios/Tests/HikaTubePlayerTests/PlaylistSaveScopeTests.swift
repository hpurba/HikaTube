import XCTest
import Foundation
import HikaTubeCore
@testable import HikaTube

final class PlaylistSaveScopeTests: XCTestCase {
    @MainActor
    func testAccountChangeDuringTokenRefreshPreventsPlaylistPost() async throws {
        try await assertChangedScopeBlocksSave(accountChanges: true)
    }

    @MainActor
    func testBackendChangeDuringTokenRefreshPreventsPlaylistPost() async throws {
        try await assertChangedScopeBlocksSave(accountChanges: false)
    }

    @MainActor
    private func assertChangedScopeBlocksSave(accountChanges: Bool) async throws {
        let fixture = PlaylistScopeFixture()
        defer { fixture.session.invalidateAndCancel() }
        let save = Task { try await fixture.api.save(video: "abcdefghijk", playlist: "playlist-a") }
        try await fixture.waitForTokenRequest()
        fixture.scope = APIClient.RequestScope(
            settingsRevision: accountChanges ? fixture.scope.settingsRevision : UUID(),
            accountRevision: accountChanges ? UUID() : fixture.scope.accountRevision)
        fixture.finishTokenRefresh()
        do { try await save.value; XCTFail("A changed scope must stop the write.") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 409) }
        let requests = await PlaylistSaveProtocol.requests.takeAll()
        XCTAssertTrue(requests.isEmpty, "No POST should reach the network after the account or backend changes.")
    }

    @MainActor
    func testUnchangedScopePostsOnceWithRefreshedToken() async throws {
        let fixture = PlaylistScopeFixture()
        defer { fixture.session.invalidateAndCancel() }
        let save = Task { try await fixture.api.save(video: "abcdefghijk", playlist: "playlist-a") }
        try await fixture.waitForTokenRequest()
        fixture.finishTokenRefresh()
        try await save.value
        let requests = await PlaylistSaveProtocol.requests.takeAll()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.httpMethod, "POST")
        XCTAssertEqual(requests.first?.url?.path, "/api/v1/playlists/playlist-a/items")
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "X-YouTube-Access-Token"), "refreshed-test-token")
    }

    @MainActor
    func testCancellationDuringTokenRefreshPreventsPlaylistPost() async throws {
        let fixture = PlaylistScopeFixture()
        defer { fixture.session.invalidateAndCancel() }
        let save = Task { try await fixture.api.save(video: "abcdefghijk", playlist: "playlist-a") }
        try await fixture.waitForTokenRequest()
        save.cancel()
        fixture.finishTokenRefresh()
        do { try await save.value; XCTFail("Cancellation must stop the write.") }
        catch { XCTAssertTrue(error is CancellationError) }
        let requests = await PlaylistSaveProtocol.requests.takeAll()
        XCTAssertTrue(requests.isEmpty)
    }
}

@MainActor private final class PlaylistScopeFixture {
    var scope = APIClient.RequestScope(settingsRevision: UUID(), accountRevision: UUID())
    private var tokenContinuation: CheckedContinuation<String?, Never>?
    let session: URLSession
    lazy var api = APIClient(settings: SettingsStore(), account: GoogleAccount(), session: session,
                            credential: { "test-backend-token" }, accessToken: { [unowned self] in
                                await withCheckedContinuation { tokenContinuation = $0 }
                            }, authorizePlaylistWrite: { }, requestScope: { [unowned self] in scope })

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaylistSaveProtocol.self]
        session = URLSession(configuration: configuration)
    }

    func waitForTokenRequest() async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while tokenContinuation == nil {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func finishTokenRefresh() {
        tokenContinuation?.resume(returning: "refreshed-test-token")
        tokenContinuation = nil
    }
}

private actor PlaylistSaveRequests {
    private var values: [URLRequest] = []
    func append(_ request: URLRequest) { values.append(request) }
    func takeAll() -> [URLRequest] { defer { values = [] }; return values }
}

private final class PlaylistSaveProtocol: URLProtocol, @unchecked Sendable {
    static let requests = PlaylistSaveRequests()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Task {
            await Self.requests.append(request)
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Type": "application/json"]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { }
}
