import XCTest
@testable import HikaTubeCore

final class RecommendationPageTests: XCTestCase {
    private func decode(_ json: String) throws -> RecommendationPage {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(RecommendationPage.self, from: Data(json.utf8))
    }

    func testSnapshotPreservesRankCursorAndContributingSources() throws {
        let result = try decode(#"""
        {"items":[{"id":"second","title":"Topic match","channel":"B"},{"id":"first","title":"New upload","channel":"A"}],
         "next_page_token":"opaque+snapshot/==","source":"hikatube_recommendations","personalized":true,
         "basis":["watch_activity","subscriptions"],"partial":false,"notice":"From recent playback and subscriptions."}
        """#)
        XCTAssertEqual(result.page.items.map(\.id), ["second", "first"])
        XCTAssertEqual(result.page.nextPageToken, "opaque+snapshot/==")
        XCTAssertEqual(result.source, "hikatube_recommendations")
        XCTAssertTrue(result.personalized)
        XCTAssertEqual(result.basis, ["watch_activity", "subscriptions"])
        XCTAssertFalse(result.partial)
        XCTAssertEqual(result.notice, "From recent playback and subscriptions.")
        XCTAssertNil(result.emptyReason)
    }

    func testSignedOutStarterHasNoInventedAccountSource() throws {
        let result = try decode(#"""
        {"items":[],"next_page_token":null,"source":"hikatube_recommendations","personalized":true,
         "basis":[],"partial":false,"empty_reason":"connect_or_watch"}
        """#)
        XCTAssertTrue(result.page.items.isEmpty)
        XCTAssertNil(result.page.nextPageToken)
        XCTAssertEqual(result.basis, [])
        XCTAssertEqual(result.emptyReason, "connect_or_watch")
        XCTAssertFalse(result.partial)
    }

    func testPartialPageCanRetainUsableActivityResultsAndNotice() throws {
        let result = try decode(#"""
        {"items":[{"id":"activity","title":"Related","channel":"A"}],"source":"hikatube_recommendations",
         "personalized":true,"basis":["watch_activity"],"partial":true,"notice":"Subscriptions couldn’t load."}
        """#)
        XCTAssertEqual(result.page.items.map(\.id), ["activity"])
        XCTAssertEqual(result.basis, ["watch_activity"])
        XCTAssertTrue(result.partial)
        XCTAssertEqual(result.notice, "Subscriptions couldn’t load.")
    }

    func testOrdinaryFeedCannotBeMistakenForRecommendationResponse() {
        XCTAssertThrowsError(try decode(#"{"items":[],"next_page_token":null}"#))
    }
}
