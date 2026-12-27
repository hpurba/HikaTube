import Foundation
import Combine
import HikaTubeCore
import AVFoundation
import UIKit

struct OfflineTransfer: Identifiable {
    enum Phase { case queued, preparing, downloading, failed, cancelled }
    let id: String
    let attemptID = UUID()
    let origin: String
    let item: QueueItem
    let metadata: Video?
    var phase: Phase
    var received: Int64 = 0
    var expected: Int64 = 0
    var error: String?
    var isActive: Bool { phase == .queued || phase == .preparing || phase == .downloading }
    var progress: Double { expected > 0 ? min(1, Double(received) / Double(expected)) : 0 }
}

/// Foreground-only downloads. Completed files and manifest survive relaunch;
/// partial foreground transfers deliberately have no background/resume promise.
@MainActor final class OfflineLibrary: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published private(set) var entries: [OfflineVideo] = []
    @Published private(set) var transfers: [OfflineTransfer] = []
    @Published private(set) var storageError: String?
    private let root: URL
    private let manifestURL: URL
    private let sessionConfiguration: URLSessionConfiguration
    private let maximumBytes: Int64 = 8 * 1_024 * 1_024 * 1_024
    private let reservedBytes: Int64 = 512 * 1_024 * 1_024
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var taskKeys: [Int: String] = [:]
    private var lastSpaceCheck: [String: Int64] = [:]
    private var lastProgressPublication: [String: TimeInterval] = [:]
    private var pendingRecords: [String: OfflineVideo] = [:]
    private var prepareTransfer: (@MainActor (OfflineTransfer) async -> Void)?
    private var preparationTask: Task<Void, Never>?
    private var preparationAttempt: UUID?
    // Cancellation is asynchronous. Keep this gate until URLSession confirms
    // termination, even after its old attempt has been removed from taskKeys.
    private var activeDownloadTaskIdentifier: Int?
    private var observedStarts: [String: Date] = [:]
    private var observedFinishes: [String: Date] = [:]
    private struct ThumbnailRequest {
        let attempt: UUID
        let work: Task<(data: Data, cached: Bool)?, Never>
        let result: Task<Data?, Never>
    }
    private var thumbnailRequests: [UUID: ThumbnailRequest] = [:]
    private var thumbnailTail: (attempt: UUID, work: Task<(data: Data, cached: Bool)?, Never>)?
    private let thumbnailGenerator: @Sendable (URL) async throws -> Data
    private lazy var session: URLSession = {
        let configuration = sessionConfiguration.copy() as! URLSessionConfiguration
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 6 * 60 * 60
        configuration.allowsCellularAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        return URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
    }()

    init(rootURL: URL? = nil, sessionConfiguration: URLSessionConfiguration? = nil,
         thumbnailGenerator: (@Sendable (URL) async throws -> Data)? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = rootURL ?? support.appendingPathComponent("HikaTube/Offline", isDirectory: true)
        manifestURL = root.appendingPathComponent("manifest.json")
        self.sessionConfiguration = sessionConfiguration ?? .ephemeral
        self.thumbnailGenerator = thumbnailGenerator ?? { @Sendable source in
            try await Self.generateThumbnail(source)
        }
        super.init()
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try protect(root)
            if FileManager.default.fileExists(atPath: manifestURL.path) {
                let manifest = try JSONDecoder().decode(OfflineManifest.self, from: Data(contentsOf: manifestURL))
                try manifest.validate()
                entries = manifest.videos.filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0.fileName).path) }
                if entries.count != manifest.videos.count { try persist() }
            }
            purgeExpired()
            try removeOrphans()
        } catch { storageError = "Saved videos could not be loaded. " + error.localizedDescription }
    }

    var availableEntries: [OfflineVideo] {
        entries.filter(isAvailable)
    }
    var usedBytes: Int64 { entries.reduce(0) { $0 + $1.byteCount } }
    func entry(origin: String, queueID: String) -> OfflineVideo? {
        entries.first { $0.origin == origin && $0.queueID == queueID }.flatMap { isAvailable($0) ? $0 : nil }
    }
    func entry(id: UUID) -> OfflineVideo? { entries.first { $0.id == id }.flatMap { isAvailable($0) ? $0 : nil } }
    func entry(origin: String, videoID: String) -> OfflineVideo? {
        entries.first { $0.origin == origin && $0.videoID == videoID && isAvailable($0) }
    }
    private func isAvailable(_ entry: OfflineVideo) -> Bool {
        !entry.isExpired() && FileManager.default.fileExists(atPath: root.appendingPathComponent(entry.fileName).path)
    }
    func transfer(origin: String, queueID: String) -> OfflineTransfer? {
        transfers.first { $0.id == OfflineVideo.key(origin: origin, queueID: queueID) }
    }
    func fileURL(for entry: OfflineVideo) throws -> URL {
        try entry.validate()
        guard !entry.isExpired() else { purgeExpired(); throw OfflineStorageError.expired }
        guard let current = entries.first(where: { $0.id == entry.id && $0.key == entry.key }) else { throw OfflineStorageError.missingFile }
        guard !current.isExpired() else { purgeExpired(); throw OfflineStorageError.expired }
        let url = root.appendingPathComponent(entry.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { throw OfflineStorageError.missingFile }
        return url
    }

    /// Posters come from the saved MP4, including copies made by older app versions.
    /// One small local decode runs at a time; callers for the same copy share it.
    func thumbnailData(for entry: OfflineVideo) async -> Data? {
        guard let source = try? fileURL(for: entry) else { return nil }
        if let pending = thumbnailRequests[entry.id] { return await pending.result.value }
        let destination = thumbnailURL(for: entry)
        let attempt = UUID()
        let previous = thumbnailTail?.work
        let generate = thumbnailGenerator
        let work = Task.detached(priority: .utility) { () -> (data: Data, cached: Bool)? in
            _ = await previous?.value
            guard !Task.isCancelled else { return nil }
            if let size = try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size > 0, size <= 1_048_576,
               let data = try? Data(contentsOf: destination), UIImage(data: data) != nil {
                return (data, true)
            }
            guard let data = try? await generate(source), !Task.isCancelled,
                  data.count <= 1_048_576, UIImage(data: data) != nil else { return nil }
            return (data, false)
        }
        thumbnailTail = (attempt, work)
        let result = Task { [weak self] () -> Data? in
            let image = await work.value
            guard let self else { return nil }
            defer {
                if self.thumbnailRequests[entry.id]?.attempt == attempt { self.thumbnailRequests.removeValue(forKey: entry.id) }
                if self.thumbnailTail?.attempt == attempt { self.thumbnailTail = nil }
            }
            guard !work.isCancelled, let image,
                  self.entries.contains(where: { $0.id == entry.id && $0.key == entry.key && self.isAvailable($0) }) else { return nil }
            if !image.cached {
                do {
                    try image.data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    try self.protect(destination)
                } catch { return nil } // A poster failure never disables a playable saved video.
            }
            return image.data
        }
        thumbnailRequests[entry.id] = ThumbnailRequest(attempt: attempt, work: work, result: result)
        return await result.value
    }

    private func thumbnailURL(for entry: OfflineVideo) -> URL {
        root.appendingPathComponent(entry.id.uuidString + ".thumbnail.jpg")
    }

    private func cancelThumbnail(for entry: OfflineVideo) {
        thumbnailRequests.removeValue(forKey: entry.id)?.work.cancel()
    }

    nonisolated private static func generateThumbnail(_ source: URL) async throws -> Data {
        let renderer = OfflinePosterRenderer(source: source)
        return try await withTaskCancellationHandler {
            try await renderer.render()
        } onCancel: { Task { await renderer.cancel() } }
    }

    func prepare(item: QueueItem, origin: String, metadata: Video?) -> UUID? {
        let key = OfflineVideo.key(origin: origin, queueID: item.id)
        guard entry(origin: origin, queueID: item.id) == nil, !transfers.contains(where: { $0.id == key && $0.isActive }) else { return nil }
        storageError = nil
        transfers.removeAll { $0.id == key }
        let transfer = OfflineTransfer(id: key, origin: origin, item: item, metadata: metadata, phase: .queued)
        transfers.append(transfer)
        pendingRecords[key] = try? OfflineVideo(origin: origin, item: item, metadata: metadata)
        if let date = observedStarts[key] { pendingRecords[key]?.record(.started, at: date) }
        if let date = observedFinishes[key] { pendingRecords[key]?.record(.finished, at: date) }
        advanceQueue()
        return transfer.attemptID
    }

    /// The library retains preparation work so leaving a menu/watch page does
    /// not cancel the queue. Signed links are fetched only when a row reaches head.
    func setPreparationHandler(_ handler: @escaping @MainActor (OfflineTransfer) async -> Void) {
        prepareTransfer = handler
        advanceQueue()
    }

    func isPreparing(origin: String, queueID: String, attempt: UUID) -> Bool {
        transfer(origin: origin, queueID: queueID).map { $0.attemptID == attempt && $0.phase == .preparing } == true
    }

    private func advanceQueue() {
        guard preparationTask == nil, activeDownloadTaskIdentifier == nil,
              !transfers.contains(where: { $0.phase == .preparing || $0.phase == .downloading }) else { return }
        guard let index = transfers.firstIndex(where: { $0.phase == .queued }) else { return }
        let key = transfers[index].id
        if pendingRecords[key]?.isExpired() == true {
            fail(key, message: OfflineStorageError.expired.localizedDescription)
            return
        }
        transfers[index].phase = .preparing
        guard let prepareTransfer else { return }
        let transfer = transfers[index]
        preparationAttempt = transfer.attemptID
        preparationTask = Task { [weak self] in
            await prepareTransfer(transfer)
            guard let self, self.preparationAttempt == transfer.attemptID else { return }
            self.preparationTask = nil
            self.preparationAttempt = nil
            self.failPreparation(origin: transfer.origin, queueID: transfer.item.id, attempt: transfer.attemptID,
                                 message: "Saving was interrupted. Retry while connected to your Mac.")
            self.advanceQueue()
        }
    }

    func start(item: QueueItem, origin: String, metadata: Video?, overview: String?, url: URL, attempt: UUID) throws {
        let key = OfflineVideo.key(origin: origin, queueID: item.id)
        guard let index = transfers.firstIndex(where: { $0.id == key && $0.phase == .preparing && $0.attemptID == attempt }) else { return }
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.user == nil, url.password == nil else { throw OfflineStorageError.invalidMetadata }
        let expected = max(item.totalBytes ?? 0, item.downloadedBytes ?? 0)
        guard expected <= maximumBytes else { throw APIError(message: "This video exceeds the 8 GB iPhone download limit.", statusCode: nil) }
        try ensureSpace(for: max(expected, 1))
        var record = try pendingRecords[key] ?? OfflineVideo(origin: origin, item: item, metadata: metadata)
        record.overview = overview
        guard !record.isExpired() else { throw OfflineStorageError.expired }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let task = session.downloadTask(with: request)
        pendingRecords[key] = record
        tasks[key] = task
        taskKeys[task.taskIdentifier] = key
        activeDownloadTaskIdentifier = task.taskIdentifier
        transfers[index].phase = .downloading
        task.resume()
    }

    func failPreparation(origin: String, queueID: String, attempt: UUID, message: String) {
        let key = OfflineVideo.key(origin: origin, queueID: queueID)
        if let index = transfers.firstIndex(where: { $0.id == key && $0.phase == .preparing && $0.attemptID == attempt }) {
            transfers[index].phase = .failed
            transfers[index].error = message
            pendingRecords.removeValue(forKey: key)
            advanceQueue()
        }
    }
    func cancel(_ key: String) {
        stopPreparation(for: key)
        tasks[key]?.cancel()
        cleanupTask(key)
        if let index = transfers.firstIndex(where: { $0.id == key }) {
            transfers[index].phase = .cancelled
            transfers[index].error = "Saving cancelled. Retry while connected to the original Mac mini."
        }
        advanceQueue()
    }
    func remove(_ entry: OfflineVideo) throws {
        try entry.validate()
        let url = root.appendingPathComponent(entry.fileName)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        cancelThumbnail(for: entry)
        // Media removal is authoritative. A disposable cache failure must not
        // strand its manifest record; orphan cleanup retries it on relaunch.
        try? FileManager.default.removeItem(at: thumbnailURL(for: entry))
        entries.removeAll { $0.id == entry.id }
        try persist()
    }
    func record(queueID: String, event: PlaybackEvent, origin: String, at now: Date = Date()) {
        let key = OfflineVideo.key(origin: origin, queueID: queueID)
        switch event {
        case .started: observedStarts[key] = min(observedStarts[key] ?? now, now)
        case .finished:
            observedStarts[key] = observedStarts[key] ?? now
            observedFinishes[key] = min(observedFinishes[key] ?? now, now)
        }
        pendingRecords[key]?.record(event, at: now)
        guard let index = entries.firstIndex(where: { $0.queueID == queueID && $0.origin == origin }) else { return }
        entries[index].record(event, at: now)
        do { try persist() }
        catch {
            // Never let an older on-disk manifest reset a newly observed clock.
            disableCopies([entries[index]])
            storageError = "The removal schedule could not be saved, so this iPhone copy was disabled. Save it again after checking storage."
        }
        purgeExpired(at: now)
    }
    func reconcile(_ items: [QueueItem], origin: String) {
        let original = entries
        var updated = original
        let indices = Dictionary(uniqueKeysWithValues: updated.indices.filter { updated[$0].origin == origin }.map { (updated[$0].queueID, $0) })
        for item in items {
            if let index = indices[item.id] { updated[index].reconcile(item) }
            pendingRecords[OfflineVideo.key(origin: origin, queueID: item.id)]?.reconcile(item)
        }
        if updated != original {
            // A no-op poll must not invalidate every menu, row and player.
            entries = updated
            do { try persist() }
            catch {
                let changed = entries.filter { entry in original.first(where: { $0.id == entry.id }) != entry }
                disableCopies(changed)
                storageError = "A shortened removal schedule could not be saved, so the affected iPhone copies were disabled."
            }
        }
        purgeExpired()
    }
    func updateOverview(queueID: String, origin: String, summary: String?) {
        guard let summary, let index = entries.firstIndex(where: { $0.queueID == queueID && $0.origin == origin }), entries[index].overview != summary else { return }
        entries[index].overview = summary
        do { try persist() } catch { storageError = "The saved overview could not be updated." }
    }
    func purgeExpired(at now: Date = Date()) {
        // Snapshot before fail() removes task/pending state. The same inherited
        // deadline applies while a foreground copy is still being transferred.
        let expiredTransfers = pendingRecords.filter { $0.value.isExpired(at: now) }.map(\.key)
        for key in expiredTransfers { fail(key, message: OfflineStorageError.expired.localizedDescription) }
        for entry in entries where entry.isExpired(at: now) {
            do { try remove(entry) }
            catch { storageError = "An expired iPhone copy could not be removed. It is blocked from playback; retry removal after unlocking the device." }
        }
    }

    private func disableCopies(_ copies: [OfflineVideo]) {
        for entry in copies {
            cancelThumbnail(for: entry)
            try? FileManager.default.removeItem(at: thumbnailURL(for: entry))
            let file = root.appendingPathComponent(entry.fileName)
            // A missing original path makes an older manifest fail closed after relaunch.
            do { try FileManager.default.removeItem(at: file) }
            catch { try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("blocked")) }
        }
        let ids = Set(copies.map(\.id))
        entries.removeAll { ids.contains($0.id) }
        try? persist()
    }

    private func ensureSpace(for expected: Int64) throws {
        let free = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let free, free < expected + reservedBytes {
            throw APIError(message: "Not enough iPhone storage. Keep at least 512 MB free after saving this video.", statusCode: nil)
        }
    }
    private func protect(_ url: URL) throws {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutable.setResourceValues(values)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
    }
    private func persist() throws {
        let data = try JSONEncoder().encode(OfflineManifest(videos: entries))
        try data.write(to: manifestURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try protect(manifestURL)
    }
    private func removeOrphans() throws {
        let valid = Set(entries.map(\.fileName))
        let posters = Set(entries.map { $0.id.uuidString + ".thumbnail.jpg" })
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            if ["partial", "blocked"].contains(url.pathExtension) || (url.pathExtension == "mp4" && !valid.contains(url.lastPathComponent))
                || (url.lastPathComponent.hasSuffix(".thumbnail.jpg") && !posters.contains(url.lastPathComponent)) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
    private func cleanupTask(_ key: String) {
        if let task = tasks.removeValue(forKey: key) { taskKeys.removeValue(forKey: task.taskIdentifier) }
        pendingRecords.removeValue(forKey: key)
        lastSpaceCheck.removeValue(forKey: key)
        lastProgressPublication.removeValue(forKey: key)
    }
    private func fail(_ key: String, message: String) {
        stopPreparation(for: key)
        tasks[key]?.cancel()
        cleanupTask(key)
        if let index = transfers.firstIndex(where: { $0.id == key }) {
            transfers[index].phase = .failed
            transfers[index].error = message
        }
        advanceQueue()
    }

    private func stopPreparation(for key: String) {
        guard let transfer = transfers.first(where: { $0.id == key }), preparationAttempt == transfer.attemptID else { return }
        preparationTask?.cancel()
        preparationTask = nil
        preparationAttempt = nil
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                               totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated {
            guard let key = taskKeys[downloadTask.taskIdentifier], let index = transfers.firstIndex(where: { $0.id == key }) else { return }
            if pendingRecords[key]?.isExpired(at: Date()) == true {
                fail(key, message: OfflineStorageError.expired.localizedDescription)
                return
            }
            if totalBytesWritten > maximumBytes || totalBytesExpectedToWrite > maximumBytes {
                fail(key, message: "This video exceeds the 8 GB iPhone download limit.")
                return
            }
            if totalBytesWritten - (lastSpaceCheck[key] ?? 0) >= 1_024 * 1_024 {
                do {
                    try ensureSpace(for: max(0, totalBytesExpectedToWrite - totalBytesWritten))
                    lastSpaceCheck[key] = totalBytesWritten
                } catch { fail(key, message: "Not enough free iPhone storage. Clear space, then retry saving."); return }
            }
            // Enforce storage/retention above on every callback, but display at
            // most four progress updates per second. Publish both fields once.
            let now = ProcessInfo.processInfo.systemUptime
            let complete = totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite
            guard complete || now - (lastProgressPublication[key] ?? -.infinity) >= 0.25 else { return }
            var transfer = transfers[index]
            let expected = max(0, totalBytesExpectedToWrite)
            guard transfer.received != totalBytesWritten || transfer.expected != expected else { return }
            transfer.received = totalBytesWritten
            transfer.expected = expected
            lastProgressPublication[key] = now
            transfers[index] = transfer
        }
    }
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        MainActor.assumeIsolated {
            guard let key = taskKeys[downloadTask.taskIdentifier], var record = pendingRecords[key] else { return }
            var destination: URL?
            do {
                guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200 else {
                    throw APIError(message: "The Mac mini could not complete this save. Retry to get a fresh download link.", statusCode: nil)
                }
                let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
                let bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                guard bytes > 8, bytes <= maximumBytes else { throw OfflineStorageError.invalidMetadata }
                let expected = response.expectedContentLength
                guard expected <= 0 || expected == bytes else {
                    throw APIError(message: "The iPhone copy is incomplete. Retry the download.", statusCode: nil)
                }
                let handle = try FileHandle(forReadingFrom: location)
                defer { try? handle.close() }
                let header = try handle.read(upToCount: 12) ?? Data()
                guard header.count >= 8, String(data: header[4..<8], encoding: .ascii) == "ftyp" else {
                    throw APIError(message: "The download was not a supported MP4 file.", statusCode: nil)
                }
                guard !record.isExpired() else { throw OfflineStorageError.expired }
                let target = root.appendingPathComponent(record.fileName)
                destination = target
                try FileManager.default.moveItem(at: location, to: target)
                try protect(target)
                record.byteCount = bytes
                entries.insert(record, at: 0)
                do { try persist() }
                catch { entries.removeAll { $0.id == record.id }; throw error }
                transfers.removeAll { $0.id == key }
                cleanupTask(key)
                storageError = nil
                advanceQueue()
                Task { [weak self] in _ = await self?.thumbnailData(for: record) }
            } catch {
                if let destination { try? FileManager.default.removeItem(at: destination) }
                fail(key, message: "Couldn’t save to iPhone. " + error.localizedDescription)
            }
        }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated {
            if let error, let key = taskKeys[task.taskIdentifier] {
                let cancelled = (error as? URLError)?.code == .cancelled
                fail(key, message: cancelled ? "Saving was interrupted. Keep HikaTube open and retry." : "The iPhone download stopped. Check your connection to the Mac mini and retry.")
            }
            if activeDownloadTaskIdentifier == task.taskIdentifier {
                activeDownloadTaskIdentifier = nil
                advanceQueue()
            }
        }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                               newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// AVAssetImageGenerator is not Sendable. Its setup, requests and cancellation
/// remain on this actor; the AVFoundation callback exports only encoded Data.
private actor OfflinePosterRenderer {
    private let generator: AVAssetImageGenerator

    init(source: URL) {
        generator = AVAssetImageGenerator(asset: AVURLAsset(url: source))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
    }

    func render() async throws -> Data {
        let data: Data
        do { data = try await imageData(at: CMTime(seconds: 1, preferredTimescale: 600)) }
        catch {
            try Task.checkCancellation()
            data = try await imageData(at: .zero)
        }
        try Task.checkCancellation()
        return data
    }

    func cancel() { generator.cancelAllCGImageGeneration() }

    private func imageData(at time: CMTime) async throws -> Data {
        // If cancellation reached the actor before a request started, there is
        // nothing for AVFoundation to cancel. Do not start that request afterward.
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, result, error in
                if result == .cancelled {
                    continuation.resume(throwing: CancellationError())
                } else if result == .succeeded, let image,
                          let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.8) {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? OfflineStorageError.invalidMetadata)
                }
            }
        }
    }
}
