public enum SubscriptionFeedSource: Equatable {
    case experimentalTV
    case officialAPI

    public static func select(experimentalAvailable: Bool, prefersOfficial: Bool) -> Self {
        experimentalAvailable && !prefersOfficial ? .experimentalTV : .officialAPI
    }
}
