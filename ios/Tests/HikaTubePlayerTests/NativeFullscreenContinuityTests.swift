import XCTest
import AVKit
@testable import HikaTube

@MainActor
final class NativeFullscreenContinuityTests: XCTestCase {
    func testCancelledNativeExpansionRestoresThePreviouslySuppressedInlineLayout() {
        let state = PlayerFullscreenState()
        state.updateLayout(landscape: true, minimized: false)
        state.suppressLandscapeFullscreen = true
        let host = makeHost(state: state)
        defer { host.tearDown() }
        let transition = FullscreenTestTransition(destination: host.playerController)

        host.willBeginFullscreen(using: transition)
        XCTAssertTrue(state.manualFullscreen)
        XCTAssertTrue(state.requested)
        transition.complete(cancelled: true)

        XCTAssertEqual(host.fullscreenState, .inline)
        XCTAssertFalse(host.isFullscreen)
        XCTAssertFalse(state.manualFullscreen, "An abandoned native gesture must not leave the watch details hidden.")
        XCTAssertFalse(state.requested)
        XCTAssertTrue(state.suppressLandscapeFullscreen, "Cancellation must preserve the preceding native Close decision.")
    }

    func testCancelledNativeExpansionPreservesAnExistingOrNewerExplicitRequest() {
        for requestedBeforeTransition in [true, false] {
            let state = PlayerFullscreenState()
            state.manualFullscreen = requestedBeforeTransition
            let host = makeHost(state: state)
            defer { host.tearDown() }
            let transition = FullscreenTestTransition(destination: host.playerController)
            host.willBeginFullscreen(using: transition)
            if !requestedBeforeTransition {
                // A newer explicit request supersedes the intent synthesized
                // for this native transition, even when its final Bool matches.
                state.manualFullscreen = false
                state.manualFullscreen = true
            }
            transition.complete(cancelled: true)
            XCTAssertTrue(state.manualFullscreen)
            XCTAssertTrue(state.requested)
        }
    }

    func testPlayingItemResumesOnceAtItsCapturedRateAfterPresentationPausesIt() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let player = try await playingPlayer(fixture, rate: 1.25)
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        let item = try XCTUnwrap(player.currentItem)
        let continuation = NativeFullscreenPlaybackContinuation()
        continuation.capture(from: player)
        player.pause() // The observed AVKit dismissal side effect.
        let pausedAt = player.currentTime().seconds

