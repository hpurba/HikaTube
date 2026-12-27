import XCTest
@testable import HikaTubeCore

final class HikaTubeCoreTests: XCTestCase {
    func testPlaybackSpeedsCoverExactRequestedRange() {
        XCTAssertEqual(PlaybackOptions.speeds.count, 19)
        XCTAssertEqual(PlaybackOptions.speeds.first, 0.5)
        XCTAssertEqual(PlaybackOptions.speeds.last, 5)
        XCTAssertEqual(PlaybackOptions.speeds, stride(from: 0.5, through: 5.0, by: 0.25).map { $0 })
    }

    func testSeeksNeverEscapeMediaOrPropagateNonFiniteValues() {
        XCTAssertEqual(PlaybackOptions.clampedSeek(-15, duration: 120), 0)
        XCTAssertEqual(PlaybackOptions.clampedSeek(135, duration: 120), 120)
        XCTAssertEqual(PlaybackOptions.clampedSeek(37, duration: 120), 37)
        XCTAssertEqual(PlaybackOptions.clampedSeek(.nan, duration: 120), 0)
        XCTAssertEqual(PlaybackOptions.clampedSeek(15, duration: .infinity), 0)
    }

    func testBackendAcceptsOnlyCleanHTTPOrigins() throws {
        XCTAssertEqual(try URLValidation.backend(" https://mini.example.com:8443/ ").host, "mini.example.com")
        for input in ["file:///tmp", "ftp://mini.local", "https://user:password@mini.local", "https://mini.local/api", "https://mini.local?token=secret", "https://mini.local#secret", "not a URL"] {
            XCTAssertThrowsError(try URLValidation.backend(input), input)
        }
    }

    func testHTTPBackendRestrictedToPrivateNetwork() throws {
        for host in ["127.0.0.1", "localhost", "mini.local", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.20", "[::1]", "[fd00::1]"] {
            XCTAssertNoThrow(try URLValidation.backend("http://\(host):8765"), host)
        }
        for host in ["example.com", "mini.local.example.com", "8.8.8.8", "172.15.0.1", "172.32.0.1", "192.169.1.1", "10.0.0.999", "0172.16.0.1", "192.168.001.001", "2130706433"] {
            XCTAssertThrowsError(try URLValidation.backend("http://\(host):8765"), host)
        }
    }

    func testDeviceSetupMigratesOnlyLoopbackAndNeverOverridesCustomOrigins() {
        let configured = "https://mini.example.ts.net/"
        XCTAssertEqual(BackendConnection.initialServer(saved: nil, configured: configured, simulator: false), "https://mini.example.ts.net")
        for saved in ["http://127.0.0.1:8765", "https://127.0.0.1:8765", "https://localhost:8765", "http://[::1]:8765"] {
            XCTAssertEqual(BackendConnection.initialServer(saved: saved, configured: configured, simulator: false), "https://mini.example.ts.net")
            XCTAssertEqual(BackendConnection.initialServer(saved: saved, configured: configured, simulator: true), saved)
        }
        for saved in ["https://other.example.ts.net", "http://mini.local:8765", "http://192.168.1.42:8765"] {
            XCTAssertEqual(BackendConnection.initialServer(saved: saved, configured: configured, simulator: false), saved)
        }
        XCTAssertEqual(BackendConnection.initialServer(saved: nil, configured: "$(HIKATUBE_DEFAULT_BACKEND_URL)", simulator: false), "")
        XCTAssertEqual(BackendConnection.initialServer(saved: nil, configured: nil, simulator: true), "http://127.0.0.1:8765")
        XCTAssertEqual(BackendConnection.initialServer(saved: nil, configured: "http://127.0.0.1:8765", simulator: false), "")
    }

    func testDeviceLoopbackIsRejectedBeforeNetworkingAndPrivateOriginsRemainValid() {
        for origin in ["https://127.0.0.1:8765", "http://127.2.3.4:8765", "https://localhost:8765", "https://[::1]:8765"] {
            XCTAssertThrowsError(try BackendConnection.validate(origin, simulator: false)) { error in
                XCTAssertTrue(error.localizedDescription.contains("this iPhone"))
            }
            XCTAssertNoThrow(try BackendConnection.validate(origin, simulator: true))
        }
        XCTAssertNoThrow(try BackendConnection.validate("https://mini.example.ts.net", simulator: false))
        XCTAssertNoThrow(try BackendConnection.validate("http://mini.local:8765", simulator: false))
    }

