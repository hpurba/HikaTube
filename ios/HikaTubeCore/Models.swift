import Foundation

public struct ItemList<Item: Decodable>: Decodable {
    public let items: [Item]
    public let nextPageToken: String?
}

extension ItemList: Sendable where Item: Sendable { }

public struct Video: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let channel: String
    public let thumbnailUrl: String?
    public let durationSeconds: Double?
    public let viewCount: Int?
    public let publishedAt: String?
    public let publishedTimeText: String?
    public let description: String?
    public let channelId: String?
    public let channelThumbnailUrl: String?

    /// Provider IDs only: a display name cannot safely identify a channel.
    public var navigableChannelID: String? {
        channelId.flatMap { Channel.isValidID($0) ? $0 : nil }
    }

    public var watchURL: URL? {
        var components = URLComponents(string: "https://www.youtube.com/watch")
        components?.queryItems = [URLQueryItem(name: "v", value: id)]
        return components?.url
    }
}

public struct Channel: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let description: String?
    public let thumbnailUrl: String?
    public let bannerUrl: String?
    public let customUrl: String?
    public let subscriberCount: Int?
    public let videoCount: Int?

    public static func isValidID(_ id: String) -> Bool {
        id.range(of: "^UC[A-Za-z0-9_-]{22}$", options: .regularExpression) != nil
    }
}

public struct ChannelSubscription: Decodable, Sendable {
    public let channelId: String
    public let subscribed: Bool
}

public struct VideoComment: Decodable, Identifiable, Sendable {
    public let id: String
    public let author: String
    public let text: String
    public let publishedAt: String?
    public let likeCount: Int?
    public let authorThumbnailUrl: String?
}

public struct Playlist: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let description: String?
    public let thumbnailUrl: String?
    public let itemCount: Int?
}

public enum QueueStatus: String, Decodable, Sendable {
    case queued, downloading, ready, failed

    public var label: String {
        switch self {
        case .queued: return "Queued"
        case .downloading: return "Preparing"
        case .ready: return "Ready to play"
        case .failed: return "Needs attention"
        }
    }
}

public struct QueueItem: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let videoId: String?
    public let title: String
    public let thumbnailUrl: String?
    public let channel: String?
    public let durationSeconds: Double?
    public let status: QueueStatus
    public let progress: Double
    public let downloadedBytes: Int64?
    public let totalBytes: Int64?
    public let error: String?
    public let createdAt: String
    public let updatedAt: String
    public let overviewStatus: String?
    public let overview: String?
    public let firstStartedAt: String?
    public let finishedAt: String?
    public let deleteAfter: String?

    public var scheduledRemoval: Date? {
        guard let deleteAfter else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: deleteAfter) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: deleteAfter)
    }

    public var boundedProgress: Double { min(1, max(0, progress.isFinite ? progress : 0)) }
    public var isActive: Bool { status == .queued || status == .downloading }
}

public struct Overview: Decodable, Sendable {
    public let status: String
    public let summary: String?
    public let error: String?

    public var isProcessing: Bool { status == "queued" || status == "generating" }
}

public struct StreamURL: Decodable, Sendable {
    public let url: String
    public let expiresAt: String
}

public struct BackendConfig: Decodable, Sendable {
    public let appName: String
    public let version: String
    public let capabilities: Capabilities
    public let playbackSpeeds: [Double]?
    public let notices: [String]?
    public let downloadSources: DownloadSources?

    public struct DownloadSources: Decodable, Sendable {
        public let allowedHosts: [String]
    }

    public struct Capabilities: Decodable, Sendable {
        public let youtubeBrowse: Bool
        public let youtubeAccount: Bool
        public let personalizedHomeFeed: Bool
        public let hikatubeRecommendations: Bool?
        public let experimentalHomeFeed: Bool?
        public let comments: Bool
        public let playlists: Bool
        public let downloads: Bool
        public let directDownloads: Bool?
        public let youtubeDownloads: Bool
        public let overviews: Bool
        public let transcriptProvider: Bool
        public let manualTranscripts: Bool
        public let airplay: Bool
    }
}

public enum DisplayFormat {
    public static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0, seconds < Double(Int.max) else { return "" }
        let value = Int(seconds)
        return value >= 3600
            ? String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
            : String(format: "%d:%02d", value / 60, value % 60)
    }

    public static func views(_ count: Int?) -> String? {
        guard let count else { return nil }
        if count >= 1_000_000 { return String(format: "%.1fM views", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1fK views", Double(count) / 1_000) }
        return "\(count) views"
    }
}
