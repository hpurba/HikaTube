import XCTest
@testable import HikaTubeCore

final class SubscriptionFeedSourceTests: XCTestCase {
    func testTVIsDefaultOnlyWhenCapabilityEnabledAndOfficialCanBeSelected() {
        XCTAssertEqual(SubscriptionFeedSource.select(experimentalAvailable: true, prefersOfficial: false), .experimentalTV)
        XCTAssertEqual(SubscriptionFeedSource.select(experimentalAvailable: false, prefersOfficial: false), .officialAPI)
        XCTAssertEqual(SubscriptionFeedSource.select(experimentalAvailable: true, prefersOfficial: true), .officialAPI)
    }
}