    func testBackendNetworkFailuresGiveActionableConnectionGuidance() {
        XCTAssertTrue(BackendConnection.networkMessage(for: URLError(.cannotFindHost)).contains("address"))
        XCTAssertTrue(BackendConnection.networkMessage(for: URLError(.cannotConnectToHost)).contains("running"))
        XCTAssertTrue(BackendConnection.networkMessage(for: URLError(.timedOut)).contains("timed out"))
        XCTAssertTrue(BackendConnection.networkMessage(for: URLError(.notConnectedToInternet)).contains("Wi-Fi or mobile data"))
        XCTAssertTrue(BackendConnection.networkMessage(for: URLError(.serverCertificateUntrusted)).contains("certificate"))
    }

    func testMediaURLDoesNotAcceptCredentialsOrInsecureTransport() throws {
        XCTAssertEqual(try URLValidation.media("https://media.example.com/movie.mp4?signature=abc").host, "media.example.com")
        for input in ["http://media.example.com/movie.mp4", "https://user:password@media.example.com/movie.mp4", "file:///movie.mp4", "javascript:alert(1)"] {
            XCTAssertThrowsError(try URLValidation.media(input), input)
        }
    }

    func testQueueContractDecodesPrivateMediaAndBoundsProgress() throws {
        let json = #"{"id":"job-1","video_id":"local_a1b2","title":"A licensed film","thumbnail_url":null,"channel":"Private source","duration_seconds":120.5,"status":"downloading","progress":1.4,"downloaded_bytes":42,"total_bytes":100,"error":null,"created_at":"2026-11-06T00:00:00Z","updated_at":"2026-11-06T00:00:00Z","overview_status":"unavailable","overview":null}"#
        let item = try decode(QueueItem.self, json)
        XCTAssertEqual(item.id, "job-1")
        XCTAssertEqual(item.durationSeconds, 120.5)
        XCTAssertTrue(item.isActive)
        XCTAssertEqual(item.boundedProgress, 1)
    }

