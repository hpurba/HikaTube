import Foundation

public enum OfflineStorageError: LocalizedError {
    case invalidMetadata, expired, missingFile, notReady
    public var errorDescription: String? {
        switch self {
        case .invalidMetadata: return "The saved video’s private metadata is invalid."
        case .expired: return "This iPhone copy has reached its automatic removal time."
        case .missingFile: return "The video file is no longer on this iPhone. Save it again from your Mac mini."
        case .notReady: return "Wait until the Mac mini finishes preparing this video before saving it to iPhone."
        }
    }
}

/// A manifest record intentionally has no source, thumbnail, signed stream URL,
/// bearer token, or refresh credential. Only the clean originating server is retained.
public struct OfflineVideo: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let origin: String
    public let queueID: String
    public let videoID: String?
    public let title: String
    public let channel: String
    public let durationSeconds: Double?
    public let publishedAt: String?
    public let publishedTimeText: String?
    public let viewCount: Int?
    public let description: String?
    public var overview: String?
    public let savedAt: Date
    public var byteCount: Int64
    public private(set) var firstStartedAt: Date?
    public private(set) var finishedAt: Date?
    public private(set) var serverRemovalDate: Date?

    public var fileName: String { id.uuidString.lowercased() + ".mp4" }
    public var key: String { Self.key(origin: origin, queueID: queueID) }
    public static func key(origin: String, queueID: String) -> String { origin + "|" + queueID }

    public init(origin: String, item: QueueItem, metadata: Video? = nil, overview: String? = nil,
                savedAt: Date = Date(), id: UUID = UUID()) throws {
        guard item.status == .ready else { throw OfflineStorageError.notReady }
        self.id = id
        self.origin = try URLValidation.backend(origin).absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        queueID = item.id
        videoID = item.videoId
        title = metadata?.title ?? item.title
        channel = metadata?.channel ?? item.channel ?? "Private video"
        durationSeconds = metadata?.durationSeconds ?? item.durationSeconds
        publishedAt = metadata?.publishedAt
        publishedTimeText = metadata?.publishedTimeText
        viewCount = metadata?.viewCount
        description = metadata?.description
        self.overview = overview
        self.savedAt = savedAt
        byteCount = 0
        firstStartedAt = PublishedTimeFormat.date(from: item.firstStartedAt)
        finishedAt = PublishedTimeFormat.date(from: item.finishedAt)
        serverRemovalDate = item.scheduledRemoval
        try validate()
    }

    public func validate() throws {
        let clean = try URLValidation.backend(origin).absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard clean == origin, !queueID.isEmpty, queueID.count <= 256, !title.isEmpty,
              byteCount >= 0, savedAt.timeIntervalSince1970.isFinite,
              durationSeconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
              firstStartedAt.map({ $0.timeIntervalSince1970.isFinite }) ?? true,
              finishedAt.map({ $0.timeIntervalSince1970.isFinite }) ?? true,
              serverRemovalDate.map({ $0.timeIntervalSince1970.isFinite }) ?? true else { throw OfflineStorageError.invalidMetadata }
    }

    public var removalDate: Date? {
        let first = firstStartedAt.map { $0.addingTimeInterval(48 * 60 * 60) }
        let finished = finishedAt.map { $0.addingTimeInterval(60 * 60) }
        return [first, finished, serverRemovalDate].compactMap { $0 }.min()
    }
    public func isExpired(at now: Date = Date()) -> Bool { removalDate.map { now >= $0 } ?? false }

    public mutating func record(_ event: PlaybackEvent, at now: Date = Date()) {
        switch event {
        case .started: firstStartedAt = min(firstStartedAt ?? now, now)
        case .finished:
            firstStartedAt = firstStartedAt ?? now
            finishedAt = min(finishedAt ?? now, now)
        }
    }

    /// Backend refreshes can shorten, never extend, a device's known deadline.
    public mutating func reconcile(_ item: QueueItem) {
        guard item.id == queueID else { return }
        if let date = PublishedTimeFormat.date(from: item.firstStartedAt) { firstStartedAt = min(firstStartedAt ?? date, date) }
        if let date = PublishedTimeFormat.date(from: item.finishedAt) { finishedAt = min(finishedAt ?? date, date) }
        if let date = item.scheduledRemoval { serverRemovalDate = min(serverRemovalDate ?? date, date) }
    }

    public var queueItem: QueueItem {
        QueueItem(id: queueID, videoId: videoID, title: title, thumbnailUrl: nil, channel: channel,
                  durationSeconds: durationSeconds, status: .ready, progress: 1, downloadedBytes: byteCount,
                  totalBytes: byteCount, error: nil, createdAt: iso(savedAt), updatedAt: iso(savedAt),
                  overviewStatus: overview == nil ? "unavailable" : "ready", overview: overview,
                  firstStartedAt: firstStartedAt.map(iso), finishedAt: finishedAt.map(iso), deleteAfter: removalDate.map(iso))
    }
    public var video: Video? {
        guard let videoID, !videoID.hasPrefix("local_") else { return nil }
        return Video(id: videoID, title: title, channel: channel, thumbnailUrl: nil, durationSeconds: durationSeconds,
                     viewCount: viewCount, publishedAt: publishedAt, publishedTimeText: publishedTimeText, description: description,
                     channelId: nil, channelThumbnailUrl: nil)
    }
    private func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
}

public struct OfflineManifest: Codable, Sendable {
    public let version: Int
    public var videos: [OfflineVideo]
    public init(videos: [OfflineVideo] = []) { version = 1; self.videos = videos }
    public func validate() throws {
        guard version == 1, Set(videos.map(\.id)).count == videos.count,
              Set(videos.map(\.key)).count == videos.count else { throw OfflineStorageError.invalidMetadata }
        try videos.forEach { try $0.validate() }
    }
}
