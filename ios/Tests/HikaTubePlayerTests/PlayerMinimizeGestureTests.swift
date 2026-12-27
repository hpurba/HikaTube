import XCTest
import UIKit
@testable import HikaTube

final class PlayerMinimizeGestureTests: XCTestCase {
    @MainActor
    func testVideoSwipeAllowsDownwardMovementAndRejectsHorizontalScrubbingAndUpwardSwipes() {
        let delegate = NativePlayer.Coordinator(onFullscreenChange: { _ in }, onRetry: nil,
            onPictureInPictureChange: { _ in }, onRestoreFromPictureInPicture: { false }, onMinimize: {})
        let pan = SampledPlayerPan()
        pan.sampleVelocity = CGPoint(x: 20, y: 300)
        XCTAssertTrue(delegate.gestureRecognizerShouldBegin(pan))
        pan.sampleVelocity = CGPoint(x: 300, y: 20)
        XCTAssertFalse(delegate.gestureRecognizerShouldBegin(pan))
        pan.sampleVelocity = CGPoint(x: 0, y: -300)
        XCTAssertFalse(delegate.gestureRecognizerShouldBegin(pan))
        pan.sampleVelocity = CGPoint(x: 100, y: 100)
        XCTAssertFalse(delegate.gestureRecognizerShouldBegin(pan))
        delegate.onMinimize = nil
        pan.sampleVelocity = CGPoint(x: 0, y: 300)
        XCTAssertFalse(delegate.gestureRecognizerShouldBegin(pan), "The compact player has no downward minimize action.")
    }

    @MainActor
    func testFullscreenSwipeMinimizesOnceAndIgnoresShortDrags() {
        var minimizes = 0
        let coordinator = NativePlayer.Coordinator(onFullscreenChange: { _ in }, onRetry: nil,
            onPictureInPictureChange: { _ in }, onRestoreFromPictureInPicture: { false }, onMinimize: { minimizes += 1 })
        let surface = UIView()
        coordinator.installMinimizeGesture(in: surface)
        coordinator.nativeFullscreen = true
        coordinator.updateMinimizeGesture()
        XCTAssertTrue(surface.gestureRecognizers?.first?.isEnabled == true)
        let pan = SampledPlayerPan()
        pan.sampleVelocity = CGPoint(x: 0, y: 200)
        XCTAssertTrue(coordinator.gestureRecognizerShouldBegin(pan))
        pan.sampleTranslation = CGPoint(x: 0, y: 10)
        coordinator.didPanPlayer(pan)
        XCTAssertEqual(minimizes, 0)
        pan.sampleTranslation = CGPoint(x: 0, y: 90)
        coordinator.didPanPlayer(pan)
        XCTAssertEqual(minimizes, 1)
        coordinator.onMinimize = nil
        coordinator.didPanPlayer(pan)
        XCTAssertEqual(minimizes, 1)
    }

    @MainActor
    func testNativeControlsAndTheirLabelsDoNotStartMinimizing() {
        let videoSurface = UIView()
        let playbackButton = UIButton(type: .system)
        let buttonLabel = UILabel()
        playbackButton.addSubview(buttonLabel)
        videoSurface.addSubview(playbackButton)
        let scrubber = UISlider()
        let sliderThumb = UIView()
        scrubber.addSubview(sliderThumb)
        videoSurface.addSubview(scrubber)
        XCTAssertTrue(NativePlayer.Coordinator.permitsMinimizeTouch(on: videoSurface))
        XCTAssertFalse(NativePlayer.Coordinator.permitsMinimizeTouch(on: playbackButton))
        XCTAssertFalse(NativePlayer.Coordinator.permitsMinimizeTouch(on: buttonLabel))
        XCTAssertFalse(NativePlayer.Coordinator.permitsMinimizeTouch(on: sliderThumb))
    }

    @MainActor
    func testInstalledGesturePreservesTouchesAndDisablesWithMiniMode() throws {
        let coordinator = NativePlayer.Coordinator(onFullscreenChange: { _ in }, onRetry: nil,
            onPictureInPictureChange: { _ in }, onRestoreFromPictureInPicture: { false }, onMinimize: {})
        let view = UIView()
        coordinator.installMinimizeGesture(in: view)
        let pan = try XCTUnwrap(view.gestureRecognizers?.first { $0.name == "HikaTubeMinimize" } as? UIPanGestureRecognizer)
        XCTAssertTrue(pan.delegate === coordinator)
        XCTAssertFalse(pan.cancelsTouchesInView)
        XCTAssertTrue(pan.isEnabled)
        XCTAssertEqual(pan.maximumNumberOfTouches, 1)
        coordinator.onMinimize = nil
        coordinator.updateMinimizeGesture()
        XCTAssertFalse(pan.isEnabled)
    }
}

private final class SampledPlayerPan: UIPanGestureRecognizer {
    var sampleVelocity = CGPoint.zero
    var sampleTranslation = CGPoint.zero
    override var state: UIGestureRecognizer.State {
        get { .ended }
        set { }
    }
    override func translation(in view: UIView?) -> CGPoint { sampleTranslation }
    override func velocity(in view: UIView?) -> CGPoint { sampleVelocity }
}
