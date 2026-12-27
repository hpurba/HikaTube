import XCTest
@testable import HikaTubeCore

final class BrowseFeedSourceTests: XCTestCase {
    func testOnlySubscriptionsCanFallBackToTheSameAccountsOfficialFeed() {
        for status in [403, 404, 422, 429, 500, 502, 503, 504] {
            let error = APIError(message: "Unavailable", statusCode: status)
            XCTAssertNil(BrowseFeedSource.recommendations.fallback(after: error, pageToken: nil))
            XCTAssertEqual(BrowseFeedSource.subscriptionsTV.fallback(after: error, pageToken: nil), .subscriptions)
        }
        XCTAssertEqual(BrowseFeedSource.recommendations.title, "For you")
        XCTAssertEqual(BrowseFeedSource.popular.title, "Popular")
        XCTAssertNil(BrowseFeedSource.recommendations.fallbackReason)
    }

    func testContinuationNeverCrossesProviderBoundary() {
        let error = APIError(message: "Unavailable", statusCode: 503)
        for source in [BrowseFeedSource.recommendations, .subscriptionsTV, .popular, .subscriptions] {
            XCTAssertNil(source.fallback(after: error, pageToken: "opaque+token=="))
        }
    }

    func testAuthCancellationAndConnectionFailuresRemainActionable() {
        let errors: [Error] = [
            APIError(message: "Sign in", statusCode: 401),
            APIError(message: "Bad request", statusCode: 400),
            APIError(message: "Decode failure", statusCode: nil),
            APIError(message: "Offline", statusCode: nil, isTransportFailure: true),
            CancellationError(), URLError(.cancelled), URLError(.notConnectedToInternet)
        ]
        for error in errors {
            XCTAssertNil(BrowseFeedSource.recommendations.fallback(after: error, pageToken: nil))
            XCTAssertNil(BrowseFeedSource.subscriptionsTV.fallback(after: error, pageToken: nil))
        }
    }

    func testOfficialFeedsNeverSwitchToAnotherFeedAfterFailure() {
        let error = APIError(message: "Unavailable", statusCode: 503)
        XCTAssertNil(BrowseFeedSource.popular.fallback(after: error, pageToken: nil))
        XCTAssertNil(BrowseFeedSource.subscriptions.fallback(after: error, pageToken: nil))
    }
}
