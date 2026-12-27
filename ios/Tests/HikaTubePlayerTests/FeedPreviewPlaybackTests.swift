import XCTest
import AVFoundation
import HikaTubeCore
@testable import HikaTube

final class FeedPreviewPlaybackTests: XCTestCase {
    @MainActor
    func testScrollingDuringDwellOnlyResolvesTheSettledCardOnceAndPlaysSilently() async throws {
        let url = try fixtureURL()
        let preview = FeedPreviewPlayback(monitorsNetwork: false, previewDelay: .milliseconds(30), playbackAllowed: { true })
        defer { preview.stop() }
        let owner = UUID(), revision = UUID()
        var requested: [String] = []
        let resolve: (String) async throws -> URL = { requested.append($0); return url }
        preview.select("old-card", owner: owner, revision: revision, resolve: resolve)
        preview.select("visible-card", owner: owner, revision: revision, resolve: resolve)
        preview.select("visible-card", owner: owner, revision: revision, resolve: resolve)
        try await waitUntil { preview.player.currentTime().seconds > 0.2 }
        XCTAssertEqual(requested, ["visible-card"])
        XCTAssertEqual(preview.activeVideoID, "visible-card")
        XCTAssertTrue(preview.player.isMuted)
        XCTAssertEqual(preview.player.volume, 0)
        XCTAssertFalse(preview.player.allowsExternalPlayback)
        XCTAssertFalse(preview.player.preventsDisplaySleepDuringVideoPlayback)
    }

    @MainActor
    func testLateResolutionOfPreviousCardCannotReplaceCurrentPlayerItem() async throws {
        let url = try fixtureURL()
        let preview = FeedPreviewPlayback(monitorsNetwork: false, previewDelay: .zero, playbackAllowed: { true })
        defer { preview.stop() }
        let gate = PreviewURLGate()
        let owner = UUID(), revision = UUID()
        preview.select("old", owner: owner, revision: revision) { _ in await gate.wait() }
        try await waitUntil { gate.isWaiting }
        preview.select("current", owner: owner, revision: revision) { _ in url }
        try await waitUntil { preview.activeVideoID == "current" }
        let item = try XCTUnwrap(preview.player.currentItem)
        gate.resolve(url)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(preview.activeVideoID, "current")
        XCTAssertTrue(preview.player.currentItem === item)
    }

    @MainActor
    func testLeavingFeedCancelsPendingResolutionAndReleasesPlayingMedia() async throws {
        let url = try fixtureURL()
        let preview = FeedPreviewPlayback(monitorsNetwork: false, previewDelay: .zero, playbackAllowed: { true })
        defer { preview.stop() }
        let owner = UUID(), revision = UUID()
        let gate = PreviewURLGate()
        preview.select("pending", owner: owner, revision: revision) { _ in await gate.wait() }
        try await waitUntil { gate.isWaiting }
        preview.stop(owner: owner)
        gate.resolve(url)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(preview.activeVideoID)
        XCTAssertNil(preview.ownerID)
        XCTAssertNil(preview.player.currentItem)
        preview.select("playing", owner: owner, revision: revision) { _ in url }
        try await waitUntil { preview.activeVideoID == "playing" }
        preview.stop(owner: owner)
        XCTAssertNil(preview.player.currentItem)
        XCTAssertEqual(preview.player.rate, 0)
    }

