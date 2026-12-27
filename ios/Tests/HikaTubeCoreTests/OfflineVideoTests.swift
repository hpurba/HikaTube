import XCTest
@testable import HikaTubeCore

final class OfflineVideoTests: XCTestCase {
    private let origin = "https://hikatube.example"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func item(start: Date? = nil, finish: Date? = nil, deadline: Date? = nil, status: String = "ready") throws -> QueueItem {
        var json: [String: Any] = ["id": "queue/../identity", "video_id": "real-video", "title": "A saved video", "channel": "Channel",
                                 "status": status, "progress": 1, "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z",
                                 "thumbnail_url": "https://private.example/thumb?secret=thumbnail", "source_url": "https://private.example/source?token=source"]
        let iso = ISO8601DateFormatter()
        if let start { json["first_started_at"] = iso.string(from: start) }
        if let finish { json["finished_at"] = iso.string(from: finish) }
        if let deadline { json["delete_after"] = iso.string(from: deadline) }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(QueueItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testUnplayedCopiesHaveNoInventedExpiryAndFilenameIsUUIDOnly() throws {
        let entry = try OfflineVideo(origin: origin, item: item(), savedAt: now)
        XCTAssertNil(entry.removalDate)
        XCTAssertFalse(entry.isExpired(at: now.addingTimeInterval(365 * 86_400)))
        XCTAssertEqual(entry.fileName, entry.id.uuidString.lowercased() + ".mp4")
        XCTAssertFalse(entry.fileName.contains("/"))
        XCTAssertTrue(entry.fileName.hasSuffix(".mp4"))
    }
    func testFirstPlayAndNaturalFinishUseEarliestDeadlineWithoutReplayExtension() throws {
        var entry = try OfflineVideo(origin: origin, item: item(), savedAt: now)
        entry.record(.started, at: now)
        let fortyEightHours = now.addingTimeInterval(48 * 3_600)
        XCTAssertEqual(entry.removalDate, fortyEightHours)
        entry.record(.started, at: now.addingTimeInterval(100))
        XCTAssertEqual(entry.removalDate, fortyEightHours)
        let finish = now.addingTimeInterval(30)
        entry.record(.finished, at: finish)
        XCTAssertEqual(entry.removalDate, finish.addingTimeInterval(3_600))
        entry.record(.finished, at: finish.addingTimeInterval(500))
        XCTAssertEqual(entry.removalDate, finish.addingTimeInterval(3_600))
        XCTAssertFalse(entry.isExpired(at: finish.addingTimeInterval(3_599)))
        XCTAssertTrue(entry.isExpired(at: finish.addingTimeInterval(3_600)))
    }
    func testSavingAndRefreshingCannotResetKnownMacClocksOrDeadline() throws {
        let started = now.addingTimeInterval(-47 * 3_600)
        let serverDeadline = now.addingTimeInterval(1_800)
        var entry = try OfflineVideo(origin: origin, item: item(start: started, deadline: serverDeadline), savedAt: now)
        XCTAssertEqual(entry.firstStartedAt, started)
        XCTAssertEqual(entry.removalDate, serverDeadline)
        entry.reconcile(try item(start: now, deadline: now.addingTimeInterval(99_999)))
        XCTAssertEqual(entry.firstStartedAt, started)
        XCTAssertEqual(entry.removalDate, serverDeadline)
        let earlier = now.addingTimeInterval(60)
        entry.reconcile(try item(deadline: earlier))
        XCTAssertEqual(entry.removalDate, earlier)
        let restored = try JSONDecoder().decode(OfflineVideo.self, from: JSONEncoder().encode(entry))
        XCTAssertEqual(restored.removalDate, earlier)
    }
    func testLateFinishCannotExtendFirstPlaybackLimit() throws {
        var entry = try OfflineVideo(origin: origin, item: item(start: now), savedAt: now)
        entry.record(.finished, at: now.addingTimeInterval(47.5 * 3_600))
        XCTAssertEqual(entry.removalDate, now.addingTimeInterval(48 * 3_600))
    }
    func testManifestRoundTripKeepsOriginIdentityAndOmitSourceAndStreamSecrets() throws {
        var entry = try OfflineVideo(origin: origin + "/", item: item(), overview: "Saved overview", savedAt: now)
        entry.byteCount = 1234
        let data = try JSONEncoder().encode(OfflineManifest(videos: [entry]))
        let text = String(decoding: data, as: UTF8.self)
        for forbidden in ["thumbnail", "source_url", "sourceUrl", "signed", "bearer", "refreshToken", "secret=", "token="] {
            XCTAssertFalse(text.contains(forbidden), forbidden)
        }
        let restored = try JSONDecoder().decode(OfflineManifest.self, from: data)
        try restored.validate()
        XCTAssertEqual(restored.videos, [entry])
        XCTAssertEqual(restored.videos.first?.origin, origin)
        XCTAssertEqual(restored.videos.first?.queueItem.id, entry.queueID)
        XCTAssertEqual(restored.videos.first?.queueItem.overview, "Saved overview")
    }
    func testManifestRejectsDuplicatesAndUnsafeOriginsAndUnpreparedMedia() throws {
        let entry = try OfflineVideo(origin: origin, item: item(), savedAt: now)
        XCTAssertThrowsError(try OfflineManifest(videos: [entry, entry]).validate())
        let otherIDSameQueue = try OfflineVideo(origin: origin, item: item(), savedAt: now)
        XCTAssertThrowsError(try OfflineManifest(videos: [entry, otherIDSameQueue]).validate())
        XCTAssertThrowsError(try OfflineVideo(origin: origin + "?token=secret", item: item(), savedAt: now))
        XCTAssertThrowsError(try OfflineVideo(origin: "https://user:secret@hikatube.example", item: item(), savedAt: now))
        XCTAssertThrowsError(try OfflineVideo(origin: origin, item: item(status: "downloading"), savedAt: now))
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        payload["origin"] = "https://user:secret@hikatube.example"
        let tampered = try JSONDecoder().decode(OfflineVideo.self, from: JSONSerialization.data(withJSONObject: payload))
        XCTAssertThrowsError(try tampered.validate())
    }
    func testSameQueueIDOnAnotherBackendHasIndependentIdentity() throws {
        let a = try OfflineVideo(origin: origin, item: item(), savedAt: now)
        let b = try OfflineVideo(origin: "https://other.example", item: item(), savedAt: now)
        XCTAssertNotEqual(a.key, b.key)
        XCTAssertNotEqual(a.fileName, b.fileName)
        try OfflineManifest(videos: [a, b]).validate()
    }
}
