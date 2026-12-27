import XCTest
import UIKit
import Combine
import HikaTubeCore
@testable import HikaTube

final class OfflineThumbnailTests: XCTestCase {
    @MainActor
    func testExistingDownloadRecoversLocalPosterPersistsAcrossRelaunchAndExpiresWithVideo() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let entry = fixture.entries[0]
        let manifest = try Data(contentsOf: fixture.root.appendingPathComponent("manifest.json"))
        let media = try Data(contentsOf: fixture.root.appendingPathComponent(entry.fileName))
        let library = OfflineLibrary(rootURL: fixture.root)
        var publications = 0
        let observation = library.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }

        let generated = await library.thumbnailData(for: entry)
        let data = try XCTUnwrap(generated, "An older manifest with only its MP4 must recover without any remote request.")
        let image = try XCTUnwrap(UIImage(data: data)?.cgImage)
        XCTAssertGreaterThan(image.width, 0)
        XCTAssertGreaterThan(image.height, 0)
        XCTAssertLessThanOrEqual(image.width, 480)
        XCTAssertLessThanOrEqual(image.height, 270)
        let poster = posterURL(entry, root: fixture.root)
        XCTAssertEqual(try Data(contentsOf: poster), data)
        XCTAssertTrue(try poster.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(entry.fileName)), media)
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("manifest.json")), manifest)
        XCTAssertEqual(publications, 0, "Poster completion must not invalidate global menus or playback.")
        XCTAssertTrue(library.transfers.isEmpty)

        let probe = ThumbnailProbe(data: data)
        let reopened = OfflineLibrary(rootURL: fixture.root, thumbnailGenerator: { url in try await probe.generate(url) })
        let cached = await reopened.thumbnailData(for: entry)
        XCTAssertEqual(cached, data)
        let calls = await probe.count
        XCTAssertEqual(calls, 0, "A valid persisted poster must avoid a second decode after relaunch.")
        let started = Date()
        reopened.record(queueID: entry.queueID, event: .started, origin: entry.origin, at: started)
        XCTAssertTrue(FileManager.default.fileExists(atPath: poster.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(entry.fileName).path))
        reopened.purgeExpired(at: started.addingTimeInterval(48 * 3_600 + 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: poster.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(entry.fileName).path))
        XCTAssertTrue(reopened.availableEntries.isEmpty)
    }

    @MainActor
    func testConcurrentRequestsCoalesceAndSerializeAndDeletedCopyCannotRecreatePoster() async throws {
        let fixture = try makeFixture(origins: ["https://first.example", "https://second.example"])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let first = fixture.entries[0], second = fixture.entries[1]
        let data = try posterData()
        let gate = ThumbnailGate()
        defer { Task { await gate.releaseAll(with: data) } }
        let library = OfflineLibrary(rootURL: fixture.root, thumbnailGenerator: { url in try await gate.generate(url) })
        let firstRequest = Task { await library.thumbnailData(for: first) }
        try await waitUntil { await gate.count == 1 }
        let duplicate = Task { await library.thumbnailData(for: first) }
        let secondRequest = Task { await library.thumbnailData(for: second) }
        for _ in 0..<5 { await Task.yield() }
        let beforeRelease = await gate.count
        XCTAssertEqual(beforeRelease, 1, "A second row waits for the current local decode; duplicate row requests coalesce.")
        try library.remove(first)
        // Simulate a decoder that finishes despite cancellation. Its result must
        // not recreate an image after deletion or affect the other Mac's copy.
        await gate.releaseAll(with: data)
        let firstResult = await firstRequest.value
        let duplicateResult = await duplicate.value
        let secondResult = await secondRequest.value
        XCTAssertNil(firstResult)
        XCTAssertNil(duplicateResult)
        XCTAssertEqual(secondResult, data)
        let afterRelease = await gate.count
        XCTAssertEqual(afterRelease, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: posterURL(first, root: fixture.root).path))
        XCTAssertEqual(try Data(contentsOf: posterURL(second, root: fixture.root)), data)
        XCTAssertNotNil(library.entry(origin: second.origin, queueID: second.queueID))
        XCTAssertNil(library.entry(origin: first.origin, queueID: first.queueID))
    }

    @MainActor
    func testCorruptPosterAndDecodeFailureRemainRetryableWithoutDisablingSavedMedia() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let entry = fixture.entries[0]
        let destination = posterURL(entry, root: fixture.root)
        try Data("not an image".utf8).write(to: destination)
        let orphan = fixture.root.appendingPathComponent(UUID().uuidString + ".thumbnail.jpg")
        try posterData().write(to: orphan)
        let data = try posterData()
        let probe = ThumbnailProbe(data: data, failFirst: true)
        let library = OfflineLibrary(rootURL: fixture.root, thumbnailGenerator: { url in try await probe.generate(url) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        let failed = await library.thumbnailData(for: entry)
        XCTAssertNil(failed)
        XCTAssertNotNil(library.entry(id: entry.id))
        XCTAssertNoThrow(try library.fileURL(for: entry))
        XCTAssertNil(library.storageError)
        let retried = await library.thumbnailData(for: entry)
        XCTAssertEqual(retried, data)
        XCTAssertEqual(try Data(contentsOf: destination), data)
        let calls = await probe.count
        XCTAssertEqual(calls, 2)
    }

    private func makeFixture(origins: [String] = ["https://original.example"]) throws -> (root: URL, entries: [OfflineVideo]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OfflineThumbnailTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bundle = Bundle(for: OfflineThumbnailTests.self)
        let video = bundle.url(forResource: "generated-offline-video", withExtension: "mp4", subdirectory: "Fixtures")
            ?? bundle.url(forResource: "generated-offline-video", withExtension: "mp4")
        let bytes = try Data(contentsOf: XCTUnwrap(video))
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let item = try decoder.decode(QueueItem.self, from: Data(#"{"id":"same-queue-id","video_id":"local_file","title":"Saved video","status":"ready","progress":1,"created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z"}"#.utf8))
        let entries = try origins.map { origin in
            var entry = try OfflineVideo(origin: origin, item: item)
            entry.byteCount = Int64(bytes.count)
            try bytes.write(to: root.appendingPathComponent(entry.fileName))
            return entry
        }
        try JSONEncoder().encode(OfflineManifest(videos: entries)).write(to: root.appendingPathComponent("manifest.json"))
        return (root, entries)
    }

    private func posterURL(_ entry: OfflineVideo, root: URL) -> URL {
        root.appendingPathComponent(entry.id.uuidString + ".thumbnail.jpg")
    }

    @MainActor private func posterData() throws -> Data {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 90)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
        }
        return try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !(await condition()) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor ThumbnailProbe {
    let data: Data
    let failFirst: Bool
    private(set) var count = 0
    init(data: Data, failFirst: Bool = false) { self.data = data; self.failFirst = failFirst }
    func generate(_ url: URL) throws -> Data {
        count += 1
        if failFirst && count == 1 { throw URLError(.cannotDecodeContentData) }
        return data
    }
}

private actor ThumbnailGate {
    private(set) var count = 0
    private var continuations: [CheckedContinuation<Data, Error>] = []
    private var released: Data?
    func generate(_ url: URL) async throws -> Data {
        count += 1
        if let released { return released }
        return try await withCheckedThrowingContinuation { continuations.append($0) }
    }
    func releaseAll(with data: Data) {
        released = data
        let pending = continuations
        continuations.removeAll()
        for continuation in pending { continuation.resume(returning: data) }
    }
}
