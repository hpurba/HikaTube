import XCTest
@testable import HikaTubeCore

final class FeedPaginationTests: XCTestCase {
    func testPrefetchesWhenThreeOrFewerVideosRemain() {
        XCTAssertTrue(FeedPagination.shouldPrefetch(visibleIndex: 7, itemCount: 10))
        XCTAssertTrue(FeedPagination.shouldPrefetch(visibleIndex: 9, itemCount: 10))
    }

    func testDoesNotPrefetchBeforeFinalThreeVideos() {
        XCTAssertFalse(FeedPagination.shouldPrefetch(visibleIndex: 6, itemCount: 10))
    }

    func testRejectsInvalidIndicesAndEmptyFeed() {
        XCTAssertFalse(FeedPagination.shouldPrefetch(visibleIndex: -1, itemCount: 10))
        XCTAssertFalse(FeedPagination.shouldPrefetch(visibleIndex: 10, itemCount: 10))
        XCTAssertFalse(FeedPagination.shouldPrefetch(visibleIndex: 0, itemCount: 0))
    }
}
