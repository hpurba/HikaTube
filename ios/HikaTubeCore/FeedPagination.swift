public enum FeedPagination {
    public static func shouldPrefetch(visibleIndex: Int, itemCount: Int, threshold: Int = 3) -> Bool {
        guard itemCount > 0, visibleIndex >= 0, visibleIndex < itemCount, threshold > 0 else { return false }
        return itemCount - visibleIndex <= threshold
    }
}
