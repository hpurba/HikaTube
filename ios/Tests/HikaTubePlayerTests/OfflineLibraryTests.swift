import XCTest
import AVFoundation
import CoreVideo
import Network
import Combine
import HikaTubeCore
@testable import HikaTube

/// Storage/identity checks use inert file bytes, not playback acceptance fixtures.
final class OfflineLibraryTests: XCTestCase {
    private func queueItem(id: String = "saved", deleteAfter: Date? = nil) throws -> QueueItem {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        var payload: [String: Any] = [
            "id": id, "video_id": "local_file", "title": "Saved test", "status": "ready", "progress": 1,
            "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T00:00:00Z",
        ]
        if let deleteAfter { payload["delete_after"] = ISO8601DateFormatter().string(from: deleteAfter) }
        return try decoder.decode(QueueItem.self, from: JSONSerialization.data(withJSONObject: payload))
    }
    private func fixture() throws -> (URL, OfflineVideo) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var entry = try OfflineVideo(origin: "https://original.example", item: queueItem())
        let inert = Data("inert file storage fixture".utf8)
        entry.byteCount = Int64(inert.count)
        try inert.write(to: root.appendingPathComponent(entry.fileName))
        try JSONEncoder().encode(OfflineManifest(videos: [entry])).write(to: root.appendingPathComponent("manifest.json"))
        return (root, entry)
    }

    @MainActor
    func testCompletedCopySurvivesRelaunchAndIsAvailableWithoutAPIOrCredential() throws {
        let (root, entry) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = OfflineLibrary(rootURL: root)
        XCTAssertNil(library.storageError)
        let saved = try XCTUnwrap(library.entry(origin: entry.origin, queueID: entry.queueID))
        XCTAssertTrue(try library.fileURL(for: saved).isFileURL)
        XCTAssertNil(library.entry(origin: "https://other.example", queueID: entry.queueID))
        let reopened = OfflineLibrary(rootURL: root)
        XCTAssertEqual(reopened.availableEntries, [saved])
        XCTAssertTrue(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @MainActor
    func testUnchangedReconciliationDoesNotPublishAndShorterDeadlineStillPersists() throws {
        let (root, entry) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = OfflineLibrary(rootURL: root)
        var changes = 0
        let observation = library.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        let unchanged = try queueItem()
        for _ in 0..<20 { library.reconcile([unchanged], origin: entry.origin) }
        XCTAssertEqual(changes, 0, "Unchanged retention polls must not redraw every menu.")
        let deadline = Date().addingTimeInterval(300)
        library.reconcile([try queueItem(deleteAfter: deadline)], origin: entry.origin)
        XCTAssertEqual(changes, 1)
        let updated = try XCTUnwrap(library.entry(id: entry.id))
        XCTAssertEqual(updated.removalDate?.timeIntervalSince1970 ?? 0, deadline.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(OfflineLibrary(rootURL: root).entry(id: entry.id), updated)
        library.reconcile([try queueItem(deleteAfter: deadline)], origin: entry.origin)
        XCTAssertEqual(changes, 1)
    }

    @MainActor
    func testObservedExpiryDeletesAndRemainsDeniedAfterRelaunch() throws {
        let (root, entry) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = OfflineLibrary(rootURL: root)
        library.record(queueID: entry.queueID, event: .started, origin: entry.origin, at: Date().addingTimeInterval(-48 * 3_600 - 1))
        XCTAssertThrowsError(try library.fileURL(for: entry))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(entry.fileName).path))
        XCTAssertTrue(OfflineLibrary(rootURL: root).availableEntries.isEmpty)
    }

    @MainActor
    func testCancelledPreparationCannotRestartOrFailANewerAttempt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = OfflineLibrary(rootURL: root)
        let item = try queueItem(); let origin = "https://original.example"
        let first = try XCTUnwrap(library.prepare(item: item, origin: origin, metadata: nil))
        library.cancel(OfflineVideo.key(origin: origin, queueID: item.id))
        let second = try XCTUnwrap(library.prepare(item: item, origin: origin, metadata: nil))
        XCTAssertNotEqual(first, second)
        try library.start(item: item, origin: origin, metadata: nil, overview: nil, url: URL(fileURLWithPath: "/invalid"), attempt: first)
        library.failPreparation(origin: origin, queueID: item.id, attempt: first, message: "Stale failure")
        XCTAssertEqual(library.transfer(origin: origin, queueID: item.id)?.phase, .preparing)
        XCTAssertNil(library.transfer(origin: origin, queueID: item.id)?.error)
        library.cancel(OfflineVideo.key(origin: origin, queueID: item.id))
    }

    @MainActor
    func testQueuedDownloadsPrepareAndTransferInOrderAndQueuedCancellationNeverRequestsMedia() async throws {
        let server = try OfflineLoopbackServer(body: generatedVideo())
        defer { server.stop() }
        try await waitUntil("Loopback listener ready") { server.url("/old") != nil }
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = OfflineLibrary(rootURL: root, sessionConfiguration: .ephemeral)
        let origin = "https://original.example"
        let first = try queueItem(id: "first")
        let second = try queueItem(id: "second")
        let cancelled = try queueItem(id: "cancelled")
        var prepared: [String] = []
        library.setPreparationHandler { [weak library] transfer in
            guard let library else { return }
            prepared.append(transfer.item.id)
            do {
                let path = transfer.item.id == first.id ? "/old" : "/new"
                try library.start(item: transfer.item, origin: transfer.origin, metadata: nil, overview: nil,
                                  url: XCTUnwrap(server.url(path)), attempt: transfer.attemptID)
            } catch {
                library.failPreparation(origin: transfer.origin, queueID: transfer.item.id,
                                        attempt: transfer.attemptID, message: error.localizedDescription)
            }
        }
        _ = library.prepare(item: first, origin: origin, metadata: nil)
        try await waitUntil("First download receives bytes") {
            (library.transfer(origin: origin, queueID: first.id)?.received ?? 0) > 0
        }
        _ = library.prepare(item: second, origin: origin, metadata: nil)
        _ = library.prepare(item: cancelled, origin: origin, metadata: nil)
        XCTAssertNil(library.prepare(item: second, origin: origin, metadata: nil), "Do not enqueue duplicates.")
        XCTAssertEqual(library.transfer(origin: origin, queueID: second.id)?.phase, .queued)
        XCTAssertTrue(library.transfer(origin: origin, queueID: second.id)?.isActive == true)
        XCTAssertEqual(prepared, [first.id], "Waiting rows cannot fetch expiring download links early.")
        XCTAssertEqual(server.requestCount, 1)
        library.cancel(OfflineVideo.key(origin: origin, queueID: cancelled.id))
        XCTAssertEqual(library.transfer(origin: origin, queueID: cancelled.id)?.phase, .cancelled)

        server.release("/old")
        try await waitUntil("Completion automatically starts the next item") {
            (library.transfer(origin: origin, queueID: second.id)?.received ?? 0) > 0
        }
        XCTAssertNotNil(library.entry(origin: origin, queueID: first.id))
        XCTAssertEqual(prepared, [first.id, second.id])
        XCTAssertEqual(server.requestCount, 2)
        server.release("/new")
        try await waitUntil("Both downloads finish") { library.availableEntries.count == 2 }
        XCTAssertNil(library.entry(origin: origin, queueID: cancelled.id))
        XCTAssertEqual(server.requestCount, 2)
        XCTAssertEqual(OfflineLibrary(rootURL: root).availableEntries.count, 2)
        XCTAssertFalse(server.receivedCredentials)
    }

    @MainActor
    func testFailedDownloadAdvancesAndCancelledMediaDrainsBeforeRetryStarts() async throws {
        let server = try OfflineLoopbackServer(body: generatedVideo(), failurePaths: ["/old"])
        defer { server.stop() }
        try await waitUntil("Loopback listener ready") { server.url("/old") != nil }
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = OfflineLibrary(rootURL: root, sessionConfiguration: .ephemeral)
        let origin = "https://original.example"
        let first = try queueItem(id: "first")
        let second = try queueItem(id: "second")
        var prepared: [String] = []
        library.setPreparationHandler { [weak library] transfer in
            guard let library else { return }
            prepared.append(transfer.item.id)
            do {
                let path = prepared.count == 1 ? "/old" : prepared.count == 2 ? "/new" : "/complete"
                try library.start(item: transfer.item, origin: origin, metadata: nil, overview: nil,
                                  url: XCTUnwrap(server.url(path)), attempt: transfer.attemptID)
            } catch {
                library.failPreparation(origin: origin, queueID: transfer.item.id,
                                        attempt: transfer.attemptID, message: error.localizedDescription)
            }
        }
        _ = library.prepare(item: first, origin: origin, metadata: nil)
        _ = library.prepare(item: second, origin: origin, metadata: nil)
        try await waitUntil("First response is partially transferred") { server.requestCount == 1 }
        server.release("/old")
        try await waitUntil("Failed first response advances to the second download") {
            (library.transfer(origin: origin, queueID: second.id)?.received ?? 0) > 0
        }
        XCTAssertEqual(library.transfer(origin: origin, queueID: first.id)?.phase, .failed)
        XCTAssertNil(library.entry(origin: origin, queueID: first.id))
        library.cancel(OfflineVideo.key(origin: origin, queueID: second.id))
        _ = library.prepare(item: first, origin: origin, metadata: nil)
        XCTAssertEqual(library.transfer(origin: origin, queueID: first.id)?.phase, .queued,
                       "URLSession cancellation must drain before preparing another transfer.")
        XCTAssertEqual(prepared, [first.id, second.id])
        XCTAssertEqual(server.requestCount, 2)
        try await waitUntil("The terminal cancellation callback permits the queued retry") {
            (library.transfer(origin: origin, queueID: first.id)?.received ?? 0) > 0
        }
        XCTAssertEqual(prepared, [first.id, second.id, first.id])
        server.release("/complete")
        try await waitUntil("The retry saves successfully") { library.entry(origin: origin, queueID: first.id) != nil }
        XCTAssertEqual(library.transfer(origin: origin, queueID: second.id)?.phase, .cancelled)
        XCTAssertNil(library.entry(origin: origin, queueID: second.id))
        XCTAssertEqual(server.requestCount, 3)
    }

    @MainActor
    func testCancellingSuspendedPreparationSkipsExpiredWaitingItemAndIgnoresLateCompletion() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = OfflineLibrary(rootURL: root)
        let origin = "https://original.example"
        let first = try queueItem(id: "first")
        let deadline = Date().addingTimeInterval(600)
        let expired = try queueItem(id: "expired", deleteAfter: deadline)
        let last = try queueItem(id: "last")
        var release: CheckedContinuation<Void, Never>?
        defer { release?.resume() }
        var prepared: [String] = []
        var oldReturned = false
        library.setPreparationHandler { [weak library] transfer in
            guard let library else { return }
            prepared.append(transfer.item.id)
            if transfer.item.id == first.id {
                await withCheckedContinuation { release = $0 }
                // Simulate a cancellation-shielded ticket provider returning late.
                try? library.start(item: transfer.item, origin: origin, metadata: nil, overview: nil,
                                   url: URL(fileURLWithPath: "/stale-link"), attempt: transfer.attemptID)
                oldReturned = true
            }
            library.failPreparation(origin: origin, queueID: transfer.item.id, attempt: transfer.attemptID,
                                    message: "Preparation unavailable")
        }
        _ = library.prepare(item: first, origin: origin, metadata: nil)
        try await waitUntil("First preparation is suspended") { release != nil }
        _ = library.prepare(item: expired, origin: origin, metadata: nil)
        _ = library.prepare(item: last, origin: origin, metadata: nil)
        library.purgeExpired(at: deadline.addingTimeInterval(1))
        XCTAssertEqual(library.transfer(origin: origin, queueID: expired.id)?.phase, .failed)
        library.cancel(OfflineVideo.key(origin: origin, queueID: first.id))
        try await waitUntil("Cancelled preparation cannot block the next valid row") { prepared == [first.id, last.id] }
        XCTAssertEqual(library.transfer(origin: origin, queueID: last.id)?.phase, .failed)
        release?.resume()
        release = nil
        try await waitUntil("Old preparation returns safely") { oldReturned }
        XCTAssertEqual(library.transfer(origin: origin, queueID: first.id)?.phase, .cancelled)
        XCTAssertEqual(library.transfer(origin: origin, queueID: expired.id)?.error,
                       OfflineStorageError.expired.localizedDescription)
        XCTAssertEqual(prepared, [first.id, last.id])
        try assertNoPublishedCopy(library, root: root)
    }

    @MainActor
    func testRealDownloadPersistsPrivateCopyAndDecodesAfterServerStops() async throws {
        let data = try generatedVideo()
        let server = try OfflineLoopbackServer(body: data)
        defer { server.stop() }
        try await waitUntil("Loopback listener ready") { server.url("/complete") != nil }
        let source = try XCTUnwrap(server.url("/complete"))
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try queueItem()
        let origin = "https://original.example"
        let library = OfflineLibrary(rootURL: root, sessionConfiguration: .ephemeral)
        let attempt = try XCTUnwrap(library.prepare(item: item, origin: origin, metadata: nil))
        try library.start(item: item, origin: origin, metadata: nil, overview: "Synthetic offline overview",
                          url: source, attempt: attempt)

        // The server deliberately pauses after a real HTTP body prefix, so
        // progress must come from URLSession rather than a fabricated callback.
        try await waitUntil("A partial download reports real progress") {
            guard let transfer = library.transfer(origin: origin, queueID: item.id) else { return false }
            return transfer.phase == .downloading && transfer.received > 0 && transfer.received < Int64(data.count)
                && transfer.expected == Int64(data.count) && transfer.progress > 0 && transfer.progress < 1
        }
        XCTAssertTrue(library.availableEntries.isEmpty)
        server.release("/complete")
        try await waitUntil("The complete transfer publishes its saved entry") {
            library.entry(origin: origin, queueID: item.id) != nil && server.sentCompleteResponse("/complete")
        }
        let entry = try XCTUnwrap(library.entry(origin: origin, queueID: item.id))
        let saved = try library.fileURL(for: entry)
        XCTAssertEqual(entry.byteCount, Int64(data.count))
        XCTAssertEqual(try Data(contentsOf: saved), data)
        XCTAssertNil(library.transfer(origin: origin, queueID: item.id))
        XCTAssertEqual(saved.deletingLastPathComponent().standardizedFileURL, root.standardizedFileURL)
        let manifestURL = root.appendingPathComponent("manifest.json")
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(OfflineManifest.self, from: manifestData)
        try manifest.validate()
        XCTAssertEqual(manifest.videos, [entry])
        XCTAssertEqual(entry.overview, "Synthetic offline overview")
        XCTAssertFalse(String(decoding: manifestData, as: UTF8.self).contains("127.0.0.1"),
                       "The download URL must not enter the persistent manifest.")
        for file in [saved, manifestURL] {
            XCTAssertTrue(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let rawProtection = attributes[.protectionKey]
            // Foundation documents an NSString value; accept the Swift wrapper
            // too, without mistaking a failed type cast for an absent attribute.
            let protection = (rawProtection as? FileProtectionType)
                ?? (rawProtection as? String).map { FileProtectionType(rawValue: $0) }
            #if targetEnvironment(simulator)
            if rawProtection == nil {
                // FileManager can omit this key specifically in Simulator:
                // https://developer.apple.com/forums/thread/780632
                // The transfer/storage/decoded-frame assertions still run.
                // Device lock behavior needs actual hardware acceptance.
                print("Simulator omitted FileManager protection readback; physical lock behavior remains unverified.")
            } else {
                XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
            }
            #else
            XCTAssertEqual(protection, .completeUntilFirstUserAuthentication,
                           "A physical iPhone must retain the requested protection class.")
            #endif
        }

        let reopened = OfflineLibrary(rootURL: root, sessionConfiguration: .ephemeral)
        let restored = try XCTUnwrap(reopened.entry(origin: origin, queueID: item.id))
        let local = try reopened.fileURL(for: restored)
        XCTAssertTrue(local.isFileURL)
        server.stop() // Playback must have no remaining HTTP server to contact.
        XCTAssertTrue(server.isStopped)
        let requestsBeforePlayback = server.requestCount
        let playerItem = AVPlayerItem(url: local)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        playerItem.add(output)
        let player = AVPlayer(playerItem: playerItem)
        player.isMuted = true
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        player.playImmediately(atRate: 1)
        var decodedFrame = false
        try await waitUntil("The reopened local MP4 decodes a frame and actually advances", timeout: 15) {
            let position = player.currentTime()
            if output.hasNewPixelBuffer(forItemTime: position),
               let buffer = output.copyPixelBuffer(forItemTime: position, itemTimeForDisplay: nil) {
                decodedFrame = CVPixelBufferGetWidth(buffer) > 0 && CVPixelBufferGetHeight(buffer) > 0
            }
            return decodedFrame && playerItem.status == .readyToPlay
                && position.seconds.isFinite && position.seconds > 0.2
        }
        XCTAssertNil(playerItem.error)
        XCTAssertEqual(server.requestCount, requestsBeforePlayback)
        XCTAssertFalse(server.receivedCredentials)
    }

    @MainActor
    func testRealPartialCancellationAndLateServerCompletionCannotPublishOrAffectNewAttempt() async throws {
        let data = try generatedVideo()
        let server = try OfflineLoopbackServer(body: data)
        defer { server.stop() }
        try await waitUntil("Loopback listener ready") { server.url("/old") != nil }
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = OfflineLibrary(rootURL: root, sessionConfiguration: .ephemeral)
        let item = try queueItem()
        let origin = "https://original.example"
        let key = OfflineVideo.key(origin: origin, queueID: item.id)
        let oldURL = try XCTUnwrap(server.url("/old"))
        let first = try XCTUnwrap(library.prepare(item: item, origin: origin, metadata: nil))
        try library.start(item: item, origin: origin, metadata: nil, overview: "Cancelled old attempt",
                          url: oldURL, attempt: first)
        try await waitUntil("The old URLSession download receives a partial body") {
            let received = library.transfer(origin: origin, queueID: item.id)?.received ?? 0
            return received > 0 && received < Int64(data.count)
        }
        library.cancel(key)
        let second = try XCTUnwrap(library.prepare(item: item, origin: origin, metadata: nil))
        XCTAssertNotEqual(first, second)
        // Only now attempt the old response's remaining bytes. A cancelled peer
        // may already have closed TCP, so require an actual send attempt plus a
        // Network send callback or observed peer closure, not fictional success.
        server.release("/old")
        try await waitUntil("The released old response reaches a real send or peer-close outcome") {
            server.releasedResponseSettled("/old")
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(library.transfer(origin: origin, queueID: item.id)?.attemptID, second)
        XCTAssertEqual(library.transfer(origin: origin, queueID: item.id)?.phase, .preparing)
        XCTAssertNil(library.transfer(origin: origin, queueID: item.id)?.error)
        try assertNoPublishedCopy(library, root: root)

        let newURL = try XCTUnwrap(server.url("/new"))
        try library.start(item: item, origin: origin, metadata: nil, overview: "Newer cancelled attempt",
                          url: newURL, attempt: second)
        try await waitUntil("The newer attempt also receives actual HTTP bytes") {
            let transfer = library.transfer(origin: origin, queueID: item.id)
            return transfer?.attemptID == second && (transfer?.received ?? 0) > 0
        }
        library.cancel(key)
        server.release("/new")
        try await waitUntil("The newer cancelled response reaches a real send or peer-close outcome") {
            server.releasedResponseSettled("/new")
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(library.transfer(origin: origin, queueID: item.id)?.attemptID, second)
        XCTAssertEqual(library.transfer(origin: origin, queueID: item.id)?.phase, .cancelled)
        try assertNoPublishedCopy(library, root: root)
        XCTAssertTrue(OfflineLibrary(rootURL: root, sessionConfiguration: .ephemeral).availableEntries.isEmpty)
        XCTAssertEqual(server.requestCount, 2)
        XCTAssertFalse(server.receivedCredentials)
    }

    @MainActor
    func testExpiryCancelsRealPartialDownloadAndLateResponseCannotPublish() async throws {
        let data = try generatedVideo()
        let server = try OfflineLoopbackServer(body: data)
        defer { server.stop() }
        try await waitUntil("Loopback listener ready") { server.url("/old") != nil }
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = OfflineLibrary(rootURL: root, sessionConfiguration: .ephemeral)
        let deadline = Date().addingTimeInterval(3_600)
        let item = try queueItem(deleteAfter: deadline)
        let origin = "https://original.example"
        let source = try XCTUnwrap(server.url("/old"))
        let attempt = try XCTUnwrap(library.prepare(item: item, origin: origin, metadata: nil))
        try library.start(item: item, origin: origin, metadata: nil, overview: "Expiring partial copy",
                          url: source, attempt: attempt)
        try await waitUntil("The expiring URLSession download receives a real partial body") {
            guard let transfer = library.transfer(origin: origin, queueID: item.id) else { return false }
            return transfer.phase == .downloading && transfer.isActive && transfer.received > 0
                && transfer.received < Int64(data.count) && transfer.expected == Int64(data.count)
        }

        library.purgeExpired(at: deadline.addingTimeInterval(1))
        let expired = try XCTUnwrap(library.transfer(origin: origin, queueID: item.id))
        XCTAssertEqual(expired.attemptID, attempt)
        XCTAssertEqual(expired.phase, .failed)
        XCTAssertFalse(expired.isActive)
        XCTAssertEqual(expired.error, OfflineStorageError.expired.localizedDescription)
        XCTAssertNil(library.entry(origin: origin, queueID: item.id))
        try assertNoPublishedCopy(library, root: root)

        server.release("/old")
        try await waitUntil("The expired response reaches a real send or peer-close outcome") {
            server.releasedResponseSettled("/old")
        }
        try await Task.sleep(for: .milliseconds(300))
        let afterLateResponse = try XCTUnwrap(library.transfer(origin: origin, queueID: item.id))
        XCTAssertEqual(afterLateResponse.attemptID, attempt)
        XCTAssertEqual(afterLateResponse.phase, .failed)
        XCTAssertFalse(afterLateResponse.isActive)
        XCTAssertEqual(afterLateResponse.error, OfflineStorageError.expired.localizedDescription)
        XCTAssertEqual(afterLateResponse.received, expired.received)
        try assertNoPublishedCopy(library, root: root)
        XCTAssertTrue(OfflineLibrary(rootURL: root, sessionConfiguration: .ephemeral).availableEntries.isEmpty)
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertFalse(server.receivedCredentials)
    }

    private func generatedVideo() throws -> Data {
        let bundle = Bundle(for: OfflineLibraryTests.self)
        let url = bundle.url(forResource: "generated-offline-video", withExtension: "mp4", subdirectory: "Fixtures")
            ?? bundle.url(forResource: "generated-offline-video", withExtension: "mp4")
        let data = try Data(contentsOf: XCTUnwrap(url, "The committed generated MP4 must be bundled in tests."))
        XCTAssertGreaterThan(data.count, 32 * 1_024)
        XCTAssertLessThan(data.count, 128 * 1_024)
        return data
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("HikaTube-offline-" + UUID().uuidString,
                                                                     isDirectory: true)
    }

    @MainActor private func assertNoPublishedCopy(_ library: OfflineLibrary, root: URL) throws {
        XCTAssertTrue(library.availableEntries.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertFalse(files.contains { $0.pathExtension == "mp4" })
        let manifest = root.appendingPathComponent("manifest.json")
        if FileManager.default.fileExists(atPath: manifest.path) {
            XCTAssertTrue(try JSONDecoder().decode(OfflineManifest.self, from: Data(contentsOf: manifest)).videos.isEmpty)
        }
    }

    @MainActor private func waitUntil(_ message: String, timeout: TimeInterval = 6,
                                     condition: @MainActor () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail(message)
        throw OfflineLoopbackServer.FixtureError.timeout
    }
}

/// Real TCP/HTTP fixture bound only to IPv4 loopback. Every mutable field is
/// confined to a private serial queue; the test never replaces URLSession's
/// protocol stack or injects delegate callbacks into OfflineLibrary.
private final class OfflineLoopbackServer: @unchecked Sendable {
    enum FixtureError: Error { case timeout, invalidBody }
    private struct Response {
        let connection: NWConnection
        let id: UUID
        let tail: Data
        var prefixSent = false
    }
    private let queue = DispatchQueue(label: "app.hikatube.tests.offline-http." + UUID().uuidString)
    private let listener: NWListener
    private let body: Data
    private let failurePaths: Set<String>
    private var port: UInt16?
    private var connections: [UUID: NWConnection] = [:]
    private var pathsByConnection: [UUID: String] = [:]
    private var pending: [String: Response] = [:]
    private var released = Set<String>()
    private var tailSendAttempted = Set<String>()
    private var tailSendProcessed = Set<String>()
    private var peerClosed = Set<String>()
    private var completed = Set<String>()
    private var requests = 0
    private var credentialsSeen = false
    private var stopped = false

    init(body: Data, failurePaths: Set<String> = []) throws {
        guard body.count > 1 else { throw FixtureError.invalidBody }
        self.body = body
        self.failurePaths = failurePaths
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters, on: .any)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state { self.port = self.listener.port?.rawValue }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
    }

    deinit { listener.cancel() }

    var isStopped: Bool { queue.sync { stopped } }
    var requestCount: Int { queue.sync { requests } }
    var receivedCredentials: Bool { queue.sync { credentialsSeen } }
    func sentCompleteResponse(_ path: String) -> Bool { queue.sync { completed.contains(path) } }
    func releasedResponseSettled(_ path: String) -> Bool {
        queue.sync {
            released.contains(path) && tailSendAttempted.contains(path)
                && (tailSendProcessed.contains(path) || peerClosed.contains(path))
        }
    }
    func url(_ path: String) -> URL? {
        queue.sync { port.flatMap { URL(string: "http://127.0.0.1:\($0)" + path) } }
    }
    func release(_ path: String) {
        queue.async { [self] in released.insert(path); finish(path) }
    }
    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            listener.newConnectionHandler = nil
            listener.stateUpdateHandler = nil
            listener.cancel()
            connections.values.forEach { $0.stateUpdateHandler = nil; $0.cancel() }
            for response in pending.values where connections[response.id] == nil {
                response.connection.stateUpdateHandler = nil
                response.connection.cancel()
            }
            connections.removeAll()
            pathsByConnection.removeAll()
            pending.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped else { connection.cancel(); return }
        let id = UUID()
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .failed, .cancelled:
                if let path = self.pathsByConnection[id] { self.peerClosed.insert(path) }
                self.connections.removeValue(forKey: id)
            default: break
            }
        }
        connection.start(queue: queue)
        receive(connection, id: id, buffered: Data())
    }
    private func receive(_ connection: NWConnection, id: UUID, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak self] data, _, eof, error in
            guard let self, !self.stopped else { connection.cancel(); return }
            var request = buffered
            if let data { request.append(data) }
            guard error == nil, request.count <= 8_192 else { self.close(connection, id: id); return }
            guard request.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if eof { self.close(connection, id: id) }
                else { self.receive(connection, id: id, buffered: request) }
                return
            }
            let text = String(decoding: request, as: UTF8.self)
            let firstLine = text.components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
            guard firstLine.count == 3, firstLine[0] == "GET",
                  ["/complete", "/old", "/new"].contains(String(firstLine[1])) else {
                self.close(connection, id: id); return
            }
            let path = String(firstLine[1])
            self.pathsByConnection[id] = path
            self.requests += 1
            self.credentialsSeen = self.credentialsSeen || text.lowercased().contains("\r\nauthorization:")
                || text.lowercased().contains("\r\ncookie:")
            let prefixCount = min(32_768, self.body.count - 1)
            let status = self.failurePaths.contains(path) ? "503 Unavailable" : "200 OK"
            let header = "HTTP/1.1 \(status)\r\nContent-Type: video/mp4\r\nContent-Length: \(self.body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            var prefix = Data(header.utf8)
            prefix.append(self.body.prefix(prefixCount))
            self.pending[path] = Response(connection: connection, id: id, tail: Data(self.body.dropFirst(prefixCount)))
            // TCP cannot start a different content context until this one is
            // complete. Both pieces therefore share the final stream context;
            // only the tail completes it and sends a graceful TCP write-close.
            connection.send(content: prefix, contentContext: .defaultStream, isComplete: false,
                            completion: .contentProcessed { [weak self] error in
                guard let self, !self.stopped else { return }
                if error != nil {
                    self.peerClosed.insert(path)
                    self.close(connection, id: id)
                }
                self.pending[path]?.prefixSent = true
                self.finish(path)
            })
            if eof { self.peerClosed.insert(path) }
            else { self.observePeer(connection, id: id, path: path) }
        }
    }

    private func observePeer(_ connection: NWConnection, id: UUID, path: String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak self] _, _, eof, error in
            guard let self, !self.stopped else { return }
            if eof || error != nil {
                self.peerClosed.insert(path)
                // A read-side FIN may be a half-close from a client that still
                // reads our response. Only a real error retires early; every
                // connection is otherwise bounded by the test's stop().
                if error != nil { self.close(connection, id: id) }
            } else {
                self.observePeer(connection, id: id, path: path)
            }
        }
    }

    private func finish(_ path: String) {
        guard released.contains(path), !tailSendAttempted.contains(path), let response = pending[path],
              response.prefixSent else { return }
        tailSendAttempted.insert(path)
        response.connection.send(content: response.tail, contentContext: .defaultStream, isComplete: true,
                                 completion: .contentProcessed { [weak self] error in
            guard let self, !self.stopped else { return }
            self.tailSendProcessed.insert(path)
            if error == nil { self.completed.insert(path) }
            else { self.peerClosed.insert(path) }
            self.pending.removeValue(forKey: path)
            // contentProcessed is not a peer acknowledgement. Cancelling here
            // can discard buffered TCP bytes, even after a read-side FIN. Keep
            // successful writes alive until bounded stop(); errors are terminal.
            if error != nil { self.close(response.connection, id: response.id) }
        })
    }
    private func close(_ connection: NWConnection, id: UUID) {
        connection.stateUpdateHandler = nil
        connection.cancel()
        connections.removeValue(forKey: id)
        pathsByConnection.removeValue(forKey: id)
    }
}