        XCTAssertTrue(continuation.resumeIfNeeded(on: player))
        XCTAssertTrue(player.currentItem === item)
        XCTAssertEqual(player.rate, 1.25, accuracy: 0.01)
        try await waitUntil { player.currentTime().seconds > pausedAt + 0.1 }
        player.pause() // A subsequent user Pause must remain respected.
        XCTAssertFalse(continuation.resumeIfNeeded(on: player))
        XCTAssertEqual(player.rate, 0)
    }

    func testPauseBeforeExitCaptureDiscardsAnyEarlierPlayingIntent() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let player = try await playingPlayer(fixture)
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        let continuation = NativeFullscreenPlaybackContinuation()
        continuation.capture(from: player)
        player.pause()
        continuation.capture(from: player)

        XCTAssertFalse(continuation.resumeIfNeeded(on: player), "A user who paused before exiting fullscreen must stay paused.")
        XCTAssertEqual(player.rate, 0)
    }

    func testReadyReplacementItemCannotInheritThePreviousItemsPlayingIntent() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let player = try await playingPlayer(fixture)
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        let continuation = NativeFullscreenPlaybackContinuation()
        continuation.capture(from: player)
        player.pause()
        let replacement = AVPlayerItem(url: fixture.root.appendingPathComponent(fixture.entries[1].fileName))
        player.replaceCurrentItem(with: replacement)
        try await waitUntil { replacement.status == .readyToPlay }

        XCTAssertFalse(continuation.resumeIfNeeded(on: player))
        XCTAssertTrue(player.currentItem === replacement)
        XCTAssertEqual(player.rate, 0)
    }

    func testNaturalEndCannotBeRestartedByALateFullscreenCompletion() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let player = try await playingPlayer(fixture)
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        let item = try XCTUnwrap(player.currentItem)
        let continuation = NativeFullscreenPlaybackContinuation()
        continuation.capture(from: player)
        // Let the existing short local movie reach its real endpoint. No
        // fabricated end notification or private AVPlayerItem state is used.
        try await waitUntil {
            item.duration.seconds.isFinite && item.duration.seconds > 0
                && player.currentTime().seconds >= item.duration.seconds - 0.05
                && player.timeControlStatus == .paused
        }

        XCTAssertFalse(continuation.resumeIfNeeded(on: player))
        XCTAssertEqual(player.rate, 0)
    }

    func testCancelledOrTornDownPresentationCannotResumeCapturedPlayback() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let player = try await playingPlayer(fixture)
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        let continuation = NativeFullscreenPlaybackContinuation()
        continuation.capture(from: player)
        player.pause()
        continuation.invalidate()

        XCTAssertFalse(continuation.resumeIfNeeded(on: player))
        XCTAssertEqual(player.rate, 0)
        XCTAssertFalse(continuation.resumeIfNeeded(on: nil))
    }

    func testFailedLocalItemCannotCreatePlaybackContinuation() async throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("HikaTube-missing-" + UUID().uuidString + ".mp4")
        let player = AVPlayer(url: missing)
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        try await waitUntil { player.currentItem?.status == .failed }
        let continuation = NativeFullscreenPlaybackContinuation()
        continuation.capture(from: player)

        XCTAssertFalse(continuation.resumeIfNeeded(on: player))
        XCTAssertEqual(player.rate, 0)
    }

    private func makeHost(state: PlayerFullscreenState) -> NativePlayerHostController {
        let coordinator = NativePlayer.Coordinator(onFullscreenChange: { _ in }, onRetry: nil,
                                                   onPictureInPictureChange: { _ in },
                                                   onRestoreFromPictureInPicture: { false })
        let host = NativePlayerHostController(playerController: AVPlayerViewController(), coordinator: coordinator)
        host.loadViewIfNeeded()
        host.setFullscreenState(state)
        return host
    }

    private func playingPlayer(_ fixture: WatchFixture, rate: Float = 1) async throws -> AVPlayer {
        let player = AVPlayer(url: fixture.root.appendingPathComponent(fixture.entries[0].fileName))
        try await waitUntil { player.currentItem?.status == .readyToPlay }
        player.playImmediately(atRate: rate)
        try await waitUntil { player.timeControlStatus == .playing && player.currentTime().seconds > 0.05 }
        return player
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), "Timed out waiting for the actual local player state.", file: file, line: line)
        if !condition() { throw NSError(domain: "NativeFullscreenContinuityTests", code: 1) }
    }
}

/// Drives the public transition completion contract without pretending a
/// synthetic geometry change or an AVKit method call is a real user gesture.
@MainActor
private final class FullscreenTestTransition: NSObject, UIViewControllerTransitionCoordinator {
    let destination: UIViewController
    let containerView = UIView()
    let isAnimated = true
    let presentationStyle: UIModalPresentationStyle = .fullScreen
    let initiallyInteractive = true
    let isInterruptible = true
    private(set) var isInteractive = true
    private(set) var isCancelled = false
    let transitionDuration: TimeInterval = 0.3
    let percentComplete: CGFloat = 0.4
    let completionVelocity: CGFloat = 0
    let completionCurve: UIView.AnimationCurve = .easeInOut
    let targetTransform: CGAffineTransform = .identity
    private var completions: [(UIViewControllerTransitionCoordinatorContext) -> Void] = []

    init(destination: UIViewController) { self.destination = destination }

    func complete(cancelled: Bool) {
        isCancelled = cancelled
        isInteractive = false
        let callbacks = completions
        completions.removeAll()
        for callback in callbacks { callback(self) }
    }

    func animate(alongsideTransition animation: ((UIViewControllerTransitionCoordinatorContext) -> Void)?,
                 completion: ((UIViewControllerTransitionCoordinatorContext) -> Void)? = nil) -> Bool {
        animation?(self)
        if let completion { completions.append(completion) }
        return true
    }

    func animateAlongsideTransition(in view: UIView?, animation: ((UIViewControllerTransitionCoordinatorContext) -> Void)?,
                                    completion: ((UIViewControllerTransitionCoordinatorContext) -> Void)? = nil) -> Bool {
        animate(alongsideTransition: animation, completion: completion)
    }

    func notifyWhenInteractionEnds(_ handler: @escaping (UIViewControllerTransitionCoordinatorContext) -> Void) {}
    func notifyWhenInteractionChanges(_ handler: @escaping (UIViewControllerTransitionCoordinatorContext) -> Void) {}
    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { key == .to ? destination : nil }
    func view(forKey key: UITransitionContextViewKey) -> UIView? { key == .to ? destination.view : nil }
}
