import XCTest
import Foundation
import HikaTubeCore
@testable import HikaTube

final class ChannelSubscriptionScopeTests: XCTestCase {
    @MainActor
    func testAccountChangeDuringConsentCannotSubscribeOrUnsubscribe() async throws {
        for subscribed in [true, false] {
            let fixture = SubscriptionWriteFixture(suspendAtConsent: true)
            defer { fixture.session.invalidateAndCancel() }
            let write = Task { try await fixture.api.setChannelSubscription(fixture.channelID, subscribed: subscribed) }
            try await fixture.waitForSuspension()
            fixture.scope = .init(settingsRevision: fixture.scope.settingsRevision, accountRevision: UUID())
            fixture.resume()
            do { _ = try await write.value; XCTFail("Changed account must block the explicit write.") }
            catch { XCTAssertEqual((error as? APIError)?.statusCode, 409) }
            let requests = await SubscriptionWriteProtocol.requests.takeAll()
            XCTAssertTrue(requests.isEmpty)
        }
    }

    @MainActor
    func testBackendChangeDuringTokenRefreshCannotSendSubscriptionWrite() async throws {
        let fixture = SubscriptionWriteFixture(suspendAtConsent: false)
        defer { fixture.session.invalidateAndCancel() }
        let write = Task { try await fixture.api.setChannelSubscription(fixture.channelID, subscribed: false) }
        try await fixture.waitForSuspension()
        fixture.scope = .init(settingsRevision: UUID(), accountRevision: fixture.scope.accountRevision)
        fixture.resume()
        do { _ = try await write.value; XCTFail("Changed backend must block DELETE after token refresh.") }
        catch { XCTAssertEqual((error as? APIError)?.statusCode, 409) }
        let requests = await SubscriptionWriteProtocol.requests.takeAll()
        XCTAssertTrue(requests.isEmpty)
    }

    @MainActor
    func testExplicitSubscribeAndUnsubscribeUseTheirMethodsAndDecodeReturnedState() async throws {
        for subscribed in [true, false] {
            let fixture = SubscriptionWriteFixture(suspendAtConsent: false)
            defer { fixture.session.invalidateAndCancel() }
            let write = Task { try await fixture.api.setChannelSubscription(fixture.channelID, subscribed: subscribed) }
            try await fixture.waitForSuspension()
            fixture.resume()
            let state = try await write.value
            XCTAssertEqual(state.channelId, fixture.channelID)
            XCTAssertEqual(state.subscribed, subscribed)
            let requests = await SubscriptionWriteProtocol.requests.takeAll()
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(requests.first?.httpMethod, subscribed ? "POST" : "DELETE")
            XCTAssertEqual(requests.first?.url?.path, "/api/v1/channels/\(fixture.channelID)/subscription")
            XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "X-YouTube-Access-Token"), "refreshed-test-token")
        }
    }
}

@MainActor private final class SubscriptionWriteFixture {
    let channelID = "UCabcdefghijklmnopqrstuv"
    var scope = APIClient.RequestScope(settingsRevision: UUID(), accountRevision: UUID())
    private let suspendAtConsent: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    let session: URLSession
    lazy var api = APIClient(settings: SettingsStore(), account: GoogleAccount(), session: session,
                            credential: { "test-backend-token" }, accessToken: { [unowned self] in
                                if !suspendAtConsent { await suspend() }
                                return "refreshed-test-token"
                            }, authorizeSubscriptionWrite: { [unowned self] in
                                if suspendAtConsent { await suspend() }
                            }, requestScope: { [unowned self] in scope })

    init(suspendAtConsent: Bool) {
        self.suspendAtConsent = suspendAtConsent
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubscriptionWriteProtocol.self]
        session = URLSession(configuration: configuration)
    }
    private func suspend() async { await withCheckedContinuation { continuation = $0 } }
    func waitForSuspension() async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while continuation == nil {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func resume() { continuation?.resume(); continuation = nil }
}

private actor SubscriptionWriteRequests {
    private var values: [URLRequest] = []
    func append(_ request: URLRequest) { values.append(request) }
    func takeAll() -> [URLRequest] { defer { values = [] }; return values }
}

private final class SubscriptionWriteProtocol: URLProtocol, @unchecked Sendable {
    static let requests = SubscriptionWriteRequests()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Task {
            await Self.requests.append(request)
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Type": "application/json"]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            let data = Data("{\"channel_id\":\"UCabcdefghijklmnopqrstuv\",\"subscribed\":\(request.httpMethod == "POST" ? "true" : "false")}".utf8)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { }
}
