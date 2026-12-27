import XCTest
import Foundation
import HikaTubeCore
@testable import HikaTube

final class APIRequestScopeTests: XCTestCase {
    @MainActor
    func testBrowseTokenRefreshCannotSendToChangedConnectionOrAccount() async throws {
        for accountChanges in [true, false] {
            let fixture = try RequestScopeFixture()
            defer { fixture.close() }
            let browse = Task { try await fixture.api.search("synthetic query") }
            try await fixture.waitForToken()
            fixture.changeScope(accountOnly: accountChanges)
            fixture.resumeToken()
            do { _ = try await browse.value; XCTFail("Stale OAuth must never be sent.") }
            catch { XCTAssertEqual((error as? APIError)?.statusCode, 409) }
            let requests = await RequestScopeProtocol.requests.takeAll()
            XCTAssertTrue(requests.isEmpty)
        }
    }

    @MainActor
    func testBrowseResponseIsRejectedAfterAccountChanges() async throws {
        let fixture = try RequestScopeFixture(holdResponses: true)
        defer { fixture.close() }
        let browse = Task { try await fixture.api.search("synthetic query") }
        try await fixture.waitForToken()
        fixture.resumeToken()
        let response = try await nextRequest()
        fixture.changeScope(accountOnly: true)
        response.respond()
        do { _ = try await browse.value; XCTFail("An old account response must not be published.") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 409) }
    }

    @MainActor
    func testPrivateQueueResponseFollowsBackendButNotGoogleAccountScope() async throws {
        for accountOnly in [false, true] {
            let fixture = try RequestScopeFixture(holdResponses: true)
            defer { fixture.close() }
            let queue = Task { try await fixture.api.queue() }
            let response = try await nextRequest()
            fixture.changeScope(accountOnly: accountOnly)
            response.respond()
            do {
                let items = try await queue.value
                XCTAssertTrue(accountOnly, "A backend settings change must invalidate its queue response.")
                XCTAssertTrue(items.isEmpty)
            } catch {
                XCTAssertFalse(accountOnly, "Signing out of Google must not interrupt private Mac queue reads.")
                XCTAssertEqual((error as? APIError)?.statusCode, 409)
            }
        }
    }

    @MainActor
    func testUnchangedBrowseSendsOneRequestWithRefreshedToken() async throws {
        let fixture = try RequestScopeFixture()
        defer { fixture.close() }
        let browse = Task { try await fixture.api.search("synthetic query") }
        try await fixture.waitForToken()
        fixture.resumeToken()
        let page = try await browse.value
        XCTAssertTrue(page.items.isEmpty)
        let requests = await RequestScopeProtocol.requests.takeAll()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.request.value(forHTTPHeaderField: "X-YouTube-Access-Token"), "fixture-youtube-token")
    }

    private func nextRequest() async throws -> RequestScopeProtocol {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let request = await RequestScopeProtocol.requests.take() { return request }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }
}

@MainActor private final class RequestScopeFixture {
    var scope = APIClient.RequestScope(settingsRevision: UUID(), accountRevision: UUID())
    private var token: CheckedContinuation<String?, Never>?
    let session: URLSession
    let settings: SettingsStore
    let defaults: UserDefaults
    let suite = "RequestScopeTests-" + UUID().uuidString
    lazy var api = APIClient(settings: settings, account: GoogleAccount(), session: session,
                            credential: { "fixture-backend-token" }, accessToken: { [unowned self] in
                                await withCheckedContinuation { token = $0 }
                            }, requestScope: { [unowned self] in scope })

    init(holdResponses: Bool = false) throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        settings = SettingsStore(defaults: defaults, configuredServer: "https://fixture.example",
                                 readCredential: { "" }, saveCredential: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RequestScopeProtocol.self]
        if holdResponses { configuration.httpAdditionalHeaders = ["X-Fixture-Hold": "1"] }
        session = URLSession(configuration: configuration)
    }
    func changeScope(accountOnly: Bool) {
        scope = .init(settingsRevision: accountOnly ? scope.settingsRevision : UUID(),
                      accountRevision: accountOnly ? UUID() : scope.accountRevision)
    }
    func waitForToken() async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while token == nil {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func resumeToken() { token?.resume(returning: "fixture-youtube-token"); token = nil }
    func close() { resumeToken(); session.invalidateAndCancel(); defaults.removePersistentDomain(forName: suite) }
}

private actor RequestScopeRequests {
    private var values: [RequestScopeProtocol] = []
    func append(_ request: RequestScopeProtocol) { values.append(request) }
    func take() -> RequestScopeProtocol? { values.isEmpty ? nil : values.removeFirst() }
    func takeAll() -> [RequestScopeProtocol] { defer { values = [] }; return values }
}

private final class RequestScopeProtocol: URLProtocol, @unchecked Sendable {
    static let requests = RequestScopeRequests()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Task {
            await Self.requests.append(self)
            if request.value(forHTTPHeaderField: "X-Fixture-Hold") != "1" { respond() }
        }
    }
    override func stopLoading() { }
    func respond() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"items\":[]}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