    @MainActor
    func testPreviousFeedOwnerCannotStopNewFeedAndBackendRevisionReplacesSelection() async throws {
        let url = try fixtureURL()
        let preview = FeedPreviewPlayback(monitorsNetwork: false, previewDelay: .zero, playbackAllowed: { true })
        defer { preview.stop() }
        let oldOwner = UUID(), currentOwner = UUID(), revision = UUID()
        var requests = 0
        let resolve: (String) async throws -> URL = { _ in requests += 1; return url }
        preview.select("video", owner: oldOwner, revision: revision, resolve: resolve)
        try await waitUntil { preview.activeVideoID != nil }
        preview.select("video", owner: currentOwner, revision: revision, resolve: resolve)
        try await waitUntil { preview.activeVideoID != nil && preview.ownerID == currentOwner }
        let currentItem = try XCTUnwrap(preview.player.currentItem)
        preview.stop(owner: oldOwner)
        XCTAssertTrue(preview.player.currentItem === currentItem)
        preview.select("video", owner: currentOwner, revision: UUID(), resolve: resolve)
        try await waitUntil { preview.activeVideoID != nil }
        XCTAssertEqual(requests, 3)
        XCTAssertFalse(preview.player.currentItem === currentItem)
    }

    @MainActor
    func testSheetSuspensionStaysQuietThroughGeometryUpdatesUntilAllSheetsDismiss() async throws {
        let url = try fixtureURL()
        let preview = FeedPreviewPlayback(monitorsNetwork: false, previewDelay: .zero, playbackAllowed: { true })
        defer { preview.stop() }
        let owner = UUID(), revision = UUID(), firstSheet = UUID(), secondSheet = UUID()
        var requests = 0
        let resolve: (String) async throws -> URL = { _ in requests += 1; return url }
        preview.select("video", owner: owner, revision: revision, resolve: resolve)
        try await waitUntil { preview.activeVideoID != nil }
        preview.setSuspended(true, for: firstSheet)
        preview.setSuspended(true, for: secondSheet)
        preview.select("video", owner: owner, revision: revision, resolve: resolve)
        XCTAssertNil(preview.player.currentItem)
        preview.setSuspended(false, for: firstSheet)
        preview.select("video", owner: owner, revision: revision, resolve: resolve)
        XCTAssertNil(preview.activeVideoID)
        XCTAssertEqual(requests, 1)
        preview.setSuspended(false, for: secondSheet)
        preview.select("video", owner: owner, revision: revision, resolve: resolve)
        try await waitUntil { preview.activeVideoID != nil }
        XCTAssertEqual(requests, 2)
    }

    @MainActor
    func testNetworkOrAccessibilityPolicyChangingDuringDwellPreventsResolution() async throws {
        let url = try fixtureURL()
        var allowed = true
        let preview = FeedPreviewPlayback(monitorsNetwork: false, previewDelay: .milliseconds(20), playbackAllowed: { allowed })
        defer { preview.stop() }
        let owner = UUID(), revision = UUID()
        var requests = 0
        let resolve: (String) async throws -> URL = { _ in requests += 1; return url }
        preview.select("video", owner: owner, revision: revision, resolve: resolve)
        allowed = false
        try await waitUntil { preview.ownerID == nil }
        XCTAssertEqual(requests, 0)
        XCTAssertNil(preview.player.currentItem)
        allowed = true
        preview.select("video", owner: owner, revision: revision, resolve: resolve)
        try await waitUntil { preview.activeVideoID != nil }
        allowed = false
        preview.select("video", owner: owner, revision: revision, resolve: resolve)
        XCTAssertNil(preview.player.currentItem)
        XCTAssertEqual(requests, 1)
    }

    private func fixtureURL() throws -> URL {
        let bundle = Bundle(for: FeedPreviewPlaybackTests.self)
        return try XCTUnwrap(bundle.url(forResource: "generated-offline-video", withExtension: "mp4", subdirectory: "Fixtures")
            ?? bundle.url(forResource: "generated-offline-video", withExtension: "mp4"))
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 15, _ predicate: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !predicate() && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate(), "Timed out waiting for controlled preview playback.")
        if !predicate() { throw URLError(.timedOut) }
    }
}

@MainActor private final class PreviewURLGate {
    private var continuation: CheckedContinuation<URL, Never>?
    var isWaiting: Bool { continuation != nil }
    func wait() async -> URL { await withCheckedContinuation { continuation = $0 } }
    func resolve(_ url: URL) {
        continuation?.resume(returning: url)
        continuation = nil
    }
}
