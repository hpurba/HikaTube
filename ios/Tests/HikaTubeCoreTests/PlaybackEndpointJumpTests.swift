import XCTest
@testable import HikaTubeCore

final class PlaybackEndpointJumpTests: XCTestCase {
    func testNaturalEndpointAlignmentPreservesAnAlreadyArmedFinish() {
        var watch = progressing(position: 1, time: 1)
        XCTAssertTrue(watch.timeJumped(position: 1.2, duration: 1.2, monotonicTime: 1.2, rate: 1))
        XCTAssertEqual(watch.reachedEnd(position: 1.2, duration: 1.2), .finished)
        XCTAssertNil(watch.reachedEnd(position: 1.2, duration: 1.2))
    }

    func testFinalPausedTickDoesNotEraseRecentConfirmedProgress() {
        var watch = progressing(position: 1, time: 1)
        _ = watch.observe(position: 1.2, monotonicTime: 1.2, rate: 0, playing: false)
        XCTAssertTrue(watch.timeJumped(position: 1.2, duration: 1.2, monotonicTime: 1.21, rate: 1))
        XCTAssertEqual(watch.reachedEnd(position: 1.2, duration: 1.2), .finished)
    }

    func testFiveTimesPlaybackUsesElapsedTimeRatherThanFixedMediaGap() {
        var watch = progressing(position: 8.75, time: 2, rate: 5)
        XCTAssertTrue(watch.timeJumped(position: 10, duration: 10, monotonicTime: 2.25, rate: 5))
        XCTAssertEqual(watch.reachedEnd(position: 10, duration: 10), .finished)
    }

    func testForwardNativeSeekToEndDisarmsFinish() {
        var watch = progressing(position: 1, time: 1)
        XCTAssertFalse(watch.timeJumped(position: 10, duration: 10, monotonicTime: 1.01, rate: 1))
        XCTAssertNil(watch.reachedEnd(position: 10, duration: 10))
    }

    func testNearEndNativeSeekDoesNotPassTheEndpointAlignmentTolerance() {
        var watch = progressing(position: 9.6, time: 1)
        XCTAssertFalse(watch.timeJumped(position: 10, duration: 10, monotonicTime: 1.01, rate: 1))
        XCTAssertNil(watch.reachedEnd(position: 10, duration: 10))
    }

    func testExplicitSeekToNearbyEndpointAlwaysDisarmsFinish() {
        var watch = progressing(position: 1, time: 1)
        watch.timeJumped()
        XCTAssertFalse(watch.timeJumped(position: 1.2, duration: 1.2, monotonicTime: 1.2, rate: 1))
        XCTAssertNil(watch.reachedEnd(position: 1.2, duration: 1.2))
    }

    func testBackwardAndNonEndpointJumpsDisarmFinish() {
        var backward = progressing(position: 1.2, time: 1.2)
        XCTAssertFalse(backward.timeJumped(position: 1, duration: 1, monotonicTime: 1.3, rate: 1))
        XCTAssertNil(backward.reachedEnd(position: 1, duration: 1))
        var middle = progressing(position: 1, time: 1)
        XCTAssertFalse(middle.timeJumped(position: 1.2, duration: 10, monotonicTime: 1.2, rate: 1))
        XCTAssertNil(middle.reachedEnd(position: 10, duration: 10))
    }

    func testRepeatedPausedSamplesCannotKeepStaleProgressArmed() {
        var watch = progressing(position: 1, time: 1)
        _ = watch.observe(position: 1, monotonicTime: 5, rate: 0, playing: false)
        XCTAssertFalse(watch.timeJumped(position: 1.2, duration: 1.2, monotonicTime: 5.01, rate: 1))
        XCTAssertNil(watch.reachedEnd(position: 1.2, duration: 1.2))
    }

    func testUnstartedInvalidAndReversedClockObservationsCannotArmCompletion() {
        var unstarted = PlaybackLifecycle()
        XCTAssertFalse(unstarted.timeJumped(position: 1.2, duration: 1.2, monotonicTime: 1.2, rate: 1))
        for (position, duration, time, rate) in [(Double.nan, 1.2, 1.2, 1.0), (1.2, .infinity, 1.2, 1), (1.2, 1.2, .nan, 1), (1.2, 1.2, 1.2, .infinity), (1.2, 1.2, 0.9, 1)] {
            var watch = progressing(position: 1, time: 1)
            XCTAssertFalse(watch.timeJumped(position: position, duration: duration, monotonicTime: time, rate: rate))
            XCTAssertNil(watch.reachedEnd(position: 1.2, duration: 1.2))
        }
    }

    private func progressing(position: Double, time: Double, rate: Double = 1) -> PlaybackLifecycle {
        var watch = PlaybackLifecycle()
        _ = watch.observe(position: position - 0.25 * rate, monotonicTime: time - 0.25, rate: rate, playing: true)
        XCTAssertEqual(watch.observe(position: position, monotonicTime: time, rate: rate, playing: true), .started)
        return watch
    }
}
