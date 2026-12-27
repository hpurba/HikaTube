import XCTest
@testable import HikaTubeCore

final class FeedPreviewSelectionTests: XCTestCase {
    private let viewport = CGRect(x: 0, y: 100, width: 390, height: 650)
    func testScrollSelectsOneMostlyVisibleThumbnailAndSkipsSlivers() {
        let frames = ["a": CGRect(x: 0, y: -90, width: 390, height: 220),
                      "b": CGRect(x: 0, y: 330, width: 390, height: 220),
                      "c": CGRect(x: 0, y: 730, width: 390, height: 220)]
        XCTAssertEqual(FeedPreviewSelection.candidate(frames: frames, viewport: viewport), "b")
        XCTAssertNil(FeedPreviewSelection.candidate(frames: ["a": frames["a"]!], viewport: viewport))
    }
    func testScrollingAwayMovesToTheNewCardAndEmptyViewportStops() {
        let frames = ["a": CGRect(x: 0, y: 90, width: 390, height: 220),
                      "b": CGRect(x: 0, y: 400, width: 390, height: 220)]
        XCTAssertEqual(FeedPreviewSelection.candidate(frames: frames, viewport: viewport, current: "a"), "b")
        XCTAssertNil(FeedPreviewSelection.candidate(frames: frames, viewport: .zero))
    }
    func testWiFiDefaultAndLowDataModeSuppressNetworkPlayback() {
        XCTAssertTrue(FeedPreviewMode.wifi.allowsPlayback(connected: true, wifi: true, constrained: false))
        XCTAssertFalse(FeedPreviewMode.wifi.allowsPlayback(connected: true, wifi: false, constrained: false))
        XCTAssertTrue(FeedPreviewMode.always.allowsPlayback(connected: true, wifi: false, constrained: false))
        XCTAssertFalse(FeedPreviewMode.always.allowsPlayback(connected: true, wifi: true, constrained: true))
        XCTAssertFalse(FeedPreviewMode.off.allowsPlayback(connected: true, wifi: true, constrained: false))
    }
}
