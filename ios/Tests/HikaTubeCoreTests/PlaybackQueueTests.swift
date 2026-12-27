import XCTest
@testable import HikaTubeCore

final class PlaybackQueueTests: XCTestCase {
    func testStartingInMiddlePlaysOnlyFollowingDownloadsAndDoesNotWrap() {
        var queue = PlaybackQueue(currentID: "second", downloadedIDs: ["first", "second", "third"])
        XCTAssertEqual(queue.nextID, "third")
        XCTAssertEqual(queue.remainingCount, 1)
        XCTAssertEqual(queue.advance(), "third")
        XCTAssertNil(queue.nextID)
        XCTAssertNil(queue.advance())
        XCTAssertEqual(queue.position, 2)
    }

    func testDuplicateRowsAndMissingCurrentDoNotRepeatVideos() {
        var queue = PlaybackQueue(currentID: "playing", downloadedIDs: ["next", "next", "last"])
        XCTAssertEqual(queue.ids, ["playing", "next", "last"])
        XCTAssertEqual(queue.advance(), "next")
        // An unavailable next item can be skipped without changing the order.
        XCTAssertEqual(queue.advance(), "last")
        XCTAssertEqual(queue.remainingCount, 0)
    }

    func testEachVideoHasIndependentStartAndFinishActivity() {
        var first = PlaybackLifecycle()
        XCTAssertNil(first.observe(position: 0, monotonicTime: 1, rate: 1, playing: true))
        XCTAssertEqual(first.observe(position: 0.5, monotonicTime: 1.5, rate: 1, playing: true), .started)
        XCTAssertEqual(first.reachedEnd(position: 1, duration: 1), .finished)
        var next = PlaybackLifecycle()
        XCTAssertNil(next.reachedEnd(position: 1, duration: 1))
        XCTAssertNil(next.observe(position: 0, monotonicTime: 2, rate: 1, playing: true))
        XCTAssertEqual(next.observe(position: 0.5, monotonicTime: 2.5, rate: 1, playing: true), .started)
        XCTAssertEqual(next.reachedEnd(position: 1, duration: 1), .finished)
    }
}
