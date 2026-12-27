import XCTest
import Foundation
import HikaTubeCore
@testable import HikaTube

final class ChannelCoordinatorTests: XCTestCase {
    @MainActor
    func testMetadataOrSubscriptionFailureDoesNotHideUsableVideosOrWrite() async throws {
        let source = ChannelMockSource()
        source.metadata = { throw APIError(message: "Metadata unavailable", statusCode: 503) }
        source.subscription = { throw APIError(message: "Sign-in expired", statusCode: 401) }
        let coordinator = ChannelCoordinator(channelID: ChannelFixture.id)
        await coordinator.load(using: source)
        XCTAssertNil(coordinator.channel)
        XCTAssertEqual(coordinator.pages.items.map(\.id), ["first"])
        XCTAssertNotNil(coordinator.error)
        XCTAssertNotNil(coordinator.subscriptionError)
        XCTAssertNil(coordinator.subscribed)
        XCTAssertEqual(source.mutations, [])
    }

    @MainActor
    func testPageFromPreviousSortCannotAppendToNewOrder() async throws {
        let source = ChannelMockSource()
        let coordinator = ChannelCoordinator(channelID: ChannelFixture.id)
        await coordinator.load(using: source)
        let oldPage = ChannelGate<ItemList<Video>>()
        source.videos = { order, token in
            if token != nil { return try await oldPage.wait() }
            return try ChannelFixture.page([order], next: nil)
        }
        let pending = Task { await coordinator.loadMore(using: source) }
        try await waitUntil { oldPage.isWaiting }
        await coordinator.setOrder("popular", using: source)
        oldPage.resolve(try ChannelFixture.page(["old-page"], next: nil))
        await pending.value
        XCTAssertEqual(coordinator.order, "popular")
        XCTAssertEqual(coordinator.pages.items.map(\.id), ["popular"])
        XCTAssertFalse(coordinator.isLoadingMore)
    }

    @MainActor
    func testLateResponsesFromPreviousAccountCannotReplaceNewAccountState() async throws {
        let source = ChannelMockSource()
        let metadata = ChannelGate<Channel>()
        let videos = ChannelGate<ItemList<Video>>()
        let subscription = ChannelGate<ChannelSubscription>()
        source.metadata = { try await metadata.wait() }
        source.videos = { _, _ in try await videos.wait() }
        source.subscription = { try await subscription.wait() }
        let coordinator = ChannelCoordinator(channelID: ChannelFixture.id)
        let oldLoad = Task { await coordinator.load(using: source) }
        try await waitUntil { metadata.isWaiting && videos.isWaiting && subscription.isWaiting }

        source.scopeKey = "new-account-and-backend"
        source.metadata = { try ChannelFixture.channel("New account") }
        source.videos = { _, _ in try ChannelFixture.page(["new-video"], next: nil) }
        source.subscription = { try ChannelFixture.subscription(false) }
        await coordinator.load(using: source)
        metadata.resolve(try ChannelFixture.channel("Old account"))
        videos.resolve(try ChannelFixture.page(["old-video"], next: "old-token"))
        subscription.resolve(try ChannelFixture.subscription(true))
        await oldLoad.value
        XCTAssertEqual(coordinator.channel?.title, "New account")
        XCTAssertEqual(coordinator.pages.items.map(\.id), ["new-video"])
        XCTAssertEqual(coordinator.subscribed, false)
        XCTAssertNil(coordinator.pages.nextPageToken)
    }

    @MainActor
    func testStatusReadStartedBeforeMutationCannotUndoConfirmedSubscription() async throws {
        let source = ChannelMockSource()
        let coordinator = ChannelCoordinator(channelID: ChannelFixture.id)
        await coordinator.load(using: source)
        let staleStatus = ChannelGate<ChannelSubscription>()
        source.subscription = { try await staleStatus.wait() }
        let read = Task { await coordinator.refreshSubscription(using: source) }
        try await waitUntil { staleStatus.isWaiting }
        await coordinator.toggleSubscription(using: source)
        XCTAssertEqual(coordinator.subscribed, true)
        staleStatus.resolve(try ChannelFixture.subscription(false))
        await read.value
        XCTAssertEqual(coordinator.subscribed, true)
        XCTAssertEqual(source.mutations, [true])
    }

    @MainActor
    func testUnknownStatusOnlyReadsAndRepeatedTapDoesNotDuplicateMutation() async throws {
        let source = ChannelMockSource()
        let coordinator = ChannelCoordinator(channelID: ChannelFixture.id)
        await coordinator.toggleSubscription(using: source)
        XCTAssertEqual(coordinator.subscribed, false)
        XCTAssertEqual(source.mutations, [])
        let write = ChannelGate<ChannelSubscription>()
        source.mutation = { _ in try await write.wait() }
        let first = Task { await coordinator.toggleSubscription(using: source) }
        try await waitUntil { write.isWaiting }
        await coordinator.toggleSubscription(using: source)
        XCTAssertEqual(source.mutations, [true])
        XCTAssertEqual(coordinator.subscribed, false, "Do not claim subscription success before the server responds.")
        write.resolve(try ChannelFixture.subscription(true))
        await first.value
        XCTAssertTrue(coordinator.subscribed == true)
        XCTAssertFalse(coordinator.isUpdatingSubscription)
    }

