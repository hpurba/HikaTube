import XCTest
import Foundation
import HikaTubeCore
@testable import HikaTube

final class PreviewURLTests: XCTestCase {
    @MainActor
    func testCancelingPendingPreviewRequestCannotReturnAPlayableURL() async throws {
        let fixture = PreviewTicketFixture()
        defer { fixture.session.invalidateAndCancel() }
        let request = Task { try await fixture.api.previewURL("abcdefghijk") }
        let pending = try await fixture.nextRequest()
        XCTAssertEqual(pending.request.httpMethod, "POST")
        XCTAssertEqual(pending.request.url?.path, "/api/v1/videos/abcdefghijk/preview")
        request.cancel()
        do { _ = try await request.value; XCTFail("A canceled preview must never start playback.") }
        catch {
            XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
    }

    @MainActor
    func testExpiredAndMalformedPreviewTicketsAreRejected() async throws {
        let fixture = PreviewTicketFixture()
        defer { fixture.session.invalidateAndCancel() }
        for expiry in ["2000-01-01T00:00:00Z", "not-a-date"] {
            let request = Task { try await fixture.api.previewURL("abcdefghijk") }
            try await fixture.nextRequest().respond(url: "https://media.example/preview?signature=test", expiry: expiry)
            do { _ = try await request.value; XCTFail("Expired or unreadable tickets cannot be played.") }
            catch { XCTAssertTrue(error is APIError) }
        }
    }

    @MainActor
    func testInsecureOrCredentialBearingSourcesAreRejectedWhileSafeSourcesRemainUsable() async throws {
        let fixture = PreviewTicketFixture()
        defer { fixture.session.invalidateAndCancel() }
        let expiry = ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))
        for url in ["http://media.example/preview", "file:///tmp/private.mp4", "https://user:password@media.example/preview"] {
            let request = Task { try await fixture.api.previewURL("abcdefghijk") }
            try await fixture.nextRequest().respond(url: url, expiry: expiry)
            do { _ = try await request.value; XCTFail("Unsafe preview source must be rejected: \(url)") }
            catch { XCTAssertTrue(error is APIError) }
        }
        for url in ["https://media.example/preview?signature=test", "http://127.0.0.1:8000/preview?signature=test"] {
            let request = Task { try await fixture.api.previewURL("abcdefghijk") }
            try await fixture.nextRequest().respond(url: url, expiry: expiry)
            let received = try await request.value
            XCTAssertEqual(received.absoluteString, url)
        }
    }
}

@MainActor private final class PreviewTicketFixture {
    let id = UUID().uuidString
    let session: URLSession
    lazy var api = APIClient(settings: SettingsStore(), account: GoogleAccount(), session: session,
                            credential: { [unowned self] in id })
    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PreviewTicketProtocol.self]
        session = URLSession(configuration: configuration)
    }
    func nextRequest() async throws -> PreviewTicketProtocol {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let request = await PreviewTicketProtocol.requests.take(id: id) { return request }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }
}

private actor PreviewTicketRequests {
    private var pending: [PreviewTicketProtocol] = []
    func append(_ request: PreviewTicketProtocol) { pending.append(request) }
    func take(id: String) -> PreviewTicketProtocol? {
        guard let index = pending.firstIndex(where: { $0.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(id)" }) else { return nil }
        return pending.remove(at: index)
    }
}

private final class PreviewTicketProtocol: URLProtocol, @unchecked Sendable {
    static let requests = PreviewTicketRequests()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Task { await Self.requests.append(self) } }
    override func stopLoading() { }
    func respond(url: String, expiry: String) throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]))
        let body = try JSONSerialization.data(withJSONObject: ["url": url, "expires_at": expiry])
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
