import Foundation

/// A continuation belongs to the provider that produced it. Keep this resolved
/// source alongside each loaded page instead of retrying TV on every scroll.
public enum BrowseFeedSource: String, Equatable, Sendable {
    case recommendations, popular, subscriptionsTV, subscriptions

    public var title: String {
        switch self {
        case .recommendations: return "For you"
        case .popular: return "Popular"
        case .subscriptionsTV, .subscriptions: return "Latest"
        }
    }

    public func fallback(after error: Error, pageToken: String?) -> Self? {
        guard pageToken == nil, let api = error as? APIError, let status = api.statusCode,
              [403, 404, 422, 429].contains(status) || (500...599).contains(status) else { return nil }
        switch self {
        case .subscriptionsTV: return .subscriptions
        // HikaTube recommendations and Popular are different feeds. A failed
        // For you request must remain visible until the viewer chooses another.
        case .recommendations, .popular, .subscriptions: return nil
        }
    }

    public var fallbackReason: String? {
        switch self {
        case .subscriptionsTV: return "Showing recent uploads from your subscribed channels."
        case .recommendations, .popular, .subscriptions: return nil
        }
    }
}