    @MainActor
    func testMutationResponseForPreviousAccountCannotChangeNewAccountState() async throws {
        let source = ChannelMockSource()
        let coordinator = ChannelCoordinator(channelID: ChannelFixture.id)
        await coordinator.load(using: source)
        let oldWrite = ChannelGate<ChannelSubscription>()
        source.mutation = { _ in try await oldWrite.wait() }
        let pending = Task { await coordinator.toggleSubscription(using: source) }
        try await waitUntil { oldWrite.isWaiting }
        source.scopeKey = "new-account"
        await coordinator.load(using: source)
        oldWrite.resolve(try ChannelFixture.subscription(true))
        await pending.value
        XCTAssertEqual(coordinator.subscribed, false)
        XCTAssertFalse(coordinator.isUpdatingSubscription)
    }

    @MainActor
    func testDuplicateVideosAndRepeatedPageTokensCannotLoop() async throws {
        let source = ChannelMockSource()
        let coordinator = ChannelCoordinator(channelID: ChannelFixture.id)
        await coordinator.load(using: source)
        source.videos = { _, _ in try ChannelFixture.page(["first", "second", "second"], next: "next") }
        await coordinator.loadMore(using: source)
        let requests = source.videoRequests
        await coordinator.loadMore(using: source)
        XCTAssertEqual(coordinator.pages.items.map(\.id), ["first", "second"])
        XCTAssertTrue(coordinator.pages.repeatedTokenDetected)
        XCTAssertNil(coordinator.pages.nextPageToken)
        XCTAssertEqual(source.videoRequests, requests)
    }

    @MainActor
    func testFailedRefreshPreservesContentAndSignedOutBrowsingNeverLoadsSubscription() async throws {
        let source = ChannelMockSource()
        source.isSignedIn = false
        let coordinator = ChannelCoordinator(channelID: ChannelFixture.id)
        await coordinator.load(using: source)
        source.metadata = { throw URLError(.notConnectedToInternet) }
        source.videos = { _, _ in throw URLError(.notConnectedToInternet) }
        await coordinator.load(using: source)
        await coordinator.toggleSubscription(using: source)
        XCTAssertNotNil(coordinator.channel)
        XCTAssertEqual(coordinator.pages.items.map(\.id), ["first"])
        XCTAssertNotNil(coordinator.error)
        XCTAssertEqual(source.subscriptionRequests, 0)
        XCTAssertEqual(source.mutations, [])
    }

    @MainActor
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !predicate() && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(predicate(), "Timed out waiting for controlled channel request.")
        if !predicate() { throw URLError(.timedOut) }
    }
}

@MainActor private final class ChannelGate<Value> {
    private var continuation: CheckedContinuation<Value, Error>?
    var isWaiting: Bool { continuation != nil }
    func wait() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func resolve(_ value: Value) {
        let pending = continuation
        continuation = nil
        pending?.resume(returning: value)
    }
}

@MainActor private final class ChannelMockSource: ChannelDataSource {
    var scopeKey = "original-account-and-backend"
    var isSignedIn = true
    var metadata: () async throws -> Channel = { try ChannelFixture.channel("Test channel") }
    var videos: (String, String?) async throws -> ItemList<Video> = { _, _ in
        try ChannelFixture.page(["first"], next: "next")
    }
    var subscription: () async throws -> ChannelSubscription = { try ChannelFixture.subscription(false) }
    var mutation: (Bool) async throws -> ChannelSubscription = { try ChannelFixture.subscription($0) }
    var mutations: [Bool] = []
    var videoRequests = 0
    var subscriptionRequests = 0
    func channel(_ id: String) async throws -> Channel { try await metadata() }
    func channelVideos(_ id: String, order: String, pageToken: String?) async throws -> ItemList<Video> {
        videoRequests += 1
        return try await videos(order, pageToken)
    }
    func channelSubscription(_ id: String) async throws -> ChannelSubscription {
        subscriptionRequests += 1
        return try await subscription()
    }
    func setChannelSubscription(_ id: String, subscribed: Bool) async throws -> ChannelSubscription {
        mutations.append(subscribed)
        return try await mutation(subscribed)
    }
}

private enum ChannelFixture {
    static let id = "UC" + String(repeating: "a", count: 22)
    static func channel(_ title: String) throws -> Channel {
        try decode(["id": id, "title": title])
    }
    static func subscription(_ subscribed: Bool) throws -> ChannelSubscription {
        try decode(["channel_id": id, "subscribed": subscribed])
    }
    static func page(_ ids: [String], next: String?) throws -> ItemList<Video> {
        var body: [String: Any] = ["items": ids.map { ["id": $0, "title": $0, "channel": "Test channel"] }]
        if let next { body["next_page_token"] = next }
        return try decode(body)
    }
    private static func decode<T: Decodable>(_ body: [String: Any]) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: JSONSerialization.data(withJSONObject: body))
    }
}
