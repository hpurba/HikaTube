import Foundation
import HikaTubeCore

struct LoadedFeedPage: Sendable {
    let page: ItemList<Video>
    let source: BrowseFeedSource
    let fallbackReason: String?
    var recommendations: RecommendationPage? = nil
}

@MainActor enum FeedLoader {
    static func load(api: APIClient, source: BrowseFeedSource,
                     pageToken: String? = nil) async throws -> LoadedFeedPage {
        do {
            let result = try await request(api: api, source: source, pageToken: pageToken)
            try Task.checkCancellation()
            return result
        } catch {
            try Task.checkCancellation()
            guard let fallback = source.fallback(after: error, pageToken: pageToken) else { throw error }
            let result = try await request(api: api, source: fallback, pageToken: nil)
            try Task.checkCancellation()
            return LoadedFeedPage(page: result.page, source: fallback, fallbackReason: source.fallbackReason)
        }
    }

    private static func request(api: APIClient, source: BrowseFeedSource,
                                pageToken: String?) async throws -> LoadedFeedPage {
        let page: ItemList<Video>
        switch source {
        case .recommendations:
            let result = try await api.recommendations(pageToken: pageToken)
            return LoadedFeedPage(page: result.page, source: .recommendations, fallbackReason: nil,
                                  recommendations: result)
        case .popular: page = try await api.feed(source: "popular", pageToken: pageToken)
        case .subscriptionsTV: page = try await api.subscriptionFeed(pageToken: pageToken)
        case .subscriptions: page = try await api.feed(source: "subscriptions", pageToken: pageToken)
        }
        return LoadedFeedPage(page: page, source: source, fallbackReason: nil)
    }
}