    func testPagedCatalogPreservesOpaqueNextPageToken() throws {
        let page = try decode(ItemList<Video>.self, #"{"items":[{"id":"abc","title":"Video","channel":"Channel"}],"next_page_token":"opaque+/token="}"#)
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.nextPageToken, "opaque+/token=")
        let final = try decode(ItemList<Video>.self, #"{"items":[],"next_page_token":null}"#)
        XCTAssertNil(final.nextPageToken)
    }

    func testOptionalVideoMetadataAndWatchURLStaySafe() throws {
        let video = try decode(Video.self, #"{"id":"a&x=unsafe","title":"Real metadata","channel":"A channel"}"#)
        XCTAssertNil(video.durationSeconds)
        let parts = try XCTUnwrap(URLComponents(url: XCTUnwrap(video.watchURL), resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.queryItems?.count, 1)
        XCTAssertEqual(parts.queryItems?.first?.value, "a&x=unsafe")
    }

    func testDurationFormattingSupportsHourLongMedia() {
        XCTAssertEqual(DisplayFormat.duration(5), "0:05")
        XCTAssertEqual(DisplayFormat.duration(3675), "1:01:15")
        XCTAssertEqual(DisplayFormat.duration(.nan), "")
        XCTAssertEqual(DisplayFormat.duration(nil), "")
    }

    func testRetentionStartsOnlyAfterPlaybackAdvancesAndDoesNotResetForReplay() {
        var lifecycle = PlaybackLifecycle()
        XCTAssertNil(lifecycle.observe(position: 0, monotonicTime: 1, rate: 0, playing: false))
        XCTAssertNil(lifecycle.observe(position: 0, monotonicTime: 2, rate: 1, playing: true))
        XCTAssertNil(lifecycle.observe(position: 0, monotonicTime: 3, rate: 1, playing: true))
        XCTAssertFalse(lifecycle.hasStarted, "Opening, buffering, and stationary playback must not start retention")
        XCTAssertEqual(lifecycle.observe(position: 0.25, monotonicTime: 3.25, rate: 1, playing: true), .started)
        lifecycle.timeJumped()
        XCTAssertNil(lifecycle.observe(position: 0, monotonicTime: 4, rate: 1, playing: true))
        XCTAssertNil(lifecycle.observe(position: 0.25, monotonicTime: 4.25, rate: 1, playing: true))
        XCTAssertTrue(lifecycle.hasStarted)
    }

    func testSeeksAndPrematureEndNotificationsCannotFinishAWatch() {
        var lifecycle = PlaybackLifecycle()
        _ = lifecycle.observe(position: 0, monotonicTime: 0, rate: 1, playing: true)
        XCTAssertEqual(lifecycle.observe(position: 0.25, monotonicTime: 0.25, rate: 1, playing: true), .started)
        XCTAssertNil(lifecycle.reachedEnd(position: 0.25, duration: 120))
        lifecycle.timeJumped()
        XCTAssertNil(lifecycle.reachedEnd(position: 120, duration: 120), "Seeking to the end is not a natural finish")
        _ = lifecycle.observe(position: 119, monotonicTime: 1, rate: 1, playing: true)
        _ = lifecycle.observe(position: 119.25, monotonicTime: 1.25, rate: 1, playing: true)
        XCTAssertEqual(lifecycle.reachedEnd(position: 120, duration: 120), .finished)
        XCTAssertNil(lifecycle.reachedEnd(position: 120, duration: 120), "Repeated native notifications are idempotent")
    }

    func testNativeSeekDiscontinuitiesDoNotStartRetentionAndFastPlaybackDoes() {
        var lifecycle = PlaybackLifecycle()
        _ = lifecycle.observe(position: 0, monotonicTime: 0, rate: 1, playing: true)
        XCTAssertNil(lifecycle.observe(position: 119, monotonicTime: 0.25, rate: 1, playing: true))
        XCTAssertFalse(lifecycle.hasStarted)
        lifecycle.timeJumped()
        _ = lifecycle.observe(position: 10, monotonicTime: 1, rate: 5, playing: true)
        XCTAssertEqual(lifecycle.observe(position: 11.25, monotonicTime: 1.25, rate: 5, playing: true), .started)
    }

    func testPendingPlaybackPersistsObservationTimesWithoutCredentialsAndRejectsCredentialOrigins() throws {
        let observedAt = Date(timeIntervalSince1970: 1_794_012_345.25)
        let start = try PendingPlaybackEvent(server: "https://mini.example.com/", queueID: "queue-a", event: .started, occurredAt: observedAt)
        let finish = try PendingPlaybackEvent(server: "https://mini.example.com", queueID: "queue-a", event: .finished, occurredAt: observedAt.addingTimeInterval(100))
        let data = try JSONEncoder().encode([start, finish])
        let restored = try JSONDecoder().decode([PendingPlaybackEvent].self, from: data)
        XCTAssertEqual(restored, [start, finish])
        XCTAssertEqual(restored.first?.server, "https://mini.example.com")
        XCTAssertEqual(restored.first?.occurredAt, observedAt)
        XCTAssertTrue(start.occurredAtISO8601.hasSuffix(".250Z"), "Dropping subsecond precision can falsely precede queue creation")
        XCTAssertEqual(restored.map(\.event), [.started, .finished])
        XCTAssertThrowsError(try PendingPlaybackEvent(server: "https://token:secret@mini.example.com", queueID: "a", event: .started))
        XCTAssertThrowsError(try PendingPlaybackEvent(server: "https://mini.example.com?token=secret", queueID: "a", event: .started))
    }

    func testQueueRemovalDatesRemainBackwardCompatibleAndDecodeBothBackendPrecisions() throws {
        let base = #"{"id":"job-1","title":"Film","status":"ready","progress":1,"created_at":"2026-11-06T00:00:00Z","updated_at":"2026-11-06T00:00:00Z""#
        let old = try decode(QueueItem.self, base + "}")
        XCTAssertNil(old.scheduledRemoval)
        XCTAssertNil(old.firstStartedAt)
        for date in ["2026-11-06T01:00:00Z", "2026-11-06T01:00:00.000000+00:00"] {
            let item = try decode(QueueItem.self, base + ",\"first_started_at\":\"2026-11-06T00:00:00Z\",\"finished_at\":\"2026-11-06T00:10:00Z\",\"delete_after\":\"\(date)\"}")
            XCTAssertNotNil(item.scheduledRemoval)
            XCTAssertNotNil(item.finishedAt)
        }
    }

    func testDownloadSourceContractIsBackwardCompatibleAndSeparatesYouTubeFromDirectSources() throws {
        let base = #"{"app_name":"HikaTube","version":"0.1.0","capabilities":{"youtube_browse":true,"youtube_account":true,"personalized_home_feed":false,"comments":true,"playlists":true,"downloads":true,"youtube_downloads":false,"overviews":true,"transcript_provider":true,"manual_transcripts":true,"airplay":true}}"#
        let legacy = try decode(BackendConfig.self, base)
        XCTAssertNil(legacy.downloadSources)
        XCTAssertNil(legacy.capabilities.directDownloads)
        XCTAssertNil(legacy.capabilities.experimentalHomeFeed)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(base.utf8)) as? [String: Any])
        var capabilities = try XCTUnwrap(object["capabilities"] as? [String: Any])
        capabilities["direct_downloads"] = true
        capabilities["experimental_home_feed"] = true
        object["capabilities"] = capabilities
        object["download_sources"] = ["allowed_hosts": ["media.w3.org"]]
        let direct = try decode(BackendConfig.self, String(decoding: JSONSerialization.data(withJSONObject: object), as: UTF8.self))
        XCTAssertEqual(direct.downloadSources?.allowedHosts, ["media.w3.org"])
        XCTAssertEqual(direct.capabilities.directDownloads, true)
        XCTAssertFalse(direct.capabilities.youtubeDownloads)
        XCTAssertEqual(direct.capabilities.experimentalHomeFeed, true)

        capabilities["direct_downloads"] = false
        capabilities["youtube_downloads"] = true
        object["capabilities"] = capabilities
        object["download_sources"] = ["allowed_hosts": [String]()] as [String: Any]
        let youtube = try decode(BackendConfig.self, String(decoding: JSONSerialization.data(withJSONObject: object), as: UTF8.self))
        XCTAssertEqual(youtube.capabilities.directDownloads, false)
        XCTAssertTrue(youtube.capabilities.youtubeDownloads)
        XCTAssertEqual(youtube.downloadSources?.allowedHosts, [])
    }

    func testPlaylistPagesPreserveVisibleItemsAndDeduplicateOverlappingResults() {
        var pages = PaginatedItems<PaginationFixture>()
        pages.append([.init(id: 1), .init(id: 2)], nextPageToken: "page-2")
        pages.append([.init(id: 2), .init(id: 3)], nextPageToken: "page-3", requestedToken: "page-2")
        XCTAssertEqual(pages.items.map(\.id), [1, 2, 3])
        XCTAssertEqual(pages.nextPageToken, "page-3")
        XCTAssertFalse(pages.repeatedTokenDetected)
    }

    func testPlaylistRepeatedTokenStopsAfterPreservingTheReceivedPage() {
        var pages = PaginatedItems<PaginationFixture>()
        pages.append([.init(id: 1)], nextPageToken: "page-2")
        pages.append([.init(id: 2)], nextPageToken: "page-2", requestedToken: "page-2")
        XCTAssertEqual(pages.items.map(\.id), [1, 2])
        XCTAssertNil(pages.nextPageToken)
        XCTAssertTrue(pages.repeatedTokenDetected)
    }

    func testPlaylistContinuationCyclesCannotLoadForever() {
        var pages = PaginatedItems<PaginationFixture>()
        pages.append([.init(id: 1)], nextPageToken: "page-a")
        pages.append([.init(id: 2)], nextPageToken: "page-b", requestedToken: "page-a")
        pages.append([.init(id: 3)], nextPageToken: "page-a", requestedToken: "page-b")
        XCTAssertEqual(pages.items.map(\.id), [1, 2, 3])
        XCTAssertNil(pages.nextPageToken)
        XCTAssertTrue(pages.repeatedTokenDetected)
    }

    func testEmptyPlaylistPageCanContinueAndNewPlaylistStartsWithCleanTokenHistory() {
        var pages = PaginatedItems<PaginationFixture>()
        let opaque = "opaque+/token="
        pages.append([], nextPageToken: opaque)
        XCTAssertEqual(pages.nextPageToken, opaque)
        pages.append([.init(id: 4)], nextPageToken: nil, requestedToken: opaque)
        XCTAssertEqual(pages.items.map(\.id), [4])
        XCTAssertNil(pages.nextPageToken)
        XCTAssertFalse(pages.repeatedTokenDetected)
        pages = PaginatedItems()
        pages.append([.init(id: 5)], nextPageToken: opaque)
        XCTAssertEqual(pages.items.map(\.id), [5])
        XCTAssertEqual(pages.nextPageToken, opaque)
    }

    private struct PaginationFixture: Identifiable {
        let id: Int
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: Data(json.utf8))
    }
}
